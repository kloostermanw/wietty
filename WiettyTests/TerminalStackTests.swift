import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The window's half of the terminals, and the core beside it as the app builds the
/// two (`TestCore`). There is one terminal, the core owns it, and the window only shows
/// it.
@MainActor
@Suite struct TerminalStackTests {
    /// The core runs the internal terminal: the real service and its monitor.
    @Test func theCoreBesideTheStackRunsTheInternalTerminal() throws {
        let pair = try TestCore()
        defer { pair.shutDown() }
        #expect(pair.core.setupError == nil)
        #expect(pair.service is GhosttyService)
        #expect(pair.stack.monitor is GhosttyMonitor)
    }

    /// The stream the window's panes are handed is where the core's stack listens. Two
    /// paths would mean a pane reading a socket nothing serves.
    @Test func theStreamPathIsWhereTheCoresStackListens() throws {
        let pair = try TestCore()
        defer { pair.shutDown() }
        #expect(pair.core.endpoints.stream == pair.stack.localSocketPath)
        #expect(FileManager.default.fileExists(atPath: pair.core.endpoints.stream))
    }

    /// The terminals' models start from the profile the server saved
    /// (`TerminalProfileFile`), not from the host's, and a reload of the host does not
    /// reach them here: the window sends its profile over the local control channel
    /// (`TerminalProfileSender`), and the server applies what arrives.
    @Test func theCoreStartsWithTheSavedProfileAndNotTheHosts() throws {
        let host = FakeSurfaceHost()
        var hosts = TerminalProfile.ghosttyDefault
        hosts.graphemeClustering = false
        host.terminalProfile = hosts
        let saved = TerminalProfileSettingsTests.unusual
        let pair = try TestCore(host: host, profile: saved)
        defer { pair.shutDown() }
        #expect(pair.stack.profile == saved)

        var reloaded = hosts
        reloaded.background = .init(r: 1, g: 2, b: 3)
        host.profileAfterReload = reloaded
        host.reloadConfig()
        host.emitProfile(reloaded)
        #expect(pair.stack.profile == saved)
    }

    /// A window stack that could not be built still exists, so the app launches and
    /// can explain itself rather than failing at every call site. Only libghostty and
    /// the bundled helper can answer this question, and with no substrate left to fall
    /// back to, the message is all the user gets. The core is not the window's: its
    /// service is the real one all the same, so rows still start and the iPad and the
    /// browser still show them.
    @Test func setupErrorIsTheWindowsAndTheCoreKeepsItsService() throws {
        let pair = try TestCore(helperPath: nil)
        defer { pair.shutDown() }
        #expect(pair.terminals.setupError == TerminalError.ghosttyHelperMissing.errorDescription)
        #expect(pair.core.setupError == nil)
        #expect(pair.stack.ghosttyService != nil)
    }

    /// The core's own failure (its stream socket) is what the window's pane shows when
    /// the window's side is fine: with no stream there is no terminal to show.
    @Test func theCoresErrorShowsWhenTheWindowsSideIsFine() {
        let stack = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: "/usr/bin/true",
                                  streamPath: testServerSocketPath(), coreSetupError: { "no stream" })
        #expect(stack.setupError == "no stream")
    }

    /// The server's setup error arrives over the control channel after the window has
    /// connected, so it is read each time: nil, then a sentence, and `setupError`
    /// follows. The window's own failures still come first.
    @Test func theCoresErrorIsReadEachTime() {
        final class Box { var error: String? }
        let box = Box()
        let stack = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: "/usr/bin/true",
                                  streamPath: testServerSocketPath(), coreSetupError: { box.error })
        #expect(stack.setupError == nil)
        box.error = "no stream"
        #expect(stack.setupError == "no stream")
        box.error = nil
        #expect(stack.setupError == nil)

        let withoutHelper = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil,
                                          streamPath: testServerSocketPath(), coreSetupError: { box.error })
        box.error = "no stream"
        #expect(withoutHelper.setupError == TerminalError.ghosttyHelperMissing.errorDescription)
    }

    /// The window's own failure wins over the core's: a missing helper is said first,
    /// as before, since without it no surface would reach the stream anyway.
    @Test func theWindowsOwnErrorWinsOverTheCores() {
        let stack = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: nil,
                                  streamPath: testServerSocketPath(), coreSetupError: { "no stream" })
        #expect(stack.setupError == TerminalError.ghosttyHelperMissing.errorDescription)
    }

    /// The stack builds the panes only on the real surface host with a helper: a fake
    /// one (or the inert configuration of a stack that failed) has no surfaces to give. The
    /// positive case needs a real `GhosttySurfaceHost`, which the normal suite cannot
    /// build (a second host takes libghostty's callbacks over from the test host's), so
    /// only the gated checks build panes the app's way.
    @Test func panesNeedTheRealHost() {
        let connections = RemoteConnectionsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let stack = TerminalStack(ghosttyHost: FakeSurfaceHost(), helperPath: "/usr/bin/true",
                                  streamPath: testServerSocketPath(), coreSetupError: { nil },
                                  remoteConnections: connections)
        #expect(stack.panes == nil)
    }

    /// The helper the panes' surfaces run is the app's to find and check, so a missing one
    /// is the window's startup error, with the same text as ever. A path to a file that
    /// is not executable is missing too. The core beside it opens terminals all the
    /// same.
    @Test func aMissingHelperIsAStartupError() async throws {
        let notExecutable = TestScratch.root.appendingPathComponent("wietty-pty-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: notExecutable.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: notExecutable) }
        let folder = TestScratch.root.appendingPathComponent("helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for helper in [nil, notExecutable.path] {
            let pair = try TestCore(helperPath: helper)
            // Each pass's own, also when an open below throws.
            defer { pair.shutDown() }
            #expect(pair.terminals.setupError == TerminalError.ghosttyHelperMissing.errorDescription)
            #expect(pair.terminals.panes == nil)
            #expect(pair.service is GhosttyService)
            let session = try await pair.service.open(folder: folder, existingWindowId: nil, command: nil).sessionId
            try await pair.service.close(sessionId: session)
        }
    }

    /// The core's launch sweeps what a dead run left in the temp directory and spares
    /// what may be in use: an `ipx-` socket of an older build is removed once it is an
    /// hour old and kept before that, since its name carries no owner.
    @Test func theLaunchSweepsStaleSockets() throws {
        let directory = NSTemporaryDirectory()
        let tag = UInt32.random(in: 0..<0xFFFFFF)
        let fresh = directory + "ipx-fresh\(tag).sock"
        let abandoned = directory + "ipx-old\(tag).sock"
        try Data().write(to: URL(fileURLWithPath: fresh))
        try Data().write(to: URL(fileURLWithPath: abandoned))
        defer {
            unlink(fresh)
            unlink(abandoned)
        }
        let old = Date(timeIntervalSinceNow: -LocalSocketPaths.staleAge - 60)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: abandoned)

        let pair = try TestCore()
        defer { pair.shutDown() }

        #expect(FileManager.default.fileExists(atPath: fresh))
        #expect(FileManager.default.fileExists(atPath: abandoned) == false)
    }

    /// The other half: a working stack reports nothing, so the error above is the
    /// injected failure rather than something this branch always says.
    @Test func aWorkingStackReportsNoSetupError() {
        let stack = TerminalStack.testing()
        #expect(stack.setupError == nil)
    }
}
