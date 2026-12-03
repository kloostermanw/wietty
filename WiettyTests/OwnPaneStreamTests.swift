import AppKit
import Darwin
import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

// MARK: Support

/// Lock-guarded bytes, appended from a reader thread and read from the test.
private final class ByteLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UInt8] = []
    func append(_ bytes: [UInt8]) { lock.lock(); storage += bytes; lock.unlock() }
    var bytes: [UInt8] { lock.lock(); defer { lock.unlock() }; return storage }
    var text: String { String(decoding: bytes, as: UTF8.self) }
}

/// Lock-guarded messages a local viewer was written.
private final class MessageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [StreamMessage] = []
    func add(_ message: StreamMessage) { lock.lock(); storage.append(message); lock.unlock() }
    var messages: [StreamMessage] { lock.lock(); defer { lock.unlock() }; return storage }
    /// The payloads of `snapshot` and `data`, in order: what a surface would be fed.
    var fed: [UInt8] {
        messages.flatMap { message -> [UInt8] in
            switch message {
            case .snapshot(let bytes), .data(let bytes): return bytes
            default: return []
            }
        }
    }
}

/// Lock-guarded strings, for reports made off the main actor.
private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ text: String) { lock.lock(); storage.append(text); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

/// The bundled `wietty-pty`, started the way libghostty starts a surface's command:
/// through a shell, from the command string its pane built. Its stdout is read
/// by a thread of its own into `output`, so it never fills and holds the stream.
private final class HelperProcess: @unchecked Sendable {
    let process = Process()
    private let input = Pipe()
    private let outputPipe = Pipe()
    let output = ByteLog()

    init(command: String) throws {
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec " + command]
        process.standardInput = input
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let fd = outputPipe.fileHandleForReading.fileDescriptor
        let output = self.output
        let reader = Thread {
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return }
                output.append(Array(buffer[0..<count]))
            }
        }
        reader.start()
    }

    /// What the surface would write to the helper's tty when a key is typed.
    func type(_ bytes: [UInt8]) {
        guard process.isRunning else { return }
        input.fileHandleForWriting.write(Data(bytes))
    }

    func terminate() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

/// A pane's surface host with no libghostty: for each surface a pane makes it runs the
/// real helper with the command the pane gives it, in place of the surface, so
/// everything between the pty and the helper's stdout is real, the pane's bridge and
/// link included. Each surface is filed under its pane's session.
///
/// With `realHelpers` false, a plain socket connected to the pane's bridge stands in
/// for the helper (`sockets`), for a test that needs many terminals fast.
@MainActor
private final class HelperHost: PaneSurfaceHosting {
    let realHelpers: Bool
    private(set) var helpers: [String: HelperProcess] = [:]
    private(set) var sockets: [String: UnixTestSocket] = [:]
    /// The pane's grid of each session's surface.
    private(set) var grids: [String: OwnPaneGrid] = [:]
    /// The helper socket of each session's bridge.
    private(set) var socketPaths: [String: String] = [:]
    /// The surfaces destroyed, by id.
    private(set) var destroyed: [String] = []
    /// Every grid the pane imposed on each session's surface, in order.
    private(set) var imposed: [String: [TerminalSize?]] = [:]

    init(realHelpers: Bool = true) { self.realHelpers = realHelpers }

    /// The session of a pane's surface `lv:<session>:<n>`.
    static func session(of id: String) -> String {
        let body = id.dropFirst("lv:".count)
        guard let last = body.lastIndex(of: ":") else { return String(body) }
        return String(body[..<last])
    }

    /// The socket in `'<helper>' '<socket>'`; the paths of a test hold no quote.
    static func socket(in command: String) -> String {
        String(command.split(separator: "'").last ?? "")
    }

    func createSurface(id: String, command: String, grid: OwnPaneGrid?, clipboard: Bool) throws {
        let session = Self.session(of: id)
        socketPaths[session] = Self.socket(in: command)
        grids[session] = grid
        if realHelpers {
            helpers[session] = try HelperProcess(command: command)
        } else {
            sockets[session] = try UnixTestSocket(connectingTo: Self.socket(in: command))
        }
    }

    /// As freeing a surface does to its child: the helper goes.
    func destroySurface(id: String) {
        let session = Self.session(of: id)
        destroyed.append(id)
        grids[session] = nil
        helpers.removeValue(forKey: session)?.terminate()
        sockets.removeValue(forKey: session)?.close()
    }

    func impose(grid: TerminalSize?, on id: String) { imposed[Self.session(of: id), default: []].append(grid) }
    func view(id: String) -> NSView? { nil }
    /// Never known: no surface answers the pane's size query, so a snapshot held for
    /// a grid the pane imposed passes at the pane's hold limit.
    func size(id: String) -> TerminalSize? { nil }
    func observeGrid(id: String, _ handler: @escaping @MainActor (TerminalSize) -> Void) {}

    /// Ends every helper a test left running; the panes' own teardown has stopped
    /// their bridges by then.
    func terminateAll() {
        for helper in helpers.values { helper.terminate() }
        helpers = [:]
        for socket in sockets.values { socket.close() }
        sockets = [:]
    }
}

/// How many links the panes made, per session.
@MainActor
private final class LinkCount {
    private var counts: [String: Int] = [:]
    func made(for session: String) { counts[session, default: 0] += 1 }
    func count(_ session: String) -> Int { counts[session] ?? 0 }
}

/// Waits for `condition` without holding the main actor, so the stack's own main
/// actor work (a reap, a display request) can run meanwhile.
@MainActor
private func eventually(within seconds: Double = 8, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

/// The bytes after the last full reset in `bytes`: the newest snapshot and what
/// followed it.
private func sinceLastReset(_ bytes: [UInt8]) -> [UInt8]? {
    let reset = TerminalPaint.hardReset
    guard bytes.count >= reset.count else { return nil }
    for start in stride(from: bytes.count - reset.count, through: 0, by: -1)
    where Array(bytes[start..<(start + reset.count)]) == reset {
        return Array(bytes[start...])
    }
    return nil
}

private func occurrences(of needle: [UInt8], in bytes: [UInt8]) -> Int {
    guard bytes.count >= needle.count else { return 0 }
    var count = 0
    for start in 0...(bytes.count - needle.count) where Array(bytes[start..<(start + needle.count)]) == needle {
        count += 1
    }
    return count
}

private let folder = URL(fileURLWithPath: "/tmp")

// MARK: End to end

/// This Mac's pane's route with real parts and nothing faked between the pty and the
/// helper: a real pty, relay, hub, `LocalStreamServer`, and the pane as the app makes
/// it (`TerminalPanes` with the app's dependencies: a `LocalSocketLink` and a
/// `TerminalBridge` per pane), running the bundled `wietty-pty`. Only the libghostty
/// surface is missing: the helper's stdout stands where it would read.
@MainActor
@Suite struct OwnPaneStreamTests {
    @MainActor private struct Rig {
        let host: HelperHost
        let stack: GhosttyStack
        let panes: TerminalPanes
        let links: LinkCount
        let serverPath: String
        var service: GhosttyService { stack.ghosttyService! }

        static func ref(_ session: String) -> PaneSessionRef { PaneSessionRef(source: .local, session: session) }
        func pane(_ session: String) -> TerminalPane? { panes.pane(for: Self.ref(session)) }

        /// Opens a terminal and shows it in a pane, whose surface is made on a later
        /// main turn.
        private func show(_ command: String?) async throws -> String {
            let session = try await stack.service.open(folder: folder, existingWindowId: nil,
                                                       command: command).sessionId
            let pane = panes.open(Self.ref(session))
            #expect(await eventually { pane.surfaceId != nil })
            return session
        }

        func open(_ command: String?) async throws -> (session: String, helper: HelperProcess) {
            let session = try await show(command)
            return (session, try #require(host.helpers[session]))
        }

        /// For a rig with `realHelpers` false: the session and the socket standing in
        /// for its helper.
        func openWithSocket(_ command: String?) async throws -> (session: String, socket: UnixTestSocket) {
            let session = try await show(command)
            return (session, try #require(host.sockets[session]))
        }

        /// As at quit: the panes first, then the stack.
        func tearDown() {
            panes.closeAll()
            stack.shutDown()
            host.terminateAll()
        }
    }

    private func rig(realHelpers: Bool = true) throws -> Rig {
        let path = testServerSocketPath()
        let host = HelperHost(realHelpers: realHelpers)
        let stack = GhosttyStack(localSocketPath: path)
        try #require(stack.setupError == nil)
        let links = LinkCount()
        var dependencies = TerminalPanes.Dependencies.app(host: host, helperPath: try bundledHelperURL().path,
                                                          serverPath: path, connections: nil)
        let makeLink = dependencies.makeLink
        dependencies.makeLink = { ref in
            links.made(for: ref.session)
            return makeLink(ref)
        }
        return Rig(host: host, stack: stack, panes: TerminalPanes(dependencies: dependencies),
                   links: links, serverPath: path)
    }

    /// What the child writes once the pane is there reaches the helper's stdout
    /// exactly: bytes that are not UTF-8 included, and the pty's own `\r\n`. (What it
    /// wrote before reaches the pane in the snapshot, the model's rendering of it.)
    @Test func outputOfTheChildReachesTheHelperByteForByte() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let (_, helper) = try await rig.open(#"read go; printf '\303\050\342\202 out-%s\n' $((2+3)); sleep 30"#)
        #expect(await eventually { helper.output.bytes.starts(with: TerminalPaint.hardReset) })
        helper.type(Array("go\n".utf8))
        let expected: [UInt8] = [0xC3, 0x28, 0xE2, 0x82, 0x20] + Array("out-5\r\n".utf8)
        #expect(await eventually { occurrences(of: expected, in: helper.output.bytes) == 1 })
    }

    /// Bytes on the helper's stdin, which is where libghostty writes a key, reach the
    /// child: the marker is arithmetic, so only a shell that ran the line can print it.
    @Test func inputOnTheHelpersStdinReachesTheChild() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let (_, helper) = try await rig.open(#"echo ready; read line; eval "$line"; sleep 30"#)
        #expect(await eventually { helper.output.text.contains("ready") })
        helper.type(Array("echo typed-$((30+3))\n".utf8))
        #expect(await eventually { helper.output.text.contains("typed-33") })
    }

    /// Control C typed into the pane reaches the child as a signal, through the
    /// pty's line discipline, as from any terminal.
    @Test func controlCReachesTheChildAsASignal() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let (_, helper) = try await rig.open(
            #"trap 'echo got-int-$((1+1)); exit 0' INT; echo ready; while :; do sleep 0.1; done"#)
        #expect(await eventually { helper.output.text.contains("ready") })
        helper.type([0x03])
        #expect(await eventually { helper.output.text.contains("got-int-2") })
    }

    /// The server drops a pane that stalls during a control message; the link then
    /// ends as a lost connection while the terminal lives, and the pane gives its
    /// bridge a new link at once. The new attach brings a snapshot, then live output, and fed
    /// from that snapshot on, a fresh terminal shows exactly what the server's model
    /// holds: nothing the child wrote meanwhile is lost.
    @Test func aReconnectDeliversASnapshotAndThenLiveOutputWithNothingLost() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let (session, helper) = try await rig.open("""
            read go; i=0; while [ $i -lt 40 ]; do i=$((i+1)); echo tick-$i; sleep 0.03; done; \
            echo done-$((1+1)); sleep 30
            """)
        #expect(await eventually { helper.output.bytes.starts(with: TerminalPaint.hardReset) })
        helper.type(Array("go\n".utf8))
        #expect(await eventually { helper.output.text.contains("tick-5") })
        let server = try #require(rig.stack.localServer)
        // What the server does to a pane that stalls: it ends the connection.
        let dropped = server.inspectConnections { shutdown($0, SHUT_RDWR) }
        #expect(dropped.count == 1)
        #expect(await eventually { helper.output.text.contains("done-2") })
        #expect(rig.links.count(session) == 2)
        #expect(occurrences(of: TerminalPaint.hardReset, in: helper.output.bytes) == 2)

        let fromSnapshot = try #require(sinceLastReset(helper.output.bytes))
        let fresh = try GhosttyVtTerminal(size: GhosttyService.initialSize, scrollbackLines: 1000)
        fresh.write(fromSnapshot)
        let model = try #require(rig.service.screenModel(for: session))
        #expect(fresh.text(maxLines: 100) == model.text(maxLines: 100))
        #expect(model.text(maxLines: 100).contains("tick-40"))
    }

    /// Closing a terminal ends its pane's stream; hiding the pane, as the window does
    /// when the row leaves, stops its bridge and unlinks its socket, and the helper,
    /// which is the surface's child, goes. Quitting (the panes, then `shutDown`) stops
    /// the server and unlinks its socket: a clean quit leaves no socket file of the
    /// server's or of any bridge's in the temp directory.
    @Test func teardownLeavesNoSocketFileBehind() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let (first, firstHelper) = try await rig.open("sleep 30")
        let (second, _) = try await rig.open("sleep 30")
        let firstPath = try #require(rig.host.socketPaths[first])
        let secondPath = try #require(rig.host.socketPaths[second])
        #expect(FileManager.default.fileExists(atPath: firstPath))

        try await rig.stack.service.close(sessionId: first)
        #expect(await eventually { rig.pane(first)?.state == .ended })
        rig.panes.close(Rig.ref(first))
        #expect(FileManager.default.fileExists(atPath: firstPath) == false)
        #expect(await eventually { !firstHelper.process.isRunning })

        rig.tearDown()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()))
        for path in [rig.serverPath, firstPath, secondPath] {
            #expect(!names.contains((path as NSString).lastPathComponent), "\(path) is left behind")
        }
    }

    /// A terminal whose child exits ends its stream: the pane's link is told `ended`
    /// and is not made again, and the terminal is reported terminated (which is what
    /// the stopped screen comes from). The pane keeps its surface, helper and bridge
    /// while it is shown; hidden, its bridge stops, its socket file goes and the
    /// helper exits. Restart (discard, then open) shows the new terminal in a new pane.
    @Test func aChildThatExitsEndsThePaneAndItsHelperGoesWhenItIsHidden() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        var events: [MonitorEvent] = []
        rig.stack.monitor.start { events.append($0) }
        // It waits for the pane: a child that ended before its pane attached would be
        // answered `ended` with nothing to show, as a stopped row is.
        let (session, helper) = try await rig.open("read go; echo bye-$((6+6)); exit 0")
        let bridgePath = try #require(rig.host.socketPaths[session])
        let surface = try #require(rig.pane(session)?.surfaceId)
        #expect(await eventually { helper.output.bytes.starts(with: TerminalPaint.hardReset) })
        helper.type(Array("go\n".utf8))
        #expect(await eventually { events.contains(.terminated(sessionId: session)) })
        #expect(await eventually { rig.pane(session)?.state == .ended })
        // In the data ahead of the end, which the pane's bridge writes to the helper
        // before it hears of the end; read by the helper's own reader thread, so
        // waited for.
        #expect(await eventually { helper.output.text.contains("bye-12") })
        #expect(rig.links.count(session) == 1)
        #expect(rig.host.destroyed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: bridgePath))

        rig.panes.close(Rig.ref(session))
        #expect(!FileManager.default.fileExists(atPath: bridgePath))
        #expect(await eventually { !helper.process.isRunning })
        #expect(rig.host.destroyed == [surface])

        // Restart: the store discards the stopped terminal and opens a new one.
        await rig.stack.service.discard(sessionId: session)
        #expect(rig.service.screenModel(for: session) == nil)
        let (_, again) = try await rig.open("echo again-$((3+3)); sleep 30")
        #expect(await eventually { again.output.text.contains("again-6") })
    }

    /// The helper going away (libghostty's child, here killed) is the pane's: it is
    /// refused with `TerminalPane.helperGoneText`, its bridge and surface go, and the
    /// terminal keeps running. Nothing reaps it, and input still reaches it.
    @Test func aDeadHelperLeavesTheTerminalRunning() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let (session, helper) = try await rig.open(#"echo up-$((1+1)); read go; echo after-$((2+2)); sleep 30"#)
        #expect(await eventually { helper.output.text.contains("up-2") })
        helper.terminate()
        #expect(await eventually { rig.pane(session)?.state == .refused(TerminalPane.helperGoneText) })
        #expect(rig.service.liveSessions.contains(session))
        try await rig.service.send(sessionId: session, text: "go\n")
        let model = try #require(rig.service.screenModel(for: session))
        #expect(await eventually { model.text(maxLines: 20).contains("after-4") })
    }

    /// What a live local terminal costs the app in descriptors, counted: its pty's
    /// master, the socket its bridge accepted from the helper (the bridge's listener
    /// is closed once it has), its link's socket and the server's end of it. Four,
    /// where libghostty's surface adds its own in the app. Counted over the whole
    /// descriptor table before and after, less the sockets standing in for the
    /// helpers; other suites open descriptors meanwhile, which can only add, so the
    /// least of three rounds is the measurement.
    @Test func aLiveTerminalCostsAtMostFourDescriptors() async throws {
        let count = 16
        var least = Int.max
        for _ in 0..<3 {
            let rig = try rig(realHelpers: false)
            let before = Self.openDescriptors()
            var sockets: [UnixTestSocket] = []
            for _ in 0..<count {
                sockets.append(try await rig.openWithSocket("echo up-$((1+1)); sleep 30").socket)
            }
            var seen = [Int32: String]()
            let arrived = await eventually(within: 20) {
                for socket in sockets where !(seen[socket.fd] ?? "").contains("up-2") {
                    var readable = pollfd(fd: socket.fd, events: Int16(POLLIN), revents: 0)
                    guard poll(&readable, 1, 0) > 0 else { continue }
                    var buffer = [UInt8](repeating: 0, count: 1 << 16)
                    let got = read(socket.fd, &buffer, buffer.count)
                    if got > 0 { seen[socket.fd, default: ""] += String(decoding: buffer[0..<got], as: UTF8.self) }
                }
                return seen.values.filter { $0.contains("up-2") }.count == count
            }
            #expect(arrived)
            let after = Self.openDescriptors()
            let added = after.subtracting(before).subtracting(sockets.map(\.fd)).count
            least = min(least, added)
            rig.tearDown()
        }
        print("MEASURE descriptors per live local terminal: \(Double(least) / Double(count))")
        #expect(least <= 4 * count)
    }

    private static func openDescriptors() -> Set<Int32> {
        let top = min(getdtablesize(), 1 << 16)
        return Set((0..<top).filter { fcntl($0, F_GETFD) != -1 })
    }

    /// Every live terminal's pane holds a connection to the server for as long as it
    /// lives, so more than the old cap of 64 must each get their own stream. Plain
    /// sockets stand in for the helpers, to keep it fast.
    @Test func moreThan64LiveTerminalsEachReceiveTheirOwnOutput() async throws {
        let rig = try rig(realHelpers: false)
        defer { rig.tearDown() }
        let count = 70
        var sessions: [String] = []
        for index in 0..<count {
            let (session, _) = try await rig.openWithSocket("printf 'own-%s-end' \(index); sleep 30")
            sessions.append(session)
        }
        #expect(await eventually(within: 20) { rig.stack.localServer?.connectionCount == count })
        var received = [String: [UInt8]]()
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, received.count < count
                || sessions.enumerated().contains(where: { index, session in
                    !String(decoding: received[session] ?? [], as: UTF8.self).contains("own-\(index)-end")
                }) {
            for session in sessions {
                guard let socket = rig.host.sockets[session] else { continue }
                var readable = pollfd(fd: socket.fd, events: Int16(POLLIN), revents: 0)
                guard poll(&readable, 1, 0) > 0 else { continue }
                var buffer = [UInt8](repeating: 0, count: 1 << 16)
                let got = read(socket.fd, &buffer, buffer.count)
                if got > 0 { received[session, default: []] += buffer[0..<got] }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        for (index, session) in sessions.enumerated() {
            let text = String(decoding: received[session] ?? [], as: UTF8.self)
            #expect(text.contains("own-\(index)-end"), "terminal \(index) did not get its output")
            #expect(text.components(separatedBy: "own-").count == 2, "terminal \(index) got another's")
        }
    }

    // MARK: The grid

    /// Opening a terminal, the pane's first claim sets the pty's grid; another
    /// viewer's claim imposes its grid on the pane, and the pty follows it; a user
    /// action in the pane takes the grid back. `stty size` in the child is the pty's
    /// word, read after each step.
    @Test func thePaneClaimsTheGridLosesItToAnotherViewerAndTakesItBack() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let (session, helper) = try await rig.open(
            "while read go; do echo size-$(stty size | tr ' ' x); done")
        let grid = try #require(rig.host.grids[session])
        #expect(await eventually { helper.output.bytes.starts(with: TerminalPaint.hardReset) })
        let model = try #require(rig.service.screenModel(for: session))

        // The pane comes on display: its first own grid is claimed.
        grid.paneChanged(ownGrid: TerminalSize(cols: 100, rows: 30))
        #expect(await eventually { model.size == TerminalSize(cols: 100, rows: 30) })
        helper.type(Array("go\n".utf8))
        #expect(await eventually { helper.output.text.contains("size-30x100") })
        #expect(grid.isOwner)

        // Another viewer claims: the pane is told, and shows that grid.
        let other = rig.stack.hub.attach(session: session, resize: .repaint) { _ in }
        rig.stack.hub.claim(connectionId: other, cols: 80, rows: 24)
        #expect(await eventually { rig.host.imposed[session]?.last == TerminalSize(cols: 80, rows: 24) })
        #expect(!grid.isOwner)
        helper.type(Array("go\n".utf8))
        #expect(await eventually { helper.output.text.contains("size-24x80") })
        // The pane's own grid changing meanwhile claims nothing. A claim is accepted
        // (and counted) synchronously on the main actor, so no wait is needed.
        let accepted = grid.claimsAccepted
        grid.paneChanged(ownGrid: TerminalSize(cols: 101, rows: 30))
        #expect(grid.claimsAccepted == accepted)
        #expect(!grid.isOwner)

        // A key in the pane: it claims its own grid at once, and fills the pane again.
        grid.userActed()
        #expect(await eventually { model.size == TerminalSize(cols: 101, rows: 30) })
        #expect(rig.host.imposed[session]?.last == .some(nil))
        helper.type(Array("go\n".utf8))
        #expect(await eventually { helper.output.text.contains("size-30x101") })
        #expect(grid.isOwner)
    }

    /// The owner's link is dropped and made again: the new attach names the grid the
    /// pane claimed last, so the pane claims its grid again on the new link and still
    /// owns it, and the new link carries both ways: another viewer's claim is imposed
    /// and a user action takes the grid back.
    @Test func afterAReconnectTheOwnerStillOwnsTheGrid() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let (session, helper) = try await rig.open("sleep 30")
        let grid = try #require(rig.host.grids[session])
        #expect(await eventually { helper.output.bytes.starts(with: TerminalPaint.hardReset) })
        let model = try #require(rig.service.screenModel(for: session))
        grid.paneChanged(ownGrid: TerminalSize(cols: 100, rows: 30))
        #expect(await eventually { model.size == TerminalSize(cols: 100, rows: 30) })

        // The attach's grid may have been imposed before the pane came on display,
        // and the claim's acceptance then returned the pane its own size. Settled once
        // the claim's answer has reached the main actor; the attach's `resize` came
        // ahead of it on the same link.
        #expect(await eventually { grid.awaitingAnswers == 0 })
        let imposedBefore = rig.host.imposed[session, default: []]
        #expect(imposedBefore.last ?? nil == nil)

        let acceptedBefore = grid.claimsAccepted
        let server = try #require(rig.stack.localServer)
        #expect(server.inspectConnections { shutdown($0, SHUT_RDWR) }.count == 1)
        #expect(await eventually { rig.links.count(session) == 2 })
        #expect(await eventually { occurrences(of: TerminalPaint.hardReset, in: helper.output.bytes) == 2 })
        // The claim made again on the new attach's `resize`, and its answer.
        #expect(await eventually { grid.claimsAccepted == acceptedBefore + 1 && grid.awaitingAnswers == 0 })
        #expect(grid.isOwner)
        // The pane owned the grid, so its view kept filling the pane while the link
        // was down and through the claim: nothing imposed.
        #expect(rig.host.imposed[session, default: []] == imposedBefore)

        let other = rig.stack.hub.attach(session: session, resize: .reflow) { _ in }
        rig.stack.hub.claim(connectionId: other, cols: 80, rows: 24)
        #expect(await eventually { rig.host.imposed[session]?.last == TerminalSize(cols: 80, rows: 24) })
        grid.userActed()
        #expect(await eventually { model.size == TerminalSize(cols: 100, rows: 30) })
        #expect(rig.host.imposed[session]?.last == .some(nil))
    }
}

// MARK: When the pty is read

/// The core reads a terminal from its open, with no viewer: the model has every byte,
/// and a viewer that joins later is given it in its snapshot.
@MainActor
@Suite struct OwnPaneReadStartTests {
    /// A child that prints at once is read with nothing attached: the model holds
    /// its output, and the stream carried it (`onOutput`).
    @Test func aTerminalIsReadFromItsOpen() async throws {
        let stack = GhosttyStack.testing()
        defer { stack.shutDown() }
        let session = try await stack.service.open(folder: folder, existingWindowId: nil,
                                                   command: "echo p2-$((9+9)); sleep 30").sessionId
        let model = try #require(stack.ghosttyService?.screenModel(for: session))
        #expect(await eventually { model.text(maxLines: 10).contains("p2-18") })
    }

    /// A pane that attaches after the child printed gets that output in its snapshot,
    /// which comes right after its `resize`: nothing of it is lost to the pane, the
    /// model holds it. Fed to a fresh terminal, snapshot and data show what the model
    /// shows.
    @Test func aPaneAttachingLaterGetsTheEarlierOutputInItsSnapshot() async throws {
        let stack = GhosttyStack.testing()
        defer { stack.shutDown() }
        let session = try await stack.service.open(folder: folder, existingWindowId: nil,
                                                   command: "echo early-$((5+6)); sleep 30").sessionId
        let model = try #require(stack.ghosttyService?.screenModel(for: session))
        #expect(await eventually { model.text(maxLines: 10).contains("early-11") })

        let log = MessageLog()
        let viewer = stack.hub.attachLocal(session: session, resize: .reflow) { log.add($0) }
        defer { stack.hub.detach(connectionId: viewer) }
        #expect(await eventually { log.messages.count >= 2 })
        guard case .resize = log.messages.first, case let .snapshot(bytes)? = log.messages.dropFirst().first else {
            Issue.record("the attach did not start with a resize and a snapshot: \(log.messages.prefix(2))")
            return
        }
        let fresh = try GhosttyVtTerminal(size: GhosttyService.initialSize, scrollbackLines: 100)
        fresh.write(bytes)
        #expect(fresh.text(maxLines: 10).contains("early-11"))
        let fed = try GhosttyVtTerminal(size: GhosttyService.initialSize, scrollbackLines: 100)
        fed.write(log.fed)
        #expect(fed.text(maxLines: 10) == model.text(maxLines: 10))
    }

    /// A terminal closed right after its open, whatever its read had reached, leaves
    /// nothing behind: no census entry, model, writer or resizer, an attach is told it
    /// ended, input is refused, and its child is gone.
    @Test func aTerminalClosedAtOnceLeavesNothingRunning() async throws {
        let ended = Reports()
        let service = GhosttyService(onOutput: { _, _ in },
                                     onStreamEnded: { ended.add($0) },
                                     onTerminated: { _ in })
        defer { service.closeAll() }
        // A marker only this child's command line carries, so its process can be
        // looked for by name.
        let marker = "\(Int.random(in: 100_000...999_999))"
        let session = try await service.open(folder: folder, existingWindowId: nil,
                                             command: "exec sleep 30.\(marker)").sessionId
        try await service.close(sessionId: session)
        #expect(service.liveSessions.isEmpty)
        #expect(service.shared.liveSessions.isEmpty)
        #expect(service.screenModel(for: session) == nil)
        #expect(service.shared.writer(for: session) == nil)
        #expect(service.shared.resizer(for: session) == nil)
        #expect(ended.all == [session])
        await #expect(throws: (any Error).self) {
            try await service.send(sessionId: session, text: "x")
        }
        #expect(await eventually { !Self.running("sleep 30.\(marker)") })
    }

    /// Whether a process whose command line contains `pattern` is running.
    private static func running(_ pattern: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-f", pattern]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return true }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
