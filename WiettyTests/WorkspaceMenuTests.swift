import Foundation
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What a workspace card's context menu offers, in what order, and how that follows
/// from what the card's section can do.
///
/// A pure type rather than a `switch` inside the card's `.contextMenu`, for the same
/// reason `NavBarView.trailingButtons` and `SettingsTab` are: the set of things a
/// menu offers is a fact about the app, and a fact about the app belongs in CI
/// rather than being checkable only by right clicking a card.
///
/// `everything()` is a section with every optional action, which is the local one.
/// `sixOnly()` has none of them, which is a section of another Mac.
@MainActor
@Suite struct WorkspaceMenuTests {
    private let claude = Agent(id: UUID(), name: "Claude", command: "claude", defaultArguments: "")

    private func full(syncEnabled: Bool = true) -> [WorkspaceMenuItem] {
        WorkspaceMenu.items(actions: .everything(), agents: [claude], syncEnabled: syncEnabled)
    }

    @Test func aSectionWithEveryActionOpensWithTheThingsThatAddSomething() {
        #expect(full().prefix(4) == [.addTerminal, .addAgent, .addAgentWithArgs, .checks])
    }

    /// The `Checks` submenu sits with the other "add"/action submenus, after the two
    /// agent ones and before `Add workspace…`, matching the mockup in issue #59.
    @Test func checksSubmenuFollowsTheAgentSubmenus() {
        #expect(full().prefix(5)
            == [.addTerminal, .addAgent, .addAgentWithArgs, .checks, .addWorkspace])
    }

    /// The whole menu of a section with every action: a separator, and everything
    /// that acts on the workspace itself below it. The four above it all add
    /// something; mixing "Remove" in with them is how a click meant for one lands on
    /// the other.
    @Test func actingOnTheWorkspaceItselfIsBelowASeparator() {
        #expect(full() == [.addTerminal, .addAgent, .addAgentWithArgs, .checks, .addWorkspace,
                           .separator, .editWorkspace, .renameWorkspace, .removeWorkspace])
    }

    /// Sync can only be turned on, so the item is there only while it is off. It was
    /// the same before this menu was rebuilt.
    @Test func enablingSyncIsOfferedOnlyWhileSyncIsOff() {
        #expect(full(syncEnabled: false).contains(.enableConfigSync))
        #expect(!full(syncEnabled: true).contains(.enableConfigSync))
        #expect(full(syncEnabled: false).last == .removeWorkspace)
    }

    /// And only by a section that can turn it on, whatever the flag says.
    @Test func enablingSyncIsNotOfferedByASectionThatCannot() {
        #expect(!WorkspaceMenu.items(actions: .sixOnly(), agents: [], syncEnabled: false)
            .contains(.enableConfigSync))
    }

    /// An empty checks submenu, like the agent ones, says a check is configured in
    /// `wietty.json` rather than reading as a menu that failed to build.
    @Test func anEmptyChecksSubmenuSaysWhereChecksComeFrom() {
        #expect(WorkspaceMenu.noChecks.contains("wietty.json"))
    }

    /// A section with none of the optional actions has the six the control channel
    /// carries, and the channel has exactly two things to open with. That is a card
    /// of another Mac: the workspace is not this app's to rename, edit or remove.
    @Test func aSectionWithOnlyTheSixOffersATerminalAndClaude() {
        for syncEnabled in [true, false] {
            #expect(WorkspaceMenu.items(actions: .sixOnly(), agents: [], syncEnabled: syncEnabled)
                == [.addTerminal, .addClaude])
        }
    }

    /// Claude by name is what a section whose agent list is empty offers, and then
    /// no agent submenu, whatever its actions.
    @Test func claudeIsOfferedByNameWhenTheAgentListIsEmpty() {
        let items = WorkspaceMenu.items(actions: .everything(), agents: [], syncEnabled: true)
        #expect(items.contains(.addClaude))
        #expect(!items.contains(.addAgent))
        #expect(!items.contains(.addAgentWithArgs))
        #expect(items.prefix(3) == [.addTerminal, .addClaude, .checks])
    }

    /// With a non empty list the two submenus replace the "Claude" item.
    @Test func noClaudeItemBesideANonEmptyAgentList() {
        #expect(!full().contains(.addClaude))
        var actions = SectionActions.sixOnly()
        actions.addAgent = { _, _ in }
        #expect(WorkspaceMenu.items(actions: actions, agents: [claude], syncEnabled: true)
            == [.addTerminal, .addAgent])
    }

    /// A section with no agent action cannot start an agent from a list yet, so it
    /// keeps its "Claude" item whatever its store's list holds.
    @Test func aSectionWithNoAgentActionKeepsClaudeByName() {
        #expect(WorkspaceMenu.items(actions: .sixOnly(), agents: [claude], syncEnabled: true)
            == [.addTerminal, .addClaude])
    }

    /// Each item follows its own action: added alone to the six, an action adds its
    /// item and no other. The items below the separator bring the separator with them.
    @Test func eachItemFollowsItsOwnAction() {
        let cases: [(String, (inout SectionActions) -> Void, [WorkspaceMenuItem])] = [
            ("addAgentWithArgs", { $0.addAgentWithArgs = { _, _ in } }, [.addTerminal, .addAgentWithArgs]),
            ("runCheck", { $0.runCheck = { _, _ in } }, [.addTerminal, .addClaude, .checks]),
            ("addWorkspace", { $0.addWorkspace = {} }, [.addTerminal, .addClaude, .addWorkspace]),
            ("editWorkspace", { $0.editWorkspace = { _ in } },
             [.addTerminal, .addClaude, .separator, .editWorkspace]),
            ("renameWorkspace", { $0.renameWorkspace = { _ in } },
             [.addTerminal, .addClaude, .separator, .renameWorkspace]),
            ("enableConfigSync", { $0.enableConfigSync = { _ in } },
             [.addTerminal, .addClaude, .separator, .enableConfigSync]),
            ("removeWorkspace", { $0.removeWorkspace = { _ in } },
             [.addTerminal, .addClaude, .separator, .removeWorkspace]),
        ]
        for (name, add, expected) in cases {
            var actions = SectionActions.sixOnly()
            add(&actions)
            #expect(WorkspaceMenu.items(actions: actions, agents: name.hasPrefix("addAgent") ? [claude] : [],
                                        syncEnabled: false) == expected,
                    "\(name)")
        }
    }

    /// An action the menu has no item for changes nothing in it: the rows' actions,
    /// the header's marker and the process, test and check rows are not menu items.
    @Test func actionsWithNoItemLeaveTheMenuAlone() {
        var actions = SectionActions.sixOnly()
        actions.renameTerminal = { _, _ in }
        actions.removeTerminal = { _, _ in }
        actions.applyConfig = { _ in }
        actions.startProcess = { _, _ in }
        actions.runTest = { _, _ in }
        actions.openCheckLog = { _, _ in }
        #expect(WorkspaceMenu.items(actions: actions, agents: [], syncEnabled: false)
            == [.addTerminal, .addClaude])
    }

    @Test func everyItemButTheSeparatorIsTitled() {
        for item in full(syncEnabled: false) + [.addClaude] where item != .separator {
            #expect(!item.title.isEmpty)
        }
        #expect(WorkspaceMenuItem.addAgent.title == "Add Agent")
        #expect(WorkspaceMenuItem.addAgentWithArgs.title == "Add Agent with args")
        #expect(WorkspaceMenuItem.editWorkspace.title == "Edit workspace…")
    }

    /// Both submenus are the agent list itself, so an agent added in Settings shows
    /// up in both without either being rebuilt.
    @Test func bothAgentSubmenusAreDrawnFromTheAgentList() {
        #expect(WorkspaceMenuItem.addAgent.isAgentSubmenu)
        #expect(WorkspaceMenuItem.addAgentWithArgs.isAgentSubmenu)
        #expect(!WorkspaceMenuItem.addTerminal.isAgentSubmenu)
    }
}

/// The card that draws the menu, rendered in the states the menu branches on, so a
/// construction failure in any of them surfaces here.
@MainActor
@Suite struct WorkspaceCardMenuRenderTests {
    /// A store with one workspace, whose agents and checks are what the test asks
    /// for. The checks are real ones, to drive the non-empty branch of the "Checks"
    /// submenu, a `Menu` nested three deep that nothing else in the app builds.
    private func store(agents: [AgentDefinition], withCheck: Bool) -> ProjectStore {
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService(),
                                 checkSupervisor: CheckSupervisor(launcher: FakeProcessLauncher()))
        store.addProject(url: folder)
        store.agents = agents
        if withCheck {
            store.checkSupervisor.apply(
                WorkspaceConfig(name: nil, agents: [], terminals: [],
                                checks: ["lint": CheckConfig(command: "lint")]),
                projectId: store.projects[0].id, directory: folder)
        }
        return store
    }

    /// A card of the local section: every action, and the store's extras.
    private func localCard(agents: [AgentDefinition], withCheck: Bool = false) -> WorkspaceCardView {
        let store = store(agents: agents, withCheck: withCheck)
        let extras = LocalWorkspaceExtras(store: store)
        return WorkspaceCardView(workspace: ControlStateEncoder.workspaces(from: store)[0],
                                 collapsed: false, actions: .everything(), extras: extras,
                                 agents: ControlStateEncoder.agents(from: store),
                                 onToggleCollapsed: {})
    }

    @Test func theCardRendersWithAgentsAndWithout() {
        for agents in [[AgentDefinition.claude], []] {
            let view = localCard(agents: agents)
            #expect(view.agents.map(\.id) == agents.map(\.id))
            #expect(ImageRenderer(content: view.frame(width: 300)).nsImage != nil)
        }
    }

    @Test func theCardRendersWithChecksAndWithout() {
        for withCheck in [true, false] {
            let view = localCard(agents: [], withCheck: withCheck)
            #expect(view.extras?.checks(for: view.workspace.id).map(\.name) == (withCheck ? ["lint"] : []))
            #expect(ImageRenderer(content: view.frame(width: 300)).nsImage != nil)
        }
    }

    /// A card of another Mac: the six actions and no extras.
    @Test func theCardRendersAsARemoteCard() {
        let workspace = Workspace(id: UUID(), name: "proj", terminals: [
            TerminalRow(id: UUID(), session: "s1", label: "Terminal 1", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: false),
        ])
        let view = WorkspaceCardView(workspace: workspace, collapsed: false,
                                     actions: .sixOnly(), onToggleCollapsed: {})
        #expect(ImageRenderer(content: view.frame(width: 300)).nsImage != nil)
    }

    /// A row carrying a status renders, in a card of another Mac as in a local one.
    @Test func aRowWithAStatusRenders() {
        let workspace = Workspace(id: UUID(), name: "proj", terminals: [
            TerminalRow(id: UUID(), session: "s1", label: "Claude 1", kind: RowKind.claude,
                        running: true, exited: false, needsAttention: false,
                        status: ProgramStatus(state: .blocked, kind: .question)),
        ])
        let view = WorkspaceCardView(workspace: workspace, collapsed: false,
                                     actions: .sixOnly(), onToggleCollapsed: {})
        #expect(ImageRenderer(content: view.frame(width: 300)).nsImage != nil)
    }
}
