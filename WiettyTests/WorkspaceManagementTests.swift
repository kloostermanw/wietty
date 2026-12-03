import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What a card's menu offers, from its section's store (`WorkspaceCardActions`).
@MainActor
@Suite struct WorkspaceCardActionsTests {
    private let work = GroupItem(id: UUID(), name: "Work")
    private let home = GroupItem(id: UUID(), name: "Home")

    /// A store whose server sent no `groups` part (a Mac of 2.1.0) offers no
    /// management, whatever the workspace says.
    @Test func aStoreWithoutAGroupsPartOffersNoManagement() async {
        let workspace = Workspace(id: UUID(), name: "demo", terminals: [], group: work.id, customName: true)
        let served = ServedStore()
        await served.connect([workspace])
        let card = WorkspaceCardActions.make(store: served.store, workspace: workspace)
        #expect(!card.canManage)
        #expect(card.groups.isEmpty)
        served.store.stop()
    }

    /// With a `groups` part the store manages, and the card lists its groups in the
    /// server's order.
    @Test func aStoreWithAGroupsPartOffersManagementAndItsGroups() async {
        let workspace = Workspace(id: UUID(), name: "demo", terminals: [])
        let served = ServedStore()
        await served.connect([workspace])
        await served.send(groups: GroupList(groups: [work, home]))
        let card = WorkspaceCardActions.make(store: served.store, workspace: workspace)
        #expect(card == WorkspaceCardActions(canManage: true, canResetName: false,
                                             groups: [work, home], currentGroup: nil))
        served.store.stop()
    }

    /// A workspace with a name of its own can have it reset; one without cannot.
    @Test func aRenamedWorkspaceCanBeReset() async {
        let renamed = Workspace(id: UUID(), name: "Payments", terminals: [], customName: true)
        let plain = Workspace(id: UUID(), name: "api", terminals: [])
        let served = ServedStore()
        await served.connect([renamed, plain])
        await served.send(groups: GroupList(groups: []))
        #expect(WorkspaceCardActions.make(store: served.store, workspace: renamed).canResetName)
        #expect(!WorkspaceCardActions.make(store: served.store, workspace: plain).canResetName)
        served.store.stop()
    }

    /// A grouped workspace names its group, which the submenu marks.
    @Test func aGroupedWorkspaceNamesItsGroup() async {
        let grouped = Workspace(id: UUID(), name: "demo", terminals: [], group: home.id)
        let served = ServedStore()
        await served.connect([grouped])
        await served.send(groups: GroupList(groups: [work, home]))
        #expect(WorkspaceCardActions.make(store: served.store, workspace: grouped).currentGroup == home.id)
        served.store.stop()
    }

    /// The menu offers management only where the card says the store can.
    @Test func theMenuOffersManagementOnlyWhereTheStoreCan() {
        var managed = WorkspaceCardActions.unmanaged
        managed.canManage = true
        let actions = SectionActions.everything()
        #expect(WorkspaceMenu.items(actions: actions, agents: [], syncEnabled: true, card: .unmanaged)
            == [.addTerminal, .addClaude, .checks, .addWorkspace, .separator, .editWorkspace])
        #expect(WorkspaceMenu.items(actions: actions, agents: [], syncEnabled: true, card: managed)
            == [.addTerminal, .addClaude, .checks, .addWorkspace, .separator, .editWorkspace,
                .renameWorkspace, .workspaceGroup, .removeWorkspace])
        managed.canResetName = true
        #expect(WorkspaceMenu.items(actions: actions, agents: [], syncEnabled: true, card: managed)
            == [.addTerminal, .addClaude, .checks, .addWorkspace, .separator, .editWorkspace,
                .renameWorkspace, .resetWorkspaceName, .workspaceGroup, .removeWorkspace])
    }

    /// A card of another Mac that manages has the same four, and nothing that is
    /// only this Mac's.
    @Test func aManagingRemoteCardOffersTheFour() {
        let card = WorkspaceCardActions(canManage: true, canResetName: true, groups: [], currentGroup: nil)
        var actions = SectionActions.requestsOnly()
        actions.renameWorkspace = { _ in }
        actions.resetWorkspaceName = { _ in }
        actions.setWorkspaceGroup = { _, _ in }
        actions.askNewGroup = { _ in }
        actions.removeWorkspace = { _ in }
        #expect(WorkspaceMenu.items(actions: actions, agents: [], syncEnabled: true, card: card)
            == [.addTerminal, .addClaude, .separator,
                .renameWorkspace, .resetWorkspaceName, .workspaceGroup, .removeWorkspace])
    }
}

/// One section's requests and the message of its last failure.
@MainActor
@Suite struct SectionRequestsTests {
    @Test func anInvalidRequestLeavesTheServersMessage() async {
        let requests = SectionRequests()
        await requests.run { throw ControlError(code: "invalid", message: "A name cannot be empty.") }.value
        #expect(requests.message == "A name cannot be empty.")
        requests.dismiss()
        #expect(requests.message == nil)
    }

    /// Another client's delete got there first: the state already shows it, so
    /// nothing is said, and an earlier message stays as it was.
    @Test func aNotFoundIsDropped() async {
        let requests = SectionRequests()
        await requests.run { throw ControlError(code: ControlErrorCode.notFound, message: "No such workspace.") }.value
        #expect(requests.message == nil)
        await requests.run { throw ControlError(code: "failed", message: "It broke.") }.value
        await requests.run { throw ControlError(code: ControlErrorCode.notFound, message: "No such workspace.") }.value
        #expect(requests.message == "It broke.")
    }

    @Test func aRequestThatSucceedsSaysNothing() async {
        let requests = SectionRequests()
        await requests.run {}.value
        #expect(requests.message == nil)
    }
}

/// The section's management actions, each one request on the section's real
/// `WorkspaceStore`, naming its workspace and group by id.
@MainActor
@Suite struct WorkspaceManagementTests {
    /// What the window's dialogs were opened for.
    private final class Asked {
        var renames: [UUID] = []
        var removals: [UUID] = []
        var newGroups: [UUID] = []
    }

    private let alpha = Workspace(id: UUID(), name: "alpha", terminals: [
        TerminalRow(id: UUID(), session: "s1", label: "Terminal 1", kind: RowKind.terminal,
                    running: true, exited: false, needsAttention: false),
        TerminalRow(id: UUID(), session: "s2", label: "Claude 1", kind: RowKind.claude,
                    running: true, exited: false, needsAttention: false),
        TerminalRow(id: UUID(), session: "", label: "Terminal 2", kind: RowKind.terminal,
                    running: false, exited: false, needsAttention: false),
    ], customName: true)
    private let beta = Workspace(id: UUID(), name: "beta", terminals: [])
    private let work = GroupItem(id: UUID(), name: "Work")

    private func section(groups: Bool = true)
        async -> (ServedStore, WorkspaceManagement, SectionActions, Asked) {
        let served = ServedStore()
        await served.connect([alpha, beta])
        if groups { await served.send(groups: GroupList(groups: [work])) }
        let management = WorkspaceManagement(store: served.store, requests: SectionRequests())
        let asked = Asked()
        let actions = SectionActions.requestsOnly().managing(management, dialogs: WorkspaceDialogs(
            rename: { asked.renames.append($0.id) },
            remove: { asked.removals.append($0.id) },
            newGroup: { asked.newGroups.append($0.id) }))
        return (served, management, actions, asked)
    }

    private func id(_ workspace: Workspace) -> String { workspace.id.uuidString }

    @Test func renameAsksAndThenSendsTheTrimmedName() async throws {
        let (served, management, actions, asked) = await section()
        let action = try #require(actions.renameWorkspace)
        action(alpha)
        #expect(asked.renames == [alpha.id])
        management.rename(alpha.id, to: "  Payments  ")
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.workspaceRename)
        #expect(request?.params == #"{"name":"Payments","workspace":"\#(id(alpha))"}"#)
        served.store.stop()
    }

    /// A cleared field gives the workspace its own name back, as Reset name does.
    @Test func aClearedRenameResets() async {
        let (served, management, _, _) = await section()
        management.rename(alpha.id, to: "   ")
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.workspaceRename)
        #expect(request?.params == #"{"workspace":"\#(id(alpha))"}"#)
        served.store.stop()
    }

    @Test func resetNameSendsARenameWithNoName() async throws {
        let (served, _, actions, _) = await section()
        let action = try #require(actions.resetWorkspaceName)
        action(alpha)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.workspaceRename)
        #expect(request?.params == #"{"workspace":"\#(id(alpha))"}"#)
        served.store.stop()
    }

    @Test func aGroupAndNoneAreEachOneSetGroup() async throws {
        let (served, _, actions, _) = await section()
        let setGroup = try #require(actions.setWorkspaceGroup)
        setGroup(beta, work.id)
        var request = await served.request(1)
        #expect(request?.method == ControlMethod.workspaceSetGroup)
        #expect(request?.params == #"{"group":"\#(work.id.uuidString)","workspace":"\#(id(beta))"}"#)
        served.answer(request)
        setGroup(beta, nil)
        request = await served.request(2)
        #expect(request?.method == ControlMethod.workspaceSetGroup)
        #expect(request?.params == #"{"workspace":"\#(id(beta))"}"#)
        served.store.stop()
    }

    /// New group… asks a name, creates the group, and puts the workspace in the group
    /// the server answered with.
    @Test func aNewGroupIsCreatedAndThenSet() async throws {
        let (served, management, actions, asked) = await section()
        let action = try #require(actions.askNewGroup)
        action(beta)
        #expect(asked.newGroups == [beta.id])
        let created = UUID()
        let done = management.createGroup(named: " Later ", for: beta.id)
        var request = await served.request(1)
        #expect(request?.method == ControlMethod.groupCreate)
        #expect(request?.params == #"{"name":"Later"}"#)
        served.answer(request, #"{"group":"\#(created.uuidString)"}"#)
        request = await served.request(2)
        #expect(request?.method == ControlMethod.workspaceSetGroup)
        #expect(request?.params == #"{"group":"\#(created.uuidString)","workspace":"\#(id(beta))"}"#)
        served.answer(request)
        await done.value
        #expect(management.requests.message == nil)
        served.store.stop()
    }

    /// Remove asks first, with the workspace's name and how many of its rows run,
    /// and sends nothing until the question is answered: the first request is the
    /// delete.
    @Test func removeIsSentOnlyAfterTheConfirmation() async throws {
        let (served, management, actions, asked) = await section()
        let action = try #require(actions.removeWorkspace)
        action(alpha)
        #expect(asked.removals == [alpha.id])
        let removal = try #require(management.removal(of: alpha.id, in: .local))
        #expect(removal.name == "alpha")
        #expect(removal.running == 2)
        management.delete(removal.workspace)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.workspaceDelete)
        #expect(request?.params == #"{"workspace":"\#(id(alpha))"}"#)
        served.store.stop()
    }

    @Test func aDropMovesBeforeACardOrToTheEnd() async throws {
        let (served, _, actions, _) = await section()
        let move = try #require(actions.moveWorkspace)
        move(beta.id, alpha.id)
        var request = await served.request(1)
        #expect(request?.method == ControlMethod.workspaceMove)
        #expect(request?.params == #"{"before":"\#(id(alpha))","workspace":"\#(id(beta))"}"#)
        served.answer(request)
        move(alpha.id, nil)
        request = await served.request(2)
        #expect(request?.method == ControlMethod.workspaceMove)
        #expect(request?.params == #"{"workspace":"\#(id(alpha))"}"#)
        served.store.stop()
    }

    /// The collapse control asks for the opposite of what the state says, and draws
    /// nothing ahead of the answer.
    @Test func theCollapseControlSendsTheOppositeOfTheState() async throws {
        let (served, _, actions, _) = await section()
        let toggle = try #require(actions.toggleWorkspaceCollapsed)
        toggle(alpha.id)
        var request = await served.request(1)
        #expect(request?.method == ControlMethod.workspaceSetCollapsed)
        #expect(request?.params == #"{"collapsed":true,"workspace":"\#(id(alpha))"}"#)
        #expect(served.store.workspaces.first?.collapsed == false)
        served.answer(request)
        var collapsed = alpha
        collapsed.collapsed = true
        await served.send([collapsed, beta])
        toggle(alpha.id)
        request = await served.request(2)
        #expect(request?.params == #"{"collapsed":false,"workspace":"\#(id(alpha))"}"#)
        served.store.stop()
    }

    /// A server with no management is sent none of these: the toggle does nothing,
    /// so the next request the store sends is the one made after it.
    @Test func aStoreWithoutManagementIsSentNoCollapse() async throws {
        let (served, management, actions, _) = await section(groups: false)
        let action = try #require(actions.toggleWorkspaceCollapsed)
        action(alpha.id)
        management.move(alpha.id, before: nil)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.workspaceMove)
        served.store.stop()
    }

    /// A failure is the section's message with the server's text.
    @Test func aFailureIsTheSectionsMessage() async {
        let (served, management, _, _) = await section()
        let done = management.rename(alpha.id, to: "x")
        let request = await served.request(1)
        served.fail(request, ControlError(code: "invalid", message: "That name is taken."))
        await done.value
        #expect(management.requests.message == "That name is taken.")
        served.store.stop()
    }
}

/// What the confirmation of Remove says.
@Suite struct WorkspaceRemovalTests {
    private func removal(running: Int) -> WorkspaceRemoval {
        WorkspaceRemoval(source: .local, workspace: UUID(), name: "api", running: running)
    }

    @Test func itNamesTheWorkspaceAndCountsItsRunningTerminals() {
        #expect(removal(running: 0).title == "Remove “api”?")
        #expect(removal(running: 0).message
            == "No terminal of it is running. Its folder on disk is left as it is.")
        #expect(removal(running: 1).message
            == "Its one running terminal is closed. Its folder on disk is left as it is.")
        #expect(removal(running: 3).message
            == "Its 3 running terminals are closed. Its folder on disk is left as it is.")
    }

    @Test func aWorkspaceThatIsGoneIsNotAsked() {
        #expect(WorkspaceRemoval.asking(UUID(), in: .local, workspaces: []) == nil)
    }
}

/// Which drops a section takes, and where it offers a drag at all.
@MainActor
@Suite struct WorkspaceSectionDropTests {
    private let own = Workspace(id: UUID(), name: "own", terminals: [])

    /// A card of this section's store is moved; a card dragged from another section
    /// names a workspace this store does not have, and the drop is refused, so
    /// nothing is sent.
    @Test func onlyACardOfTheSectionsOwnStoreIsTaken() {
        #expect(WorkspaceSectionView.droppedWorkspace([own.id.uuidString], in: [own]) == own.id)
        #expect(WorkspaceSectionView.droppedWorkspace([UUID().uuidString], in: [own]) == nil)
        #expect(WorkspaceSectionView.droppedWorkspace(["not an id"], in: [own]) == nil)
        #expect(WorkspaceSectionView.droppedWorkspace([], in: [own]) == nil)
    }

    /// Drag and the end zone are offered only where the store manages and the
    /// section has the move.
    @Test func dragIsOfferedOnlyWhereTheStoreManages() async {
        let served = ServedStore()
        await served.connect([own])
        #expect(WorkspaceSectionView.reorder(on: served.store, actions: .everything()) == nil)
        await served.send(groups: GroupList(groups: []))
        #expect(WorkspaceSectionView.reorder(on: served.store, actions: .everything()) != nil)
        #expect(WorkspaceSectionView.reorder(on: served.store, actions: .requestsOnly()) == nil)
        served.store.stop()
    }
}

/// A card of a Mac of 2.1.0 cannot be collapsed: no chevron, no tap, drawn expanded.
@MainActor
@Suite struct WorkspaceCardCollapsibleTests {
    private let workspace = Workspace(id: UUID(), name: "demo", terminals: [])

    @Test func aCardOfAStoreThatDoesNotManageIsNotCollapsible() {
        let card = WorkspaceCardView(workspace: workspace, collapsed: true, actions: .requestsOnly(),
                                     management: .unmanaged, onToggleCollapsed: {})
        #expect(!card.isCollapsible)
        #expect(!card.drawsCollapsed)
    }

    @Test func aCardOfAStoreThatManagesDrawsTheStatesCollapse() {
        let managed = WorkspaceCardActions(canManage: true, canResetName: false, groups: [], currentGroup: nil)
        for collapsed in [true, false] {
            let card = WorkspaceCardView(workspace: workspace, collapsed: collapsed, actions: .requestsOnly(),
                                         management: managed, onToggleCollapsed: {})
            #expect(card.isCollapsible)
            #expect(card.drawsCollapsed == collapsed)
        }
    }
}

/// A failure of a request made on a store the section no longer draws (an edited
/// connection) is not shown in the section.
@MainActor
@Suite struct WorkspaceManagementStaleStoreTests {
    private final class Current {
        var value = true
    }

    @Test func aReplacedStoresFailureIsNotShown() async {
        let workspace = Workspace(id: UUID(), name: "demo", terminals: [])
        let served = ServedStore()
        await served.connect([workspace])
        await served.send(groups: GroupList(groups: []))
        let current = Current()
        let management = WorkspaceManagement(store: served.store, requests: SectionRequests(),
                                             storeIsCurrent: { current.value })
        let stale = management.rename(workspace.id, to: "x")
        let first = await served.request(1)
        current.value = false
        served.fail(first, ControlError(code: "failed", message: "Connection lost."))
        await stale.value
        #expect(management.requests.message == nil)

        // The control: the same failure while the store is current is shown.
        current.value = true
        let live = management.rename(workspace.id, to: "y")
        let second = await served.request(2)
        served.fail(second, ControlError(code: "failed", message: "Connection lost."))
        await live.value
        #expect(management.requests.message == "Connection lost.")
        served.store.stop()
    }
}
