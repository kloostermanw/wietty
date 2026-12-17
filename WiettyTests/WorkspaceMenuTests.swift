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

    /// What a card knows of a workspace's config entry, with sync as given.
    private func config(sync: Bool, error: String? = nil) -> CardConfig {
        CardConfig(sync: sync, changed: false, pending: false, error: error)
    }

    private func full(config: CardConfig? = nil) -> [WorkspaceMenuItem] {
        WorkspaceMenu.items(actions: .everything(), agents: [claude], config: config, card: managed)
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

    /// Sync can only be turned on, so the item is there only while it is off.
    @Test func enablingSyncIsOfferedOnlyWhileSyncIsOff() {
        #expect(full(config: config(sync: false)).contains(.enableConfigSync))
        #expect(!full(config: config(sync: true)).contains(.enableConfigSync))
        #expect(full(config: config(sync: false)).last == .removeWorkspace)
    }

    /// A workspace with no `config` entry (a Mac of 2.3.0, which sends no `config`
    /// part, or a workspace the part does not list) is unknown and not "sync off":
    /// nothing is offered.
    @Test func enablingSyncIsNotOfferedWithoutAConfigEntry() {
        #expect(!full(config: nil).contains(.enableConfigSync))
    }

    /// A file that exists and cannot be read is a file with sync on, so there is
    /// nothing to enable.
    @Test func enablingSyncIsNotOfferedForAnUnreadableFile() {
        #expect(!full(config: config(sync: true, error: "Unexpected character")).contains(.enableConfigSync))
    }

    /// And only by a section that can turn it on, whatever the entry says.
    @Test func enablingSyncIsNotOfferedByASectionThatCannot() {
        #expect(!WorkspaceMenu.items(actions: .requestsOnly(), agents: [], config: config(sync: false))
            .contains(.enableConfigSync))
    }

    /// Edit workspace… follows the section's `config.edit`: a section with config
    /// and no edit (another Mac's until its Edit page exists) does not offer it, and
    /// still offers Enable config sync.
    @Test func editWorkspaceFollowsTheConfigsEdit() {
        var withEdit = SectionActions.requestsOnly()
        withEdit.config = ConfigActions.noop
        #expect(WorkspaceMenu.items(actions: withEdit, agents: [], config: nil).contains(.editWorkspace))
        var noEdit = withEdit
        noEdit.config?.edit = nil
        let items = WorkspaceMenu.items(actions: noEdit, agents: [], config: config(sync: false))
        #expect(!items.contains(.editWorkspace))
        #expect(items.contains(.enableConfigSync))
        #expect(!WorkspaceMenu.items(actions: .requestsOnly(), agents: [], config: nil).contains(.editWorkspace))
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
        for entry in [nil, config(sync: true), config(sync: false)] {
            #expect(WorkspaceMenu.items(actions: .requestsOnly(), agents: [], config: entry)
                == [.addTerminal, .addClaude])
        }
    }

    /// Claude by name is what a section whose agent list is empty offers, and then
    /// no agent submenu, whatever its actions, local or remote.
    @Test func claudeIsOfferedByNameWhenTheAgentListIsEmpty() {
        let items = WorkspaceMenu.items(actions: .everything(), agents: [], config: nil)
        #expect(items.contains(.addClaude))
        #expect(!items.contains(.addAgent))
        #expect(!items.contains(.addAgentWithArgs))
        #expect(items.prefix(3) == [.addTerminal, .addClaude, .checks])
        // The remote half: a section with the requests only, which is a card of
        // another Mac, offers the same.
        let remote = WorkspaceMenu.items(actions: .requestsOnly(), agents: [], config: nil)
        #expect(remote == [.addTerminal, .addClaude])
    }

    /// With a non empty list the submenus replace the "Claude" item, in every
    /// section: "Add Agent" is a request every section has, "with args" needs the
    /// window's dialog.
    @Test func noClaudeItemBesideANonEmptyAgentList() {
        #expect(!full().contains(.addClaude))
        #expect(WorkspaceMenu.items(actions: .requestsOnly(), agents: [claude], config: nil)
            == [.addTerminal, .addAgent])
        var actions = SectionActions.requestsOnly()
        actions.askAgentArguments = { _, _ in }
        #expect(WorkspaceMenu.items(actions: actions, agents: [claude], config: nil)
            == [.addTerminal, .addAgent, .addAgentWithArgs])
    }

    /// Each item follows its own action: added alone to the six, an action adds its
    /// item and no other. The items below the separator bring the separator with them.
    /// The card is one of a store that manages, with a name of its own, so every
    /// management item can be offered.
    @Test func eachItemFollowsItsOwnAction() {
        let card = WorkspaceCardActions(canManage: true, canResetName: true, groups: [], currentGroup: nil)
        var noEdit = ConfigActions.noop
        noEdit.edit = nil
        let cases: [(String, (inout SectionActions) -> Void, [WorkspaceMenuItem])] = [
            ("addAgentWithArgs", { $0.askAgentArguments = { _, _ in } },
             [.addTerminal, .addAgent, .addAgentWithArgs]),
            ("jobs", { $0.jobs = JobActions.noop }, [.addTerminal, .addClaude, .checks]),
            ("addWorkspace", { $0.addWorkspace = {} }, [.addTerminal, .addClaude, .addWorkspace]),
            // The loop's entry says sync is off, so the section's config also offers to
            // turn it on.
            ("editWorkspace", { $0.config = ConfigActions.noop },
             [.addTerminal, .addClaude, .separator, .editWorkspace, .enableConfigSync]),
            ("renameWorkspace", { $0.renameWorkspace = { _ in } },
             [.addTerminal, .addClaude, .separator, .renameWorkspace]),
            ("resetWorkspaceName", { $0.resetWorkspaceName = { _ in } },
             [.addTerminal, .addClaude, .separator, .resetWorkspaceName]),
            ("setWorkspaceGroup", { $0.setWorkspaceGroup = { _, _ in } },
             [.addTerminal, .addClaude, .separator, .workspaceGroup]),
            ("enableConfigSync", { $0.config = noEdit },
             [.addTerminal, .addClaude, .separator, .enableConfigSync]),
            ("removeWorkspace", { $0.removeWorkspace = { _ in } },
             [.addTerminal, .addClaude, .separator, .removeWorkspace]),
        ]
        for (name, add, expected) in cases {
            var actions = SectionActions.requestsOnly()
            add(&actions)
            #expect(WorkspaceMenu.items(actions: actions, agents: name.hasPrefix("addAgent") ? [claude] : [],
                                        config: config(sync: false), card: card) == expected,
                    "\(name)")
        }
    }

    /// An action the menu has no item for changes nothing in it: the rows' actions
    /// and the header's marker are not menu items. (The jobs bring the Checks
    /// submenu, `eachItemFollowsItsOwnAction`.)
    @Test func actionsWithNoItemLeaveTheMenuAlone() {
        var actions = SectionActions.requestsOnly()
        actions.askRename = { _, _ in }
        #expect(WorkspaceMenu.items(actions: actions, agents: [], config: nil)
            == [.addTerminal, .addClaude])
    }

    @Test func everyItemButTheSeparatorIsTitled() {
        for item in full(config: config(sync: false)) + [.addClaude] where item != .separator {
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

    /// A card of the local section: every action, and its jobs and config as the
    /// channel's parts carry them.
    private func localCard(agents: [AgentDefinition], withCheck: Bool = false) throws -> WorkspaceCardView {
        let store = try store(agents: agents, withCheck: withCheck)
        return WorkspaceCardView(workspace: ControlStateEncoder.workspaces(from: store)[0],
                                 collapsed: false, actions: .everything(),
                                 config: CardConfig.make(ControlStateEncoder.config(from: store).first),
                                 isLocal: true,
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

    /// A card of another Mac: the requests and no config.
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
