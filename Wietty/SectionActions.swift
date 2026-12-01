import Foundation
import WiettyCore
import WiettyShared

/// What a section can do for its workspaces and rows.
///
/// The six at the top are the ones the control channel has a method for, so every
/// section has them. Every other member is optional: nil means the section cannot,
/// and the card then offers no item for it. That is what `WorkspaceMenu` and
/// `TerminalRowMenu` build their lists from, in place of a flag saying whether the
/// card is local.
///
/// The row an action receives is the row as it is when the user acts, with its live
/// title and run state. The workspace it receives is the one the card was drawn
/// with: it names the workspace and its rows, and its rows may lack what ticks.
///
/// A member that takes a `ManagedProcess` belongs to rows only a section with
/// `LocalWorkspaceExtras` draws (processes, tests, checks), so a section that has
/// the rows has the actions.
@MainActor
struct SectionActions {
    // MARK: The six with a method on the channel

    var openTerminal: (Workspace) async throws -> TerminalOpenResult
    var openClaude: (Workspace) async throws -> TerminalOpenResult
    /// Answers the session the row has once it is started.
    var activate: (TerminalRow, Workspace) async throws -> String
    /// Answers the row's new session.
    var restart: (TerminalRow, Workspace) async throws -> String
    /// Ends the row's session and keeps the row.
    var stop: (TerminalRow, Workspace) async throws -> Void
    /// Ends the row's session and removes the row.
    var close: (TerminalRow, Workspace) async throws -> Void

    // MARK: Rows, with no method yet

    var renameTerminal: ((TerminalRow, Workspace) -> Void)?
    var removeTerminal: ((TerminalRow, Workspace) -> Void)?

    // MARK: The workspace's menu, with no method yet

    /// Starts one of this Mac's agents with its default arguments.
    var addAgent: ((AgentDefinition, Workspace) -> Void)?
    /// The same, after asking what to run it with.
    var addAgentWithArgs: ((AgentDefinition, Workspace) -> Void)?
    var addWorkspace: (() -> Void)?
    var editWorkspace: ((Workspace) -> Void)?
    var renameWorkspace: ((Workspace) -> Void)?
    var enableConfigSync: ((Workspace) -> Void)?
    var removeWorkspace: ((Workspace) -> Void)?

    // MARK: The header's marker, with no method yet

    /// Applies a `wietty.json` that changed on disk.
    var applyConfig: ((Workspace) -> Void)?

    // MARK: Processes, tests and checks, with no method yet

    var startProcess: ((ManagedProcess, Workspace) -> Void)?
    var stopProcess: ((ManagedProcess, Workspace) -> Void)?
    var restartProcess: ((ManagedProcess, Workspace) -> Void)?
    var killProcess: ((ManagedProcess, Workspace) -> Void)?
    var openProcessLog: ((ManagedProcess, Workspace) -> Void)?
    var runTest: ((ManagedProcess, Workspace) -> Void)?
    var runAllTests: ((Workspace) -> Void)?
    var openTestLog: ((ManagedProcess, Workspace) -> Void)?
    var runCheck: ((ManagedProcess, Workspace) -> Void)?
    var openCheckLog: ((ManagedProcess, Workspace) -> Void)?

    /// Which of the optional actions exist, in the order they are declared. This is
    /// the one thing about a section's actions that a card draws (its menus are built
    /// from it), so it is what a card compares to know whether to draw again.
    var offered: [Bool] {
        [renameTerminal != nil, removeTerminal != nil,
         addAgent != nil, addAgentWithArgs != nil, addWorkspace != nil, editWorkspace != nil,
         renameWorkspace != nil, enableConfigSync != nil, removeWorkspace != nil,
         applyConfig != nil,
         startProcess != nil, stopProcess != nil, restartProcess != nil, killProcess != nil,
         openProcessLog != nil, runTest != nil, runAllTests != nil, openTestLog != nil,
         runCheck != nil, openCheckLog != nil]
    }
}

/// Why one of the six actions has no value to answer with.
///
/// TEMPORARY. Until the sections call a `WorkspaceStore`, the six are wrappers around
/// what the card called before (`ProjectStore` for the local section, the old
/// `RemoteWorkspaceStore` for a remote one), and those report a failure themselves:
/// the local ones in `ProjectStore.lastError`, the remote ones in `lastActionError`.
/// So nothing shows these errors and the card drops them. Task 10 removes the remote
/// wrappers and task 12 the local ones, and this type goes with the last of them.
enum SectionActionFailure: Error, Equatable {
    /// The sidebar is busy with another action, and this one was not started.
    case busy
    /// The workspace or the row is no longer in the store.
    case gone
    /// The action was made and left nothing to answer with. What went wrong has been
    /// said where the section says it.
    case failed
    /// The old remote routes answer no row and no session: the request is sent, and
    /// the next snapshot shows what came of it.
    case unanswered
}
