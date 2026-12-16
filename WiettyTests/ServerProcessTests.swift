import Darwin
import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// `wietty-server` as a real process: the executable the app bundle carries, launched on
/// a settings directory of the test's own with an environment built here, and a client
/// of the package on its control socket.
///
/// Every server a test starts is ended before the test ends, on every path: by the
/// test itself through `server.stop` or a signal, else by `RunningServer.end` in a
/// `defer`, which sends SIGTERM, waits, and kills the process it spawned as a last
/// resort.
@Suite(.serialized) @MainActor struct ServerProcessTests {
    /// A settings directory under the temporary directory, short enough for its fixed
    /// socket names (`control.sock`, `stream.sock`) to fit a socket address, with a
    /// home of its own beside the files and a folder to add as a workspace.
    ///
    /// The server is given that home and not the real one: a terminal it opens runs a
    /// login shell, which reads and writes under `HOME` (history, start up files).
    private struct ServerDirectory {
        let url: URL
        var home: URL { url.appendingPathComponent("home", isDirectory: true) }
        var work: URL { url.appendingPathComponent("work", isDirectory: true) }
        /// What every server launched on this directory wrote to standard output and error.
        var output: URL { url.appendingPathComponent("server-output") }
        var endpoints: LocalEndpoints { LocalSocketPaths.fixed(in: url) }
        /// What a server launched on this directory is given, and nothing of the test
        /// host's: with the XCTest variables it would take itself for a test host and
        /// empty the sandbox this suite runs in.
        var environment: [String: String] {
            [
                "HOME": home.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "TMPDIR": NSTemporaryDirectory(),
                SettingsDirectory.environmentKey: url.path,
            ]
        }

        init() throws {
            let name = "wsv-" + UUID().uuidString.prefix(8).lowercased()
            url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent(name, isDirectory: true)
            let files = FileManager.default
            try files.createDirectory(at: home, withIntermediateDirectories: true)
            try files.createDirectory(at: work, withIntermediateDirectories: true)
            // An empty start up file, so the login shell asks nothing of a new user.
            try Data().write(to: home.appendingPathComponent(".zshrc"))
            // Remote access off, and the MCP host on a port nobody uses.
            try WiettyConfigFile(url: url.appendingPathComponent("config")).write([
                (SettingsKeys.remoteEnabled, "false"),
                (SettingsKeys.mcpPort, String(try Self.freePort())),
            ])
            // Made here, while the directory can still be written to: a test may take
            // that away before it launches.
            try Data().write(to: output)
        }

        func remove() {
            try? FileManager.default.removeItem(at: url)
        }

        /// A TCP port on 127.0.0.1 the system just handed out and nobody holds.
        private static func freePort() throws -> Int {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            try #require(descriptor >= 0)
            defer { close(descriptor) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            try #require(bound == 0)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(descriptor, $0, &length)
                }
            }
            try #require(named == 0)
            return Int(UInt16(bigEndian: address.sin_port))
        }
    }

    /// A server process this test spawned.
    @MainActor private final class RunningServer {
        let process: Process

        init(_ process: Process) { self.process = process }

        /// Ends the process if it still runs: SIGTERM, up to five seconds, then SIGKILL
        /// of the pid this test spawned. Synchronous, for a `defer`.
        func end() {
            guard process.isRunning else { return }
            process.terminate()
            let deadline = Date(timeIntervalSinceNow: 5)
            while process.isRunning, Date() < deadline { usleep(10_000) }
            if process.isRunning {
                Issue.record("wietty-server \(process.processIdentifier) ignored SIGTERM and was killed")
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
        }

        /// Whether the process exits within `limit`.
        func exits(within limit: Duration) async -> Bool {
            let deadline = ContinuousClock.now + limit
            while process.isRunning {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }
    }

    /// A `wietty-server` of the test host's bundle on a settings directory of the
    /// test's own, with the directory's `environment`.
    private func launch(in directory: ServerDirectory) throws -> RunningServer {
        let server = try #require(Bundle.main.url(forAuxiliaryExecutable: "wietty-server"))
        let process = Process()
        process.executableURL = server
        process.environment = directory.environment
        process.standardInput = FileHandle.nullDevice
        // Both streams into one file of the test's, which a test reads for emptiness:
        // a server that starts and stops writes nothing (and so no secret) to either.
        let output = try FileHandle(forWritingTo: directory.output)
        defer { try? output.close() }
        // After what an earlier server on this directory wrote.
        try output.seekToEnd()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        return RunningServer(process)
    }

    /// Whether something accepts a connection on the Unix socket at `path`.
    private func accepts(_ path: String) -> Bool {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
    }

    private func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Waits (at most ten seconds) for the server's control socket to accept.
    private func ready(_ directory: ServerDirectory, _ server: RunningServer,
                       sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let path = directory.endpoints.control
        try #require(!path.isEmpty, sourceLocation: sourceLocation)
        let deadline = ContinuousClock.now + .seconds(10)
        while !accepts(path) {
            try #require(server.process.isRunning, "the server exited before it listened",
                         sourceLocation: sourceLocation)
            try #require(ContinuousClock.now < deadline, "the control socket never accepted",
                         sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// A started store on the server's control socket, once it has its first state
    /// with the `settings` part.
    private func connectedStore(_ directory: ServerDirectory,
                                sourceLocation: SourceLocation = #_sourceLocation) async -> WorkspaceStore {
        let path = directory.endpoints.control
        let store = WorkspaceStore.local(path: { path }, requestTimeout: .seconds(10), retryDelay: .seconds(3600))
        store.start()
        await controlUntil("a state with the settings part", sourceLocation: sourceLocation) {
            store.state == .connected && store.settings != nil
        }
        return store
    }

    // MARK: - Tests

    /// The directory's fixed names are used (its path is short), a client reaches a
    /// state, and the build the server reports is known and is this process's own: the
    /// test host loads the same two frameworks from the same build products.
    @Test func aClientGetsStateFromTheRealServer() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let endpoints = directory.endpoints
        let base = directory.url.standardizedFileURL.path
        #expect(endpoints.control == base + "/" + LocalSocketPaths.fixedControlName)
        #expect(endpoints.stream == base + "/" + LocalSocketPaths.fixedStreamName)

        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        let store = await connectedStore(directory)
        defer { store.stop() }

        let build = try #require(store.settings?.server?.build)
        #expect(BuildIdentity.isKnown(build), "the server reports \(build)")
        #expect(BuildIdentity.isKnown(BuildIdentity.current))
        #expect(build == BuildIdentity.current)
        #expect(exists(endpoints.stream))
    }

    /// A terminal belongs to the server, not to the client that opened it. The first
    /// client types a command that leaves a mark and goes; a second one lists the row
    /// with the same session, still running, sees the first mark made and types a
    /// second command, whose mark proves the shell still reads its terminal after the
    /// client that opened it left.
    @Test func aTerminalOutlivesItsClient() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        let firstMark = directory.url.appendingPathComponent("mark-first")
        let secondMark = directory.url.appendingPathComponent("mark-second")

        let first = await connectedStore(directory)
        let workspace = try await first.createWorkspace(at: directory.work.path)
        let opened = try await first.openTerminal(in: workspace, kind: RowKind.terminal)
        await controlUntil("the opened row in the first client's state") {
            first.workspaces.first { $0.id == workspace }?.terminals.contains { $0.id == opened.terminal } == true
        }
        try await first.send(terminal: opened.terminal, text: "touch '\(firstMark.path)'\r")
        first.stop()

        let second = await connectedStore(directory)
        defer { second.stop() }
        let row = try #require(second.workspaces.first { $0.id == workspace }?
            .terminals.first { $0.id == opened.terminal })
        #expect(row.session == opened.session)
        #expect(!row.session.isEmpty)
        #expect(!row.exited)
        await controlUntil("the first client's mark") { FileManager.default.fileExists(atPath: firstMark.path) }
        try await second.send(terminal: opened.terminal, text: "touch '\(secondMark.path)'\r")
        await controlUntil("the second client's mark") { FileManager.default.fileExists(atPath: secondMark.path) }
        let still = second.workspaces.first { $0.id == workspace }?.terminals.first { $0.id == opened.terminal }
        #expect(still?.session == opened.session)
        #expect(still?.exited == false)
    }

    /// A second server on a directory that has one exits 75 at once, having taken
    /// nothing from the first, which still answers a new client.
    @Test func aSecondServerOnTheSameDirectoryExitsAndTheFirstStillAnswers() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let first = try launch(in: directory)
        defer { first.end() }
        try await ready(directory, first)

        let second = try launch(in: directory)
        defer { second.end() }
        let exited = await second.exits(within: .seconds(10))
        #expect(exited)
        if !second.process.isRunning {
            #expect(second.process.terminationReason == .exit)
            #expect(second.process.terminationStatus == ServerExit.lockHeld)
        }
        // A held lock is an answer, not a failure: nothing is written.
        #expect(try Data(contentsOf: directory.output).isEmpty)

        #expect(first.process.isRunning)
        let store = await connectedStore(directory)
        defer { store.stop() }
        #expect(store.settings?.server != nil)
    }

    /// `server.stop` is answered, then the process stops its core and exits 0, which
    /// removes both sockets.
    @Test func serverStopEndsTheProcessAndRemovesTheSockets() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        let store = await connectedStore(directory)
        defer { store.stop() }

        try await store.stopServer()
        let exited = await server.exits(within: .seconds(5))
        #expect(exited)
        if !server.process.isRunning {
            #expect(server.process.terminationReason == .exit)
            #expect(server.process.terminationStatus == ServerExit.stopped)
        }
        #expect(!exists(directory.endpoints.control))
        #expect(!exists(directory.endpoints.stream))
    }

    /// SIGTERM does what `server.stop` does.
    @Test func aTerminationSignalDoesTheSame() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)

        server.process.terminate()
        let exited = await server.exits(within: .seconds(5))
        #expect(exited)
        if !server.process.isRunning {
            #expect(server.process.terminationReason == .exit)
            #expect(server.process.terminationStatus == ServerExit.stopped)
        }
        #expect(!exists(directory.endpoints.control))
        #expect(!exists(directory.endpoints.stream))
    }

    /// The server is no test host and leaves the test host's sandbox alone, though both
    /// have the same temporary directory: after a server started and stopped, a file of
    /// the sandbox is still there, no socket was bound in it and its lock is free. (The
    /// test host serves nothing itself: it launches no server.)
    @Test func theTestHostsSandboxIsLeftAlone() async throws {
        let sandbox = SettingsDirectory.url
        let host = LocalSocketPaths.fixed(in: sandbox)
        try #require(!host.control.isEmpty)
        let marker = sandbox.appendingPathComponent("server-process-\(UUID().uuidString)")
        try Data().write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }

        let directory = try ServerDirectory()
        defer { directory.remove() }
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        #expect(!exists(host.control))
        #expect(!exists(host.stream))
        server.process.terminate()
        let exited = await server.exits(within: .seconds(5))
        #expect(exited)

        #expect(exists(marker.path))
        #expect(!exists(host.control))
        // Taken and let go at once: nobody held it.
        #expect(throws: Never.self) {
            _ = try ServerLock(at: sandbox.appendingPathComponent(ServerLock.fileName))
        }
    }

    /// The remote access token is the directory's own file, readable by its owner only.
    /// Its contents are not read. A server that started and stopped wrote nothing to
    /// standard output or error, so nothing there can carry it.
    @Test func theTokenIsTheDirectorysOwn() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        let store = await connectedStore(directory)
        try await store.stopServer()
        store.stop()
        let exited = await server.exits(within: .seconds(5))
        #expect(exited)

        let token = directory.url.appendingPathComponent(RemoteAccessToken.fileName)
        let attributes = try FileManager.default.attributesOfItem(atPath: token.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try Data(contentsOf: directory.output).isEmpty)
    }

    /// A managed process the server starts is not handed the server's own signal
    /// state: a stop (SIGINT, then SIGTERM after the grace, then SIGKILL) ends a
    /// `sleep 30` at once, not after the grace of five seconds.
    @Test func aStoppedProcessEndsWithoutWaitingOutItsGrace() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        try Data(#"""
            {"agents": [], "terminals": [],
             "processes": {"sleeper": {"command": "sleep 30", "kind": "long_running"}}}
            """#.utf8).write(to: directory.work.appendingPathComponent(ConfigFile.fileName))
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        let store = await connectedStore(directory)
        defer { store.stop() }

        let added = try await store.addWorkspace(at: directory.work.path)
        let workspace = added.workspace
        #expect(added.needsApproval)
        await controlUntil("the file's lines waiting") { store.config(of: workspace)?.pending.isEmpty == false }
        try await store.approveConfig(of: workspace, commands: store.config(of: workspace)?.pending ?? [])
        func sleeper() -> JobRow? { store.jobs(of: workspace)?.processes.first { $0.name == "sleeper" } }
        await controlUntil("the sleeper's row") { sleeper() != nil }

        let job = JobRef(workspace: workspace, kind: .process, name: "sleeper")
        try await store.startJob(job)
        await controlUntil("the sleeper running") { sleeper()?.state == .running }
        let stopped = ContinuousClock.now
        try await store.stopJob(job)
        // Long enough for the whole escalation, so a run that waits it out is measured
        // and not cut off.
        let deadline = ContinuousClock.now + .seconds(15)
        let busy: Set<JobState> = [.starting, .running, .stopping]
        while let state = sleeper()?.state, busy.contains(state), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let took = ContinuousClock.now - stopped
        #expect(sleeper().map { !busy.contains($0.state) } == true, "still \(String(describing: sleeper()?.state))")
        #expect(took < .seconds(2), "the stop took \(took)")
    }

    /// SIGHUP and SIGPIPE are caught and do nothing: the server keeps serving.
    @Test func aHangupOrABrokenPipeLeavesTheServerRunning() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)

        kill(server.process.processIdentifier, SIGHUP)
        kill(server.process.processIdentifier, SIGPIPE)
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.process.isRunning)
        let store = await connectedStore(directory)
        defer { store.stop() }
        #expect(store.settings?.server != nil)
    }

    /// A server whose control socket cannot be bound serves nobody, so it stops and
    /// exits 1 with one line saying why, rather than holding the lock unreachable. The
    /// obstacle is a directory with a file in it at `control.sock`: the bind renames
    /// the new socket onto the path, which fails on a directory.
    @Test func aControlSocketThatCannotBeBoundExitsOne() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let control = URL(fileURLWithPath: directory.endpoints.control)
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        try Data().write(to: control.appendingPathComponent("obstacle"))

        let server = try launch(in: directory)
        defer { server.end() }
        let exited = await server.exits(within: .seconds(10))
        #expect(exited)
        if !server.process.isRunning {
            #expect(server.process.terminationReason == .exit)
            #expect(server.process.terminationStatus == ServerExit.failed)
        }
        let output = String(decoding: try Data(contentsOf: directory.output), as: UTF8.self)
        let lines = output.split(separator: "\n")
        #expect(lines.count == 1, "output: \(output)")
        #expect(lines.first?.hasPrefix("wietty-server: ") == true)
        #expect(lines.first?.contains("control socket") == true)
        #expect(!exists(directory.endpoints.stream))
        // Let go with the process.
        #expect(throws: Never.self) {
            _ = try ServerLock(at: directory.url.appendingPathComponent(ServerLock.fileName))
        }
    }

    /// A lock that cannot be made (the directory cannot be written to) is no answer
    /// from another server: exit 1, with one line naming the lock file.
    @Test func aLockThatCannotBeMadeExitsOne() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        try #require(chmod(directory.url.path, 0o500) == 0)
        defer { chmod(directory.url.path, 0o700) }

        let server = try launch(in: directory)
        defer { server.end() }
        let exited = await server.exits(within: .seconds(10))
        #expect(exited)
        if !server.process.isRunning {
            #expect(server.process.terminationReason == .exit)
            #expect(server.process.terminationStatus == ServerExit.failed)
        }
        let output = String(decoding: try Data(contentsOf: directory.output), as: UTF8.self)
        #expect(output == "wietty-server: could not lock \(ServerLock.fileName) (Permission denied)\n",
                "output: \(output)")
    }

    // MARK: - Through the app's launcher

    /// The app's launcher on the test host's `wietty-server`, with the directory's
    /// environment in place of the test host's.
    private func launcher(for directory: ServerDirectory) throws -> ServerLauncher {
        let server = try #require(Bundle.main.url(forAuxiliaryExecutable: "wietty-server"))
        return ServerLauncher(executable: server, environment: directory.environment)
    }

    /// Ends a server the launcher spawned, if it still runs, and reaps it: SIGTERM, up
    /// to five seconds, then SIGKILL of that pid. Returns its exit status when it was
    /// reaped here, nil when it was gone already (the launcher reaped it). Synchronous,
    /// for a `defer`; it blocks the main actor, so the launcher's own reaping cannot
    /// run meanwhile.
    @discardableResult
    private func end(_ pid: pid_t) -> Int32? {
        guard kill(pid, 0) == 0 else { return nil }
        kill(pid, SIGTERM)
        let deadline = Date(timeIntervalSinceNow: 5)
        var status: Int32 = 0
        while Date() < deadline {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return status & 0x7f == 0 ? (status >> 8) & 0xff : -1 }
            if result == -1 { return nil }
            usleep(10_000)
        }
        Issue.record("wietty-server \(pid) ignored SIGTERM and was killed")
        kill(pid, SIGKILL)
        waitpid(pid, &status, 0)
        return -1
    }

    /// Waits (at most ten seconds) for the directory's control socket to accept, with
    /// the window's own probe.
    private func probed(_ directory: ServerDirectory, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !ServerRuntime.connects(directory.endpoints.control) {
            try #require(ContinuousClock.now < deadline, "the control socket never accepted",
                         sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The server the app launches comes up, outlives the launcher that started it, is
    /// in a session of its own with no controlling terminal, and stops on SIGTERM.
    @Test func theLaunchedServerOutlivesItsLauncherInASessionOfItsOwn() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        var launcher: ServerLauncher? = try launcher(for: directory)
        let pid = try #require(launcher).spawn(exited: { _ in })
        var ended = false
        defer { if !ended { end(pid) } }
        try await probed(directory)

        launcher = nil
        try await Task.sleep(for: .milliseconds(200))
        #expect(kill(pid, 0) == 0)
        #expect(ServerRuntime.connects(directory.endpoints.control))
        #expect(getsid(pid) == pid)
        #expect(getsid(pid) != getsid(0))
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "tty=", "-p", String(pid)]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try ps.run()
        ps.waitUntilExit()
        let tty = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(tty == "??")

        ended = true
        #expect(end(pid) == ServerExit.stopped)
        #expect(!exists(directory.endpoints.control))
    }

    /// Two windows at the same moment both find no server and both launch one on the
    /// same directory: one child takes the lock and serves, the other exits 75, and
    /// the launcher reports that status.
    @Test func twoLaunchesAtOnceEndOnOneServer() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let first = try launcher(for: directory)
        let second = try launcher(for: directory)
        var statuses: [Int: Int32] = [:]
        // Each child's end is registered before the next spawn, so a second spawn that
        // throws leaves no first child behind.
        let firstPid = try first.spawn(exited: { statuses[0] = $0 })
        defer { end(firstPid) }
        let secondPid = try second.spawn(exited: { statuses[1] = $0 })
        defer { end(secondPid) }
        let pids = [firstPid, secondPid]
        try await probed(directory)
        await controlUntil("one of the two exited") { !statuses.isEmpty }
        #expect(statuses.count == 1)
        #expect(Array(statuses.values) == [ServerExit.lockHeld])
        let serving = statuses[0] == nil ? 0 : 1
        #expect(kill(pids[serving], 0) == 0)
        #expect(ServerRuntime.connects(directory.endpoints.control))
    }
    /// The app's launcher, keeping the pid of each server it spawned, so the test can
    /// end it.
    @MainActor private final class PidLauncher: ServerLaunching {
        let launcher: ServerLauncher
        var pids: [pid_t] = []

        init(_ launcher: ServerLauncher) { self.launcher = launcher }

        func launch(exited: @escaping @MainActor (Int32) -> Void) throws {
            pids.append(try launcher.spawn(exited: exited))
        }
    }

    /// Restart Server as the window runs it, on real processes: a server with an open
    /// terminal is stopped through the local store's `server.stop`, its process exits 0,
    /// a new one is launched through the app's launcher on the same directory, and the
    /// same store connects to it by itself, which reports this build and no longer has
    /// the old terminal running.
    @Test func aRestartThroughTheWindowEndsOnANewServer() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let old = try launch(in: directory)
        defer { old.end() }
        try await ready(directory, old)
        let pidLauncher = PidLauncher(try launcher(for: directory))
        defer { for pid in pidLauncher.pids { end(pid) } }
        let runtime = ServerRuntime(endpoints: directory.endpoints, launcher: pidLauncher, testHost: false)

        let store = await connectedStore(directory)
        defer { store.stop() }
        let workspace = try await store.createWorkspace(at: directory.work.path)
        let opened = try await store.openTerminal(in: workspace, kind: RowKind.terminal)
        await controlUntil("the opened row in the state") {
            ServerMismatch.openTerminals(in: store.workspaces) == 1
        }

        let outcome = await ServerControl(store: store, runtime: runtime).restart()
        #expect(outcome == .restarted)
        #expect(await old.exits(within: .seconds(5)))
        if !old.process.isRunning {
            #expect(old.process.terminationReason == .exit)
            #expect(old.process.terminationStatus == ServerExit.stopped)
        }
        #expect(pidLauncher.pids.count == 1)
        if let pid = pidLauncher.pids.first { #expect(kill(pid, 0) == 0) }
        #expect(runtime.failure == nil)

        await controlUntil("the store connected to the new server") {
            store.state == .connected && store.settings?.server?.build == BuildIdentity.current
                && !store.workspaces.contains { $0.terminals.contains { $0.session == opened.session } }
        }
        #expect(store.workspaces.contains { $0.id == workspace })
        #expect(ServerMismatch.openTerminals(in: store.workspaces) == 0)
    }

    // MARK: - The managed processes of a stopped server

    /// Writes a workspace into the directory's `work` folder whose one process,
    /// `sleeper`, writes its pid to `work/pid` and becomes a `sleep 300`.
    private func writeSleeperWorkspace(_ directory: ServerDirectory) throws {
        try Data("echo $$ > pid\nexec /bin/sleep 300\n".utf8)
            .write(to: directory.work.appendingPathComponent("sleeper.sh"))
        try Data(#"""
            {"agents": [], "terminals": [],
             "processes": {"sleeper": {"command": "/bin/sh sleeper.sh", "kind": "long_running"}}}
            """#.utf8).write(to: directory.work.appendingPathComponent(ConfigFile.fileName))
    }

    /// Adds the sleeper's workspace through `store`, approves its lines, starts the
    /// sleeper and returns its pid once it wrote it.
    private func startedSleeper(_ directory: ServerDirectory, through store: WorkspaceStore,
                                sourceLocation: SourceLocation = #_sourceLocation) async throws -> pid_t {
        let added = try await store.addWorkspace(at: directory.work.path)
        let workspace = added.workspace
        await controlUntil("the file's lines waiting", sourceLocation: sourceLocation) {
            store.config(of: workspace)?.pending.isEmpty == false
        }
        try await store.approveConfig(of: workspace, commands: store.config(of: workspace)?.pending ?? [])
        await controlUntil("the sleeper's row", sourceLocation: sourceLocation) {
            store.jobs(of: workspace)?.processes.contains { $0.name == "sleeper" } == true
        }
        try await store.startJob(JobRef(workspace: workspace, kind: .process, name: "sleeper"))
        let file = directory.work.appendingPathComponent("pid")
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
            try #require(ContinuousClock.now < deadline, "the sleeper never wrote its pid",
                         sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Whether `pid` is gone within `limit`.
    private func gone(_ pid: pid_t, within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while kill(pid, 0) == 0 || errno != ESRCH {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// `server.stop` ends the managed processes before the server exits: a running
    /// `sleep 300` is gone, though nothing would hang it up.
    @Test func serverStopEndsTheManagedProcesses() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        try writeSleeperWorkspace(directory)
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        let store = await connectedStore(directory)
        defer { store.stop() }
        let pid = try await startedSleeper(directory, through: store)
        // A sleeper the server left is killed here, so no run leaves one behind.
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }

        try await store.stopServer()
        let exited = await server.exits(within: .seconds(5))
        #expect(exited)
        if !server.process.isRunning {
            #expect(server.process.terminationReason == .exit)
            #expect(server.process.terminationStatus == ServerExit.stopped)
        }
        #expect(await gone(pid, within: .seconds(2)), "the sleeper \(pid) outlived the server")
    }

    /// A server killed with SIGKILL takes its managed processes with it: the kernel
    /// hangs up a process whose controlling terminal is the pty the server held. Both
    /// socket files stay, and a second server comes up on them.
    @Test func aKilledServerTakesItsManagedProcessesWithIt() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        try writeSleeperWorkspace(directory)
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        let store = await connectedStore(directory)
        defer { store.stop() }
        let pid = try await startedSleeper(directory, through: store)
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }

        kill(server.process.processIdentifier, SIGKILL)
        let exited = await server.exits(within: .seconds(5))
        #expect(exited)
        #expect(await gone(pid, within: .seconds(3)), "the sleeper \(pid) outlived a killed server")
        #expect(exists(directory.endpoints.control))
        #expect(exists(directory.endpoints.stream))
        #expect(!accepts(directory.endpoints.control))

        let next = try launch(in: directory)
        defer { next.end() }
        try await ready(directory, next)
    }

    /// The same for a terminal's shell and the command running in its foreground.
    @Test func aKilledServerTakesItsTerminalsWithIt() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        let store = await connectedStore(directory)
        defer { store.stop() }
        let workspace = try await store.createWorkspace(at: directory.work.path)
        let opened = try await store.openTerminal(in: workspace, kind: RowKind.terminal)
        let shellFile = directory.work.appendingPathComponent("shell-pid")
        let sleepFile = directory.work.appendingPathComponent("sleep-pid")
        try await store.send(terminal: opened.terminal, text:
            "echo $$ > '\(shellFile.path)'; sh -c \"echo \\$\\$ > '\(sleepFile.path)'; exec sleep 300\"\r")
        func pidRead(from file: URL) -> pid_t? {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var shell: pid_t = 0
        var sleeper: pid_t = 0
        await controlUntil("the shell's and the sleeper's pid") {
            guard let a = pidRead(from: shellFile), let b = pidRead(from: sleepFile) else { return false }
            shell = a
            sleeper = b
            return true
        }
        // A pid of 0 would make the `kill` below signal this process's own group.
        try #require(shell > 0 && sleeper > 0)
        defer {
            for pid in [shell, sleeper] where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }

        kill(server.process.processIdentifier, SIGKILL)
        #expect(await server.exits(within: .seconds(5)))
        #expect(await gone(shell, within: .seconds(3)), "the shell \(shell) outlived a killed server")
        #expect(await gone(sleeper, within: .seconds(3)), "the command \(sleeper) outlived a killed server")
    }

    /// A server the app launched leads a session with no controlling terminal, and a
    /// managed process's pty does not become one: `forkpty` opens the pty's slave
    /// where the server does not acquire it.
    @Test func aManagedProcessGivesTheServerNoControllingTerminal() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        try writeSleeperWorkspace(directory)
        let pid = try launcher(for: directory).spawn(exited: { _ in })
        defer { end(pid) }
        try await probed(directory)
        let store = await connectedStore(directory)
        defer { store.stop() }
        let sleeper = try await startedSleeper(directory, through: store)
        defer { if kill(sleeper, 0) == 0 { kill(sleeper, SIGKILL) } }

        #expect(getsid(pid) == pid)
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "tty=", "-p", String(pid)]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try ps.run()
        ps.waitUntilExit()
        let tty = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(tty == "??")
    }
}
