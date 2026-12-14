import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// What `config` and the window's `frontend` look like, byte for byte.
///
/// Every other settings test asks whether a key holds the right value. This one
/// asks a different question: does each file come out with exactly these lines, in
/// exactly this order. The promise made to the owner is that the file does not move.
/// A test that reads keys back would pass even if every block swapped places, because
/// `WiettyConfigFile.write` rewrites managed lines at the end of the file in the order
/// it is given them. The window's settings left `config` for `frontend` in phase 5, so
/// `config` holds none of them and `frontend` holds only them.
///
/// Written against a temporary file, never the real one: the suite runs inside a
/// host app on a machine where Wietty itself may be running, and the config in the
/// user's home is theirs.
///
/// Ids and temporary paths are the only things normalised, because they are random
/// per run and carry no ordering information. Everything else is asserted literally.
@MainActor
@Suite struct SettingsFileCharacterisationTests {

    /// Replaces each distinct UUID with `<uuid-N>`, numbered by first appearance, and
    /// the fixture's parent directory with `<dir>`. Order is preserved exactly, so a
    /// block that moved still fails the comparison.
    private func normalised(_ text: String, root: URL) -> String {
        var out = text.replacingOccurrences(of: root.standardizedFileURL.path, with: "<dir>")
        let pattern = "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
        let regex = try! NSRegularExpression(pattern: pattern)
        var seen: [String: String] = [:]
        while let match = regex.firstMatch(in: out, range: NSRange(out.startIndex..., in: out)),
              let range = Range(match.range, in: out) {
            let found = String(out[range])
            let name = seen[found] ?? "<uuid-\(seen.count)>"
            seen[found] = name
            out = out.replacingOccurrences(of: found, with: name)
        }
        return out
    }

    @Test func theConfigFileIsWrittenWithExactlyTheseLinesInThisOrder() throws {
        let root = TestScratch.root
            .appendingPathComponent("characterisation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let alpha = root.appendingPathComponent("alpha")
        let beta = root.appendingPathComponent("beta")
        for url in [alpha, beta] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        let config = WiettyConfigFile.temporary()
        let fixture = SettingsFixture(config: config)
        let store = fixture.store
        let preferences = fixture.preferences

        // One of each kind of setting the writer emits, so a block that moves is caught.
        preferences.bellSound = .named("Ping")
        store.notificationSource = .programStatus
        store.checkIntervals = CheckIntervals(fast: 20, normal: 90, slow: 400)
        preferences.sidebarWidth = 350
        store.remoteEnabled = true
        store.remotePort = 9100
        store.mcpPort = 4100
        store.scrollbackLines = 25_000
        preferences.sidebarColors = SidebarColors(background: ColorHex.color(from: "#102030"),
                                            foreground: ColorHex.color(from: "#a0b0c0"))
        store.agents = [AgentDefinition(name: "Claude", command: "claude", defaultArguments: "--verbose"),
                        AgentDefinition(name: "Codex", command: "codex", defaultArguments: "")]
        let research = WorkspaceGroup(name: "Research")
        store.groups = [research, WorkspaceGroup(name: "Shipping")]
        store.selectedGroupId = research.id
        try store.addProject(url: alpha)
        try store.addProject(url: beta)
        store.assignGroup(store.projects[0], to: research.id)

        let text = try String(contentsOf: config.url, encoding: .utf8)
        #expect(normalised(text, root: root) == """
        # Managed by Wietty. Hand-editable: key = value, one per line, # starts a comment. Secrets are never written here.
        notification-source = osc-7501
        check-interval-fast = 20
        check-interval-normal = 90
        check-interval-slow = 400
        remote-enabled = true
        remote-port = 9100
        mcp-port = 4100
        scrollback-lines = 25000
        agent.0.name = Claude
        agent.0.command = claude
        agent.0.args = --verbose
        agent.1.name = Codex
        agent.1.command = codex
        agent.1.args = 
        group.0.id = <uuid-0>
        group.0.name = Research
        group.1.id = <uuid-1>
        group.1.name = Shipping
        selected-group = <uuid-0>
        workspace.0.path = <dir>/alpha
        workspace.0.id = <uuid-2>
        workspace.0.collapsed = false
        workspace.0.terminal-seq = 0
        workspace.0.claude-seq = 0
        workspace.0.group-id = <uuid-0>
        workspace.1.path = <dir>/beta
        workspace.1.id = <uuid-3>
        workspace.1.collapsed = false
        workspace.1.terminal-seq = 0
        workspace.1.claude-seq = 0

        """)

        let window = try String(contentsOf: fixture.frontend, encoding: .utf8)
        #expect(window == """
        # Managed by Wietty. Hand-editable: key = value, one per line, # starts a comment. Secrets are never written here.
        bell-sound = named:Ping
        sidebar-width = 350.0
        color-background = #102030
        color-foreground = #a0b0c0

        """)

        try? FileManager.default.removeItem(at: root)
    }
}

/// What a launch does to a config file that already holds every setting, the
/// window's lines of an older build included.
///
/// The store's own init and its first actions can write, and `WiettyConfigFile.write`
/// removes every managed key the pairs it is handed do not mention. The window's lines
/// are managed scalars the store does not own, so the writer keeps them: they are the
/// copy the window's move to `frontend` reads, and a write that dropped them before
/// the move would be a user losing their sidebar colours and width on launch.
@MainActor
@Suite struct SettingsLaunchPreservationTests {
    @Test func aLaunchThatClearsDeadSessionsKeepsTheMovedSettings() throws {
        let config = WiettyConfigFile.temporary()
        let folder = TestScratch.root
            .appendingPathComponent("launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // A file as a real one looks: the four that moved, and a workspace carrying a
        // session id, which is what makes the next launch write.
        try config.write([
            ("bell-sound", "named:Ping"),
            ("sidebar-width", "283.0"),
            ("color-background", "#23292b"),
            ("workspace.0.path", folder.path),
            ("workspace.0.id", UUID().uuidString),
            ("workspace.0.collapsed", "false"),
            ("workspace.0.terminal-seq", "1"),
            ("workspace.0.claude-seq", "0"),
            ("workspace.0.terminal.0.id", UUID().uuidString),
            ("workspace.0.terminal.0.label", "shell1"),
            ("workspace.0.terminal.0.kind", "terminal"),
            ("workspace.0.terminal.0.slot", "shell1"),
            ("workspace.0.terminal.0.session-id", "gt:dead"),
        ], managedKeys: SettingsKeys.scalars, managedPrefixes: SettingsKeys.prefixes)

        let fixture = SettingsFixture(config: config)
        #expect(fixture.preferences.bellSound == .named("Ping"))
        #expect(try WiettyConfigFile(url: fixture.frontend).read()["sidebar-width"] == "283.0")
        fixture.store.clearDeadSessions()

        let values = try config.read()
        #expect(values["bell-sound"] == "named:Ping")
        #expect(values["sidebar-width"] == "283.0")
        #expect(values["color-background"] == "#23292b")
        #expect(values["workspace.0.terminal.0.session-id"] == nil)

        try? FileManager.default.removeItem(at: folder)
    }
}

/// The store's writes keep the window's lines in `config`, which no source of the
/// writer owns, and still prune the lists it owns.
@MainActor
@Suite struct SettingsWriterPreservationTests {
    @Test func aWriteWithOnlyTheStoreRegisteredKeepsTheOtherSourcesSettings() throws {
        let config = WiettyConfigFile.temporary()
        try config.write([("bell-sound", "named:Ping"),
                          ("sidebar-width", "283.0"),
                          ("color-background", "#23292b"),
                          ("group.0.id", UUID().uuidString),
                          ("group.0.name", "Gone")],
                         managedKeys: SettingsKeys.scalars, managedPrefixes: SettingsKeys.prefixes)

        // The store, the writer's one source.
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 config: config, service: FakeTerminalService())
        store.addGroup(WorkspaceGroup(name: "Kept"))   // forces a write

        let values = try config.read()
        #expect(values["bell-sound"] == "named:Ping")
        #expect(values["sidebar-width"] == "283.0")
        #expect(values["color-background"] == "#23292b")
        // The store owns the group list, so it rewrites the whole thing: the one the
        // file held is loaded and kept, and the new one is appended.
        #expect(values["group.0.name"] == "Gone")
        #expect(values["group.1.name"] == "Kept")

        // And the list still prunes, which is why preservation is limited to scalars.
        store.removeGroup(id: store.groups[0].id)
        let pruned = try config.read()
        #expect(pruned["group.0.name"] == "Kept")
        #expect(pruned["group.1.name"] == nil)
        #expect(pruned["bell-sound"] == "named:Ping")
    }
}
