import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The store's settings now live in `~/.config/wietty/config` rather than
/// `UserDefaults`. These assert where each setting lands, that secrets never do, and
/// that an upgrade migrates the old `UserDefaults` values without loss.
@MainActor
@Suite struct SettingsConfigStoreTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test.\(UUID().uuidString)")!
    }

    private func makeFolder() -> URL {
        let url = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Scalars

    @Test func scalarSettingsAreWrittenToTheConfigFile() throws {
        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        let store = storeFx.store
        storeFx.preferences.bellSound = .named("Ping")
        store.checkIntervals = CheckIntervals(fast: 20, normal: 90, slow: 400)
        storeFx.preferences.sidebarWidth = 350
        store.remoteEnabled = true
        store.remotePort = 9100
        store.mcpPort = 4100

        let values = (try config.read())
        // The window's two are in its own file, not in `config`.
        let window = try WiettyConfigFile(url: storeFx.frontend).read()
        #expect(window["bell-sound"] == BellSound.named("Ping").stored)
        #expect(window["sidebar-width"] == "350.0")
        #expect(values["bell-sound"] == nil)
        #expect(values["sidebar-width"] == nil)
        #expect(values["check-interval-fast"] == "20")
        #expect(values["check-interval-normal"] == "90")
        #expect(values["check-interval-slow"] == "400")
        #expect(values["remote-enabled"] == "true")
        #expect(values["remote-port"] == "9100")
        #expect(values["mcp-port"] == "4100")
    }

    @Test func scalarSettingsRoundTripAcrossInstances() {
        let defaults = makeDefaults()
        let config = WiettyConfigFile.temporary()
        let store1Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store1 = store1Fx.store
        store1.remotePort = 9100
        store1Fx.preferences.bellSound = .named("Submarine")
        let store2Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService(),
                                       frontend: store1Fx.frontend)
        let store2 = store2Fx.store
        #expect(store2.remotePort == 9100)
        #expect(store2Fx.preferences.bellSound == .named("Submarine"))
    }

    // MARK: Secrets stay out

    /// The remote access token is a secret and has a file of its own. A plaintext
    /// config file the user is invited to edit must never hold it.
    @Test func theRemoteTokenIsNeverWrittenToTheConfigFile() throws {
        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        let store = storeFx.store
        let token = store.remoteToken.value   // generate it
        store.remoteEnabled = true            // force a settings write

        let text = (try? String(contentsOf: config.url, encoding: .utf8)) ?? ""
        let leaked = text.contains(token)
        #expect(!leaked)
        #expect(!(try config.read()).keys.contains { $0.contains("token") })
    }

    // MARK: Agents

    @Test func agentsAreWrittenAsIndexedKeys() throws {
        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        let store = storeFx.store
        store.agents = [
            AgentDefinition(name: "Claude", command: "claude"),
            AgentDefinition(name: "Aider", command: "aider", defaultArguments: "--yes"),
        ]
        let values = (try config.read())
        #expect(values["agent.0.name"] == "Claude")
        #expect(values["agent.0.command"] == "claude")
        #expect(values["agent.1.name"] == "Aider")
        #expect(values["agent.1.command"] == "aider")
        #expect(values["agent.1.args"] == "--yes")
    }

    @Test func agentsRoundTripAcrossInstances() {
        let defaults = makeDefaults()
        let config = WiettyConfigFile.temporary()
        let store1Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store1 = store1Fx.store
        store1.agents = [AgentDefinition(name: "Aider", command: "aider", defaultArguments: "--yes")]
        let store2Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store2 = store2Fx.store
        #expect(store2.agents.count == 1)
        #expect(store2.agents.first?.name == "Aider")
        #expect(store2.agents.first?.defaultArguments == "--yes")
    }

    // MARK: Approved commands

    @Test func approvedCommandsAreWrittenPerWorkspaceUUID() throws {
        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        let store = storeFx.store
        let id = UUID()
        store.approve(["npm test", "make build"], for: id)

        let values = (try config.read())
        let approved = values.filter { $0.key.hasPrefix("approved.\(id.uuidString).") }
        #expect(Set(approved.values) == ["npm test", "make build"])
    }

    @Test func approvedCommandsRoundTripAcrossInstances() {
        let defaults = makeDefaults()
        let config = WiettyConfigFile.temporary()
        let id = UUID()
        let store1Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store1 = store1Fx.store
        store1.approve(["npm test"], for: id)
        let store2Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store2 = store2Fx.store
        #expect(store2.approvedCommands[id] == ["npm test"])
    }

    // MARK: Workspaces

    @Test func workspacesAreWrittenAsPlainPaths() throws {
        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        let store = storeFx.store
        let folder = makeFolder()
        try store.addProject(url: folder)

        let values = (try config.read())
        #expect(values["workspace.0.path"] == folder.standardizedFileURL.path)
    }

    /// No security-scoped bookmark blob is written: the file is text, and the point of
    /// the move is that a person can read and edit it.
    @Test func workspacesDoNotWriteBookmarkData() throws {
        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        let store = storeFx.store
        try store.addProject(url: makeFolder())
        let text = try String(contentsOf: config.url, encoding: .utf8)
        #expect(!text.contains("bookmark"))
    }

    @Test func workspacesRoundTripAcrossInstances() throws {
        let defaults = makeDefaults()
        let config = WiettyConfigFile.temporary()
        let folder = makeFolder()
        let store1Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store1 = store1Fx.store
        try store1.addProject(url: folder)
        let store2Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store2 = store2Fx.store
        #expect(store2.projects.count == 1)
        #expect(store2.projects.first?.url.standardizedFileURL.path == folder.standardizedFileURL.path)
    }

    // MARK: Migration

    /// On the first launch after the change, existing `UserDefaults` values are read,
    /// written to the config file, and then read from the file thereafter.
    @Test func scalarsMigrateFromUserDefaultsWhenTheFileIsAbsent() throws {
        let defaults = makeDefaults()
        defaults.set(9100, forKey: "wietty.remotePort")
        defaults.set("named:Submarine", forKey: "wietty.bellSound")
        // A setting that no longer exists: read by nothing, written nowhere, and
        // cleared with the rest (`migrationRemovesTheOldUserDefaultsKeys`).
        defaults.set(true, forKey: "wietty.showWorkspaceBadge")

        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store = storeFx.store

        #expect(store.remotePort == 9100)
        #expect(storeFx.preferences.bellSound == .named("Submarine"))
        #expect((try config.read())["remote-port"] == "9100")
        #expect((try config.read())["show-workspace-badge"] == nil)
    }

    /// The window's two settings that lived in `UserDefaults` go into the seed, so the
    /// window's move to `frontend` finds them in `config`. The store neither owns nor
    /// emits them afterwards, and keeps their lines.
    @Test func aMigratingLaunchSeedsTheWindowsKeysIntoConfig() throws {
        let defaults = makeDefaults()
        defaults.set("named:Glass", forKey: "wietty.bellSound")
        defaults.set(312.0, forKey: "wietty.sidebarWidth")
        let config = WiettyConfigFile.temporary()
        let store = ProjectStore(defaults: defaults, config: config, service: FakeTerminalService())
        let seeded = try config.read()
        #expect(seeded["bell-sound"] == "named:Glass")
        #expect(seeded["sidebar-width"] == "312.0")
        // A later write of the store keeps them and does not own them.
        store.scrollbackLines = 4321
        #expect(try config.read()["bell-sound"] == "named:Glass")
        #expect(!store.ownedKeys.contains("bell-sound"))
        #expect(!store.settingsPairs.contains { $0.key == "bell-sound" })
    }

    /// A seed that fails keeps the window's two settings for the next write of the run
    /// that succeeds, so they reach `config` before the old defaults are lost to a
    /// file that exists without them. A store and the window's move on that `config`
    /// find them.
    @Test func aFailedSeedKeepsTheWindowsKeysForTheNextWrite() throws {
        let defaults = makeDefaults()
        defaults.set("named:Glass", forKey: "wietty.bellSound")
        defaults.set(312.0, forKey: "wietty.sidebarWidth")
        let folder = makeFolder()
        let config = WiettyConfigFile(url: folder.appendingPathComponent("config"))
        // A folder nobody may write in: the seed fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let store = ProjectStore(defaults: defaults, config: config, service: FakeTerminalService())
        #expect(!FileManager.default.fileExists(atPath: config.url.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        store.scrollbackLines = 4321                         // a write that succeeds
        let written = try config.read()
        #expect(written["bell-sound"] == "named:Glass")
        #expect(written["sidebar-width"] == "312.0")
        // Written once: the next write keeps the lines without emitting them.
        #expect(!store.settingsPairs.contains { $0.key == "bell-sound" })

        let again = ProjectStore(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        #expect(again.scrollbackLines == 4321)
        let window = FrontendSettingsFile(url: folder.appendingPathComponent("frontend"), config: config)
        #expect(window.values["bell-sound"] == "named:Glass")
        #expect(window.values["sidebar-width"] == "312.0")
    }

    /// After migrating a value, the old `UserDefaults` key is removed so nothing reads
    /// it again and the two do not drift.
    @Test func migrationRemovesTheOldUserDefaultsKeys() {
        let defaults = makeDefaults()
        defaults.set(9100, forKey: "wietty.remotePort")
        // Of a setting that was removed: nothing reads it, and it goes all the same.
        defaults.set(true, forKey: "wietty.showWorkspaceBadge")
        let config = WiettyConfigFile.temporary()
        _ = ProjectStore(defaults: defaults, config: config, service: FakeTerminalService())
        #expect(defaults.object(forKey: "wietty.remotePort") == nil)
        #expect(defaults.object(forKey: "wietty.showWorkspaceBadge") == nil)
    }

    /// The agent list an older build stored as JSON in `UserDefaults` survives the
    /// move to the config file.
    @Test func agentsMigrateFromUserDefaultsWhenTheFileIsAbsent() throws {
        let defaults = makeDefaults()
        let stored = [AgentDefinition(name: "Aider", command: "aider", defaultArguments: "--yes")]
        defaults.set(try JSONEncoder().encode(stored), forKey: "wietty.agents")

        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store = storeFx.store

        #expect(store.agents.map(\.name) == ["Aider"])
        #expect((try config.read())["agent.0.command"] == "aider")
    }

    /// The mirror of the shape older builds wrote to `wietty.projects.bookmarks`: an
    /// array of these, JSON encoded, each a security-scoped bookmark plus its rows.
    private struct LegacyWorkspace: Encodable {
        var id: UUID, bookmark: Data, terminals: [TerminalRef]
        var terminalSeq: Int, claudeSeq: Int
        var displayName: String?, windowId: String?, collapsed: Bool
    }

    /// A workspace stored as a security-scoped bookmark migrates to a plain path with
    /// its rows intact.
    @Test func workspacesMigrateFromBookmarkDefaults() throws {
        let defaults = makeDefaults()
        let folder = makeFolder()
        let bookmark = try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let record = LegacyWorkspace(
            id: UUID(), bookmark: bookmark,
            terminals: [TerminalRef(label: "Terminal 1", sessionId: "sess-A")],
            terminalSeq: 1, claudeSeq: 0, displayName: "Renamed", windowId: nil, collapsed: false
        )
        defaults.set([try JSONEncoder().encode(record)], forKey: "wietty.projects.bookmarks")

        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store = storeFx.store

        #expect(store.projects.count == 1)
        #expect(store.projects.first?.url.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(store.projects.first?.name == "Renamed")
        #expect(store.projects.first?.terminals.first?.sessionId == "sess-A")
        #expect((try config.read())["workspace.0.path"] == folder.standardizedFileURL.path)
    }

    /// A present but unreadable config (corrupt bytes, a bad hand-edit) must not be
    /// silently reset: the store loads defaults so the app still opens, but it does not
    /// overwrite the file, and it says so. A later settings change must not clobber it
    /// either.
    @Test func anUnreadableConfigIsNotOverwrittenWithDefaults() throws {
        let config = WiettyConfigFile.temporary()
        try FileManager.default.createDirectory(at: config.url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let corrupt = Data([0xFF, 0xFE, 0x00, 0x01])
        try corrupt.write(to: config.url)

        let storeFx = SettingsFixture(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        let store = storeFx.store
        #expect(store.notices.messages.last != nil)

        // A change that would normally persist must be a no-op against the bad file.
        store.remotePort = 7000
        #expect(try Data(contentsOf: config.url) == corrupt)
    }

    /// If the first-launch seed write fails, the old `UserDefaults` keys must stay:
    /// removing them would leave no copy of the user's data anywhere.
    @Test func aFailedMigrationWriteKeepsTheOldDefaultsKeys() {
        let defaults = makeDefaults()
        defaults.set(9100, forKey: "wietty.remotePort")
        // A parent path that is a file, not a directory, so creating the config dir fails.
        let unwritable = WiettyConfigFile(url: URL(fileURLWithPath: "/dev/null/wietty/config"))
        let storeFx = SettingsFixture(defaults: defaults, config: unwritable, service: FakeTerminalService())
        let store = storeFx.store

        #expect(defaults.object(forKey: "wietty.remotePort") as? Int == 9100)
        #expect(store.notices.messages.last != nil)
    }

    /// An unreadable file is raised once, at launch, as one notice with the sentence
    /// the alert has always shown for it.
    @Test func anUnreadableConfigRaisesOneNoticeWithItsSentence() throws {
        let config = WiettyConfigFile.temporary()
        try FileManager.default.createDirectory(at: config.url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data([0xFF, 0xFE, 0x00, 0x01]).write(to: config.url)
        var readError: Error?
        do { _ = try config.read() } catch { readError = error }
        let error = try #require(readError)
        let expected = "Could not read \(config.url.path): \(error.localizedDescription). "
            + "The file was left untouched; fix or remove it, then relaunch."

        let store = SettingsFixture(defaults: makeDefaults(), config: config, service: FakeTerminalService()).store
        #expect(store.notices.messages == [expected])

        // A change that would save is not attempted, and raises nothing more.
        store.remotePort = 7000
        #expect(store.notices.messages == [expected])
    }

    /// A save on the `didSet` path that fails raises one notice, and a second failed
    /// save with the same sentence raises none.
    @Test func aFailedSaveRaisesOneNoticeAndTheSameFailureNoSecond() throws {
        let unwritable = WiettyConfigFile(url: URL(fileURLWithPath: "/dev/null/wietty/config"))
        let store = SettingsFixture(defaults: makeDefaults(), config: unwritable, service: FakeTerminalService()).store
        // The first launch's seed write has failed already; start from no notice.
        for notice in store.notices.notices { store.notices.dismiss(id: notice.id) }
        #expect(store.notices.notices.isEmpty)

        store.remotePort = 7000
        let words = try #require(store.settingsWriter.lastError)
        #expect(words.hasPrefix("Could not save settings: "))
        #expect(store.notices.messages == [words])
        let raised = store.notices.notices

        store.remotePort = 7001
        #expect(store.settingsWriter.lastError == words)
        #expect(store.notices.notices == raised)
    }

    /// Deleting the file resets these settings to their defaults on the next launch,
    /// because the migrated `UserDefaults` keys are gone and the file-absent path falls
    /// back to true defaults. Workspaces are emptied for the same reason.
    @Test func deletingTheFileResetsSettingsToDefaults() throws {
        let defaults = makeDefaults()
        let config = WiettyConfigFile.temporary()
        let store1Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store1 = store1Fx.store
        store1.remotePort = 9100
        try store1.addProject(url: makeFolder())

        try FileManager.default.removeItem(at: config.url)

        let store2Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store2 = store2Fx.store
        #expect(store2.remotePort == RemoteServer.defaultPort)
        #expect(store2.projects.isEmpty)
    }

    /// A hand-edited file with garbage or out-of-range values falls back or clamps on
    /// read rather than crashing or carrying the bad value.
    @Test func malformedValuesFallBackOrClampOnRead() throws {
        let config = WiettyConfigFile.temporary()
        try FileManager.default.createDirectory(at: config.url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try """
        remote-port = notanumber
        mcp-port = 70000
        sidebar-width = 0
        """.write(to: config.url, atomically: true, encoding: .utf8)

        let storeFx = SettingsFixture(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        let store = storeFx.store
        #expect(store.remotePort == RemoteServer.defaultPort)   // unparseable -> default
        #expect(store.mcpPort == ProjectStore.portRange.upperBound) // out of range -> clamped
        #expect(storeFx.preferences.sidebarWidth == SidebarWidth.default)     // impossible width -> default
    }

    /// An approved command carrying an `=` (an env-var prefix like `FOO=bar make`)
    /// round-trips, since the parser splits on the first `=`.
    @Test func approvedCommandWithEqualsRoundTrips() {
        let defaults = makeDefaults()
        let config = WiettyConfigFile.temporary()
        let id = UUID()
        let store1Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store1 = store1Fx.store
        store1.approve(["FOO=bar make build"], for: id)
        let store2Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store2 = store2Fx.store
        #expect(store2.approvedCommands[id] == ["FOO=bar make build"])
    }

    /// The remote token is not migrated into the config file: it has its own.
    @Test func theRemoteTokenPersistsAcrossStores() {
        let defaults = makeDefaults()
        let config = WiettyConfigFile.temporary()
        let storeFx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store = storeFx.store
        let token = store.remoteToken.value
        // A fresh store on the same config sees the same token, proving it persisted
        // rather than only in memory.
        let store2Fx = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        let store2 = store2Fx.store
        let same = store2.remoteToken.value == token
        #expect(same)
    }

    // MARK: The token's file and the legacy defaults

    /// A store told not to read the old `UserDefaults` starts as a fresh install, takes
    /// no token from them and removes none of their keys, even after a write.
    @Test func aStoreWithoutLegacyDefaultsReadsAndRemovesNoOldKey() throws {
        let defaults = makeDefaults()
        let oldToken = "0123456789abcdef0123456789abcdef"
        defaults.set(9100, forKey: "wietty.remotePort")
        defaults.set(oldToken, forKey: "wietty.remote.token")
        let config = WiettyConfigFile.temporary()

        let store = ProjectStore(defaults: defaults, config: config, legacyDefaults: false,
                                 service: FakeTerminalService())
        let fresh = ProjectStore(defaults: makeDefaults(), config: WiettyConfigFile.temporary(),
                                 service: FakeTerminalService())
        #expect(store.remotePort == RemoteServer.defaultPort)
        #expect(store.remotePort == fresh.remotePort)
        #expect(store.mcpPort == fresh.mcpPort)
        #expect(store.remoteEnabled == fresh.remoteEnabled)
        #expect(store.checkIntervals == fresh.checkIntervals)
        #expect(store.agents == fresh.agents)
        #expect(store.approvedCommands.isEmpty)
        #expect(store.projects.isEmpty)

        store.remoteEnabled = true
        #expect(store.settingsWriter.lastError == nil)
        #expect(FileManager.default.fileExists(atPath: config.url.path))
        #expect(defaults.object(forKey: "wietty.remotePort") as? Int == 9100)
        let tokenKept = defaults.string(forKey: "wietty.remote.token") == oldToken
        #expect(tokenKept)
        let notTaken = store.remoteToken.value != oldToken
        #expect(notTaken)
    }

    @Test func theTokensFileIsBesideTheConfig() {
        let directory = makeFolder()
        let config = WiettyConfigFile(url: directory.appendingPathComponent("config"))
        let store = ProjectStore(defaults: makeDefaults(), config: config, service: FakeTerminalService())
        _ = store.remoteToken.value
        let file = directory.appendingPathComponent("remote-token")
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aTokenThatCannotBeSavedRaisesANotice() {
        let unwritable = WiettyConfigFile(url: URL(fileURLWithPath: "/dev/null/wietty/config"))
        let store = ProjectStore(defaults: makeDefaults(), config: unwritable, service: FakeTerminalService())
        _ = store.remoteToken.value
        let raised = store.notices.messages.filter { $0 == "Could not save the remote access token." }
        #expect(raised.count == 1)
    }
}
