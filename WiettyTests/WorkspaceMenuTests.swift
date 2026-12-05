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
/// `requestsOnly()` has none of them: the nine requests every section has.
@MainActor
@Suite struct WorkspaceMenuTests {
    private let claude = Agent(id: UUID(), name: "Claude", command: "claude", defaultArguments: "")

    /// A card of a store that manages, whose workspace has no name of its own.
    private let managed = WorkspaceCardActions(canManage: true, canResetName: false,
                                               groups: [], currentGroup: nil)

    private func full(syncEnabled: Bool = true) -> [WorkspaceMenuItem] {
        WorkspaceMenu.items(actions: .everything(), agents: [claude], syncEnabled: syncEnabled,
                            card: managed)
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
                           .separator, .editWorkspace, .renameWorkspace, .workspaceGroup,
                           .removeWorkspace])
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
        #expect(!WorkspaceMenu.items(actions: .requestsOnly(), agents: [], syncEnabled: false)
            .contains(.enableConfigSync))
    }

    /// An empty checks submenu, like the agent ones, says a check is configured in
    /// `wietty.json` rather than reading as a menu that failed to build.
    @Test func anEmptyChecksSubmenuSaysWhereChecksComeFrom() {
        #expect(WorkspaceMenu.noChecks.contains("wietty.json"))
    }

    /// A section with none of the optional actions and no agents offers a terminal
    /// and Claude by name. That is a card of another Mac whose list is empty: the
    /// workspace is not this app's to rename, edit or remove.
    @Test func aSectionWithOnlyTheRequestsAndNoAgentsOffersATerminalAndClaude() {
        for syncEnabled in [true, false] {
            #expect(WorkspaceMenu.items(actions: .requestsOnly(), agents: [], syncEnabled: syncEnabled)
                == [.addTerminal, .addClaude])
        }
    }

    /// Claude by name is what a section whose agent list is empty offers, and then
    /// no agent submenu, whatever its actions, local or remote.
    @Test func claudeIsOfferedByNameWhenTheAgentListIsEmpty() {
        let items = WorkspaceMenu.items(actions: .everything(), agents: [], syncEnabled: true)
        #expect(items.contains(.addClaude))
        #expect(!items.contains(.addAgent))
        #expect(!items.contains(.addAgentWithArgs))
        #expect(items.prefix(3) == [.addTerminal, .addClaude, .checks])
        // The remote half: a section with the requests only, which is a card of
        // another Mac, offers the same.
        let remote = WorkspaceMenu.items(actions: .requestsOnly(), agents: [], syncEnabled: true)
        #expect(remote == [.addTerminal, .addClaude])
    }

    /// With a non empty list the submenus replace the "Claude" item, in every
    /// section: "Add Agent" is a request every section has, "with args" needs the
    /// window's dialog.
    @Test func noClaudeItemBesideANonEmptyAgentList() {
        #expect(!full().contains(.addClaude))
        #expect(WorkspaceMenu.items(actions: .requestsOnly(), agents: [claude], syncEnabled: true)
            == [.addTerminal, .addAgent])
        var actions = SectionActions.requestsOnly()
        actions.askAgentArguments = { _, _ in }
        #expect(WorkspaceMenu.items(actions: actions, agents: [claude], syncEnabled: true)
            == [.addTerminal, .addAgent, .addAgentWithArgs])
    }

    /// Each item follows its own action: added alone to the six, an action adds its
    /// item and no other. The items below the separator bring the separator with them.
    /// The card is one of a store that manages, with a name of its own, so every
    /// management item can be offered.
    @Test func eachItemFollowsItsOwnAction() {
        let card = WorkspaceCardActions(canManage: true, canResetName: true, groups: [], currentGroup: nil)
        let cases: [(String, (inout SectionActions) -> Void, [WorkspaceMenuItem])] = [
            ("addAgentWithArgs", { $0.askAgentArguments = { _, _ in } },
             [.addTerminal, .addAgent, .addAgentWithArgs]),
            ("jobs", { $0.jobs = JobActions.noop }, [.addTerminal, .addClaude, .checks]),
            ("addWorkspace", { $0.addWorkspace = {} }, [.addTerminal, .addClaude, .addWorkspace]),
            ("editWorkspace", { $0.editWorkspace = { _ in } },
             [.addTerminal, .addClaude, .separator, .editWorkspace]),
            ("renameWorkspace", { $0.renameWorkspace = { _ in } },
             [.addTerminal, .addClaude, .separator, .renameWorkspace]),
            ("resetWorkspaceName", { $0.resetWorkspaceName = { _ in } },
             [.addTerminal, .addClaude, .separator, .resetWorkspaceName]),
            ("setWorkspaceGroup", { $0.setWorkspaceGroup = { _, _ in } },
             [.addTerminal, .addClaude, .separator, .workspaceGroup]),
            ("enableConfigSync", { $0.enableConfigSync = { _ in } },
             [.addTerminal, .addClaude, .separator, .enableConfigSync]),
            ("removeWorkspace", { $0.removeWorkspace = { _ in } },
             [.addTerminal, .addClaude, .separator, .removeWorkspace]),
        ]
        for (name, add, expected) in cases {
            var actions = SectionActions.requestsOnly()
            add(&actions)
            #expect(WorkspaceMenu.items(actions: actions, agents: name.hasPrefix("addAgent") ? [claude] : [],
                                        syncEnabled: false, card: card) == expected,
                    "\(name)")
        }
    }

    /// An action the menu has no item for changes nothing in it: the rows' actions
    /// and the header's marker are not menu items. (The jobs bring the Checks
    /// submenu, `eachItemFollowsItsOwnAction`.)
    @Test func actionsWithNoItemLeaveTheMenuAlone() {
        var actions = SectionActions.requestsOnly()
        actions.askRename = { _, _ in }
        actions.applyConfig = { _ in }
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
    private func store(agents: [AgentDefinition], withCheck: Bool) throws -> ProjectStore {
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService(),
                                 checkSupervisor: CheckSupervisor(launcher: FakeProcessLauncher()))
        try store.addProject(url: folder)
        store.agents = agents
        if withCheck {
            store.checkSupervisor.apply(
                WorkspaceConfig(name: nil, agents: [], terminals: [],
                                checks: ["lint": CheckConfig(command: "lint")]),
                projectId: store.projects[0].id, directory: folder)
        }
        return store
    }

    /// A card of the local section: every action, the store's extras, and its jobs
    /// as the channel's `jobs` part carries them.
    private func localCard(agents: [AgentDefinition], withCheck: Bool = false) throws -> WorkspaceCardView {
        let store = try store(agents: agents, withCheck: withCheck)
        let extras = LocalWorkspaceExtras(store: store)
        return WorkspaceCardView(workspace: ControlStateEncoder.workspaces(from: store)[0],
                                 collapsed: false, actions: .everything(), extras: extras,
                                 jobs: ControlStateEncoder.jobs(from: store).first,
                                 agents: ControlStateEncoder.agents(from: store),
                                 onToggleCollapsed: {})
    }

    @Test func theCardRendersWithAgentsAndWithout() throws {
        for agents in [[AgentDefinition.claude], []] {
            let view = try localCard(agents: agents)
            #expect(view.agents.map(\.id) == agents.map(\.id))
            #expect(ImageRenderer(content: view.frame(width: 300)).nsImage != nil)
        }
    }

    @Test func theCardRendersWithChecksAndWithout() throws {
        for withCheck in [true, false] {
            let view = try localCard(agents: [], withCheck: withCheck)
            #expect((view.jobs?.checks.map(\.name) ?? []) == (withCheck ? ["lint"] : []))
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
                                     actions: .requestsOnly(), onToggleCollapsed: {})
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
                                     actions: .requestsOnly(), onToggleCollapsed: {})
        #expect(ImageRenderer(content: view.frame(width: 300)).nsImage != nil)
    }
}
