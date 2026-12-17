import Foundation
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The Agents tab, which is where the list the workspace menu offers is edited.
///
/// The list is the local section's store's `agents` part. Rendered here in the states
/// the seeded list never reaches on its own: several agents, none at all, a row being
/// edited, and a server that is not reachable.
@MainActor
@Suite struct AgentSettingsTests {
    private static let codex = Agent(id: UUID(), name: "Codex", command: "codex", defaultArguments: "--model o3")
    private static let claude = Agent(id: UUID(), name: "Claude", command: "claude", defaultArguments: "")

    /// The page on the Agents tab over `served`.
    private func settings(_ served: ServedStore) -> SettingsView {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let connections = RemoteConnectionsStore(defaults: defaults)
        let fixture = SettingsFixture(defaults: defaults)
        return SettingsView(local: served.store, requests: SectionRequests(),
                            preferences: fixture.preferences,
                            remoteConnections: connections,
                            remoteWorkspaces: WorkspaceStoresController(connections: connections),
                            bells: BellNotifier(sink: FakeNotificationSink()),
                            desktopNotifications: .fake(),
                            ghosttyColors: GhosttyColorSettings(host: FakeSurfaceHost(), file: .temporary()),
                            promptTemplates: PromptTemplateStore(file: .temporary()),
                            tab: .agents)
    }

    /// A connected local store with a `settings` part and `agents`.
    private func served(_ agents: [Agent]) async -> ServedStore {
        let served = await ServedStore.local()
        await served.send(agents: agents)
        return served
    }

    @Test func theTabRendersAListOfAgents() async {
        let served = await served([Self.claude, Self.codex])
        defer { served.store.stop() }
        let view = settings(served)
        #expect(view.agents == [Self.claude, Self.codex])
        #expect(ImageRenderer(content: view.frame(width: 600, height: 800)).nsImage != nil)
    }

    /// The list can be emptied, and the tab has to say so rather than drawing a
    /// section with nothing in it.
    @Test func theTabRendersAnEmptyList() async {
        let served = await served([])
        defer { served.store.stop() }
        let view = settings(served)
        #expect(view.agents.isEmpty)
        #expect(ImageRenderer(content: view.frame(width: 600, height: 800)).nsImage != nil)
    }

    /// No `settings` part: the list is empty though the store holds agents, the add
    /// form is disabled, and the tab draws the unreachable line.
    @Test func theTabRendersTheUnreachableState() async {
        let served = ServedStore()
        await served.connect()
        await served.send(agents: [Self.claude])
        defer { served.store.stop() }
        let view = settings(served)
        #expect(view.server == .unreachable)
        #expect(view.agents.isEmpty)
        #expect(view.server.notice(on: .agents) == ServerSettingsContent.unreachableText)
        #expect(ImageRenderer(content: view.frame(width: 600, height: 800)).nsImage != nil)
    }

    /// The editing branch, which the tab never shows on the way in, so a render of
    /// the tab alone covers the reading half only. The row's `init` takes the state
    /// for the same reason `NotificationSettings.init` takes a permission.
    @Test func anAgentRowRendersWhileBeingReadAndWhileBeingEdited() {
        for editing in [false, true] {
            let view = Form {
                AgentRow(agent: Self.codex, isEditing: editing, onUpdate: { _ in true }, onDelete: {})
            }
            .formStyle(.grouped)
            #expect(ImageRenderer(content: view.frame(width: 600, height: 400)).nsImage != nil,
                    "editing: \(editing) failed to render")
        }
    }

    /// The editor opens on the agent as the state has it now: fields seeded from a newer
    /// agent hold the newer values, and Save sends every field with the agent's id.
    @Test func anEditorOpensOnTheCurrentAgentAndSendsEveryField() {
        var newer = Self.codex
        newer.name = "Codex 2"
        newer.defaultArguments = ""
        let fields = AgentFields(newer)
        #expect(fields.name == "Codex 2")
        #expect(fields.command == "codex")
        #expect(fields.arguments == "")
        #expect(fields.agent(id: Self.codex.id) == newer)
        #expect(fields.isValid)
        var blank = fields
        blank.command = "  "
        #expect(!blank.isValid)
    }

    /// The tab is no longer one of the empty ones, which is the whole point of the
    /// space it was holding.
    @Test func theAgentsTabIsNoLongerAPlaceholder() {
        #expect(SettingsTab.agents.title == "Agents")
        #expect(SettingsTab.allCases.count == 6)
    }
}
