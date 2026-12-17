import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// Two socket paths of a test's own, in the temporary directory: `sun_path` has no room
/// for the sandbox's longer one. Flat names, `<prefix>-<id>-c.sock` and `-s.sock`.
func testCoreEndpoints(prefix: String = "cr") -> LocalEndpoints {
    let id = UUID().uuidString.prefix(8)
    return LocalEndpoints(control: NSTemporaryDirectory() + "\(prefix)-\(id)-c.sock",
                          stream: NSTemporaryDirectory() + "\(prefix)-\(id)-s.sock")
}

/// A core of the test's own and the window's terminal stack on it, wired as the app
/// wires the two (`WiettyApp.init` on the server's endpoints): the stack's panes connect
/// to the core's stream socket. The one place the test target writes that wiring. The
/// core takes no lock (`CoreRuntime.Overrides.lock`), so any number of these run at once.
///
/// The app makes no core: its server is a process of its own, and the test host
/// launches none. A test that needs a core makes this one in the test process, with
/// overrides for all that could meet another test's: both sockets on paths of the
/// test's own, the remote server and the MCP host on 127.0.0.1 and ports the system
/// chooses, a defaults suite, a config and a profile file of its own. The models start
/// from `profile`, written to that file before the core is made, as the app's core
/// starts from the profile its window last sent; never from the sandbox's file, which
/// the test host's own window writes.
///
/// Nothing is started: a test that wants the control channel or the servers calls
/// `core.start`. `end` stops whatever was. A defaults suite that cannot be made or a
/// profile that cannot be written fails the test here, rather than letting the core
/// fall back to the sandbox's.
@MainActor
final class TestCore {
    let core: CoreRuntime
    let terminals: TerminalStack
    private let suite = "test.\(UUID().uuidString)"
    private let directory: URL

    /// The core's terminals: service, hub, monitor and the stream's server.
    var stack: GhosttyStack { core.stack }
    /// The core's terminal service.
    var service: any TerminalService { core.stack.service }

    /// - Parameters:
    ///   - host: the window's surface host. A fake one has no panes.
    ///   - helperPath: the window's helper, a path that passes the check by default.
    ///   - profile: what the core's models start with.
    ///   - models: builds each terminal's model, and can refuse one.
    ///   - remoteConnections: the window's connections, for panes of another Mac.
    init(host: any GhosttyConfiguring = FakeSurfaceHost(), helperPath: String? = "/usr/bin/true",
         profile: TerminalProfile = .ghosttyDefault, models: RefusingModels? = nil,
         remoteConnections: RemoteConnectionsStore? = nil) throws {
        directory = TestScratch.root.appendingPathComponent("core-\(UUID().uuidString)", isDirectory: true)
        let profileFile = TerminalProfileFile(url: directory.appendingPathComponent("terminal-profile.json"))
        try profileFile.write(profile.settings)
        let defaults = try #require(UserDefaults(suiteName: suite))
        var overrides = CoreRuntime.Overrides()
        overrides.endpoints = testCoreEndpoints(prefix: "tc")
        overrides.remoteHost = "127.0.0.1"
        overrides.remotePort = 0
        overrides.mcpPort = 0
        overrides.defaults = defaults
        overrides.config = WiettyConfigFile(url: directory.appendingPathComponent("config"))
        overrides.profileFile = profileFile
        if let models { overrides.makeScreenModel = models.make }
        // No lock: the sockets are the test's own, and many of these run in one process.
        let made = try CoreRuntime(overrides: overrides)
        core = made
        // The app reads the server's setup error from the local store's `settings`; with
        // no store here, from the core itself.
        terminals = TerminalStack(ghosttyHost: host, helperPath: helperPath,
                                  streamPath: made.endpoints.stream,
                                  coreSetupError: { [weak made] in made?.setupError },
                                  remoteConnections: remoteConnections)
    }

    /// As at quit (the panes, then the core), then what the quit leaves to the end of
    /// the process (the MCP host and the remote server), and the test's files.
    func end() async {
        shutDown()
        await core.servers?.stop()
    }

    /// The synchronous part of `end`, for a test that started no server: the panes,
    /// then the core, then the test's files.
    func shutDown() {
        terminals.panes?.closeAll()
        core.stop()
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}
