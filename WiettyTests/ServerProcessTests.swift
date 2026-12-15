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
    /// test's own. Its environment is built here and holds nothing of the test host's:
    /// with the XCTest variables it would take itself for a test host and empty the
    /// sandbox this suite runs in.
    private func launch(in directory: ServerDirectory) throws -> RunningServer {
        let server = try #require(Bundle.main.url(forAuxiliaryExecutable: "wietty-server"))
        let process = Process()
        process.executableURL = server
        process.environment = [
            "HOME": directory.home.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": NSTemporaryDirectory(),
            SettingsDirectory.environmentKey: directory.url.path,
        ]
        process.standardInput = FileHandle.nullDevice
        // Both streams into one file of the test's, which a test reads for emptiness:
        // a server that starts and stops writes nothing (and so no secret) to either.
        FileManager.default.createFile(atPath: directory.output.path, contents: nil)
        let output = try FileHandle(forWritingTo: directory.output)
        defer { try? output.close() }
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

    /// A terminal belongs to the server, not to the client that opened it: after that
    /// client is gone, a second one lists the row with the same session, still running.
    @Test func aTerminalOutlivesItsClient() async throws {
        let directory = try ServerDirectory()
        defer { directory.remove() }
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)

        let first = await connectedStore(directory)
        let workspace = try await first.createWorkspace(at: directory.work.path)
        let opened = try await first.openTerminal(in: workspace, kind: RowKind.terminal)
        await controlUntil("the opened row in the first client's state") {
            first.workspaces.first { $0.id == workspace }?.terminals.contains { $0.id == opened.terminal } == true
        }
        first.stop()

        let second = await connectedStore(directory)
        defer { second.stop() }
        let row = try #require(second.workspaces.first { $0.id == workspace }?
            .terminals.first { $0.id == opened.terminal })
        #expect(row.session == opened.session)
        #expect(!row.session.isEmpty)
        #expect(!row.exited)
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
    /// the sandbox is still there, and so are the host's control socket and its lock.
    @Test func theTestHostsSandboxIsLeftAlone() async throws {
        let sandbox = SettingsDirectory.url
        let host = CoreRuntime.defaultEndpoints(in: sandbox)
        try #require(!host.control.isEmpty)
        await controlUntil("the host's control socket") { exists(host.control) }
        let marker = sandbox.appendingPathComponent("server-process-\(UUID().uuidString)")
        try Data().write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }

        let directory = try ServerDirectory()
        defer { directory.remove() }
        let server = try launch(in: directory)
        defer { server.end() }
        try await ready(directory, server)
        server.process.terminate()
        let exited = await server.exits(within: .seconds(5))
        #expect(exited)

        #expect(exists(marker.path))
        #expect(exists(host.control))
        #expect(throws: ServerLockError.held) {
            _ = try ServerLock(at: CoreRuntime.defaultLock(in: sandbox))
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
}
