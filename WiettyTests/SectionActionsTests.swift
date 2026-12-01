import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

extension SectionActions {
    /// The six actions the control channel has a method for, and no other: what a
    /// section of another Mac has. Each answers at once.
    @MainActor
    static func sixOnly() -> SectionActions {
        SectionActions(
            openTerminal: { _ in TerminalOpenResult(terminal: UUID(), session: "s") },
            openClaude: { _ in TerminalOpenResult(terminal: UUID(), session: "s") },
            activate: { row, _ in row.session },
            restart: { row, _ in row.session },
            stop: { _, _ in },
            close: { _, _ in })
    }

    /// Every action there is, which is what the local section has.
    @MainActor
    static func everything() -> SectionActions {
        var actions = sixOnly()
        actions.renameTerminal = { _, _ in }
        actions.removeTerminal = { _, _ in }
        actions.addAgent = { _, _ in }
        actions.addAgentWithArgs = { _, _ in }
        actions.addWorkspace = {}
        actions.editWorkspace = { _ in }
        actions.renameWorkspace = { _ in }
        actions.enableConfigSync = { _ in }
        actions.removeWorkspace = { _ in }
        actions.applyConfig = { _ in }
        actions.startProcess = { _, _ in }
        actions.stopProcess = { _, _ in }
        actions.restartProcess = { _, _ in }
        actions.killProcess = { _, _ in }
        actions.openProcessLog = { _, _ in }
        actions.runTest = { _, _ in }
        actions.runAllTests = { _ in }
        actions.openTestLog = { _, _ in }
        actions.runCheck = { _, _ in }
        actions.openCheckLog = { _, _ in }
        return actions
    }
}

/// What a section of another Mac can do, read from the section itself and not from a
/// list a test wrote down: the six actions, wrapped around the old store, and no
/// action for anything the other Mac has no route for.
@MainActor
@Suite struct SectionActionsTests {
    /// What the section's two closures were called with, and what `onAttach` answers.
    private final class Calls {
        var attached: [UUID] = []
        var restarted: [UUID] = []
        var session: String? = "sess-new"
    }

    private let workspace = Workspace(id: UUID(), name: "demo", terminals: [])

    private func row(kind: String = RowKind.terminal) -> TerminalRow {
        TerminalRow(id: UUID(), session: "sess-old", label: "Terminal 1", kind: kind,
                    running: true, exited: false, needsAttention: false)
    }

    /// A remote section on a store that is never started, so nothing is sent anywhere.
    private func section(_ calls: Calls) -> RemoteSectionView {
        let connection = RemoteConnection(id: UUID(), name: "Other Mac", host: "127.0.0.1",
                                          port: 1, token: "throwaway")
        return RemoteSectionView(
            store: RemoteWorkspaceStore(connection: connection),
            sections: SectionCollapseState(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!),
            onRemoveConnection: {},
            onAttach: { row in
                calls.attached.append(row.id)
                return calls.session
            },
            onRestart: { calls.restarted.append($0.id) },
            isSelected: { _ in false })
    }

    @Test func aRemoteSectionHasNoActionBeyondTheSix() {
        let actions = section(Calls()).actions
        #expect(actions.renameTerminal == nil)
        #expect(actions.removeTerminal == nil)
        #expect(actions.addAgent == nil)
        #expect(actions.addAgentWithArgs == nil)
        #expect(actions.addWorkspace == nil)
        #expect(actions.editWorkspace == nil)
        #expect(actions.renameWorkspace == nil)
        #expect(actions.enableConfigSync == nil)
        #expect(actions.removeWorkspace == nil)
        #expect(actions.applyConfig == nil)
        #expect(actions.startProcess == nil)
        #expect(actions.stopProcess == nil)
        #expect(actions.restartProcess == nil)
        #expect(actions.killProcess == nil)
        #expect(actions.openProcessLog == nil)
        #expect(actions.runTest == nil)
        #expect(actions.runAllTests == nil)
        #expect(actions.openTestLog == nil)
        #expect(actions.runCheck == nil)
        #expect(actions.openCheckLog == nil)
    }

    /// The one behaviour this change is allowed: a row of another Mac offered
    /// "Rename" and "Remove", wired to nothing. It no longer offers them.
    @Test func aRemoteRowOffersNeitherRenameNorRemove() {
        let actions = section(Calls()).actions
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: actions) == [.copyId, .close])
        #expect(TerminalRowMenu.items(kind: RowKind.claude, actions: actions) == [.copyId, .close])
    }

    @Test func aRemoteCardStillOffersATerminalAndClaude() {
        let actions = section(Calls()).actions
        #expect(WorkspaceMenu.items(actions: actions, syncEnabled: true) == [.addTerminal, .addClaude])
    }

    /// A tap on a remote row is handed up with the row, and what the window answers
    /// is the session the action answers.
    @Test func activatingARemoteRowAnswersTheSessionTheWindowShows() async throws {
        let calls = Calls()
        let row = row()
        let session = try await section(calls).actions.activate(row, workspace)
        #expect(session == "sess-new")
        #expect(calls.attached == [row.id])
    }

    /// An activation that showed nothing has been said by the section already, so the
    /// action throws and names no session.
    @Test func anActivationThatShowedNothingThrows() async {
        let calls = Calls()
        calls.session = nil
        await #expect(throws: SectionActionFailure.failed) {
            _ = try await section(calls).actions.activate(row(), workspace)
        }
    }

    /// The old restart route answers no session. The press is handed up, as before,
    /// and the action says it has nothing to answer with.
    @Test func restartingARemoteRowIsHandedUpAndAnswersNothing() async {
        let calls = Calls()
        let row = row()
        await #expect(throws: SectionActionFailure.unanswered) {
            _ = try await section(calls).actions.restart(row, workspace)
        }
        #expect(calls.restarted == [row.id])
    }
}
