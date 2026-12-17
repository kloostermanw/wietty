import Foundation
import WiettyShared

/// What a section asks its store to do to its workspaces: the management methods of
/// the control channel, in every section, this Mac's own and another's (D2).
///
/// Each names its workspace and group by id, reads the store's state where it needs
/// to know something (the collapse to flip, the rows that run), and runs through the
/// section's `SectionRequests`, where a failure is kept for the section to show.
/// Nothing is changed ahead of the answer: the state that follows draws the change
/// (D1).
///
/// Each answers the task its request runs in, which only a test awaits.
@MainActor
struct WorkspaceManagement {
    let store: WorkspaceStore
    let requests: SectionRequests
    /// Whether `store` is still the one the section draws. A failure of a request
    /// made on a store that was replaced since is not shown in the section.
    var storeIsCurrent: @MainActor () -> Bool = { true }

    /// Runs one request on the section's `requests`, shown only while the store is
    /// current.
    private func run(_ request: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        requests.run(reports: storeIsCurrent, request)
    }

    /// Renames the workspace to what was typed. A field left blank gives the
    /// workspace back its own name, as the rename dialog says, and as Reset name does.
    @discardableResult
    func rename(_ workspace: UUID, to typed: String) -> Task<Void, Never> {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? nil : trimmed
        return run { [store] in try await store.renameWorkspace(workspace, to: name) }
    }

    @discardableResult
    func resetName(_ workspace: UUID) -> Task<Void, Never> {
        run { [store] in try await store.renameWorkspace(workspace, to: nil) }
    }

    /// Puts the workspace in `group`, or in none for nil.
    @discardableResult
    func setGroup(of workspace: UUID, to group: UUID?) -> Task<Void, Never> {
        run { [store] in try await store.setGroup(of: workspace, to: group) }
    }

    /// Creates a group with the name typed, and puts the workspace in the group the
    /// server answered with. A name the server refuses is its message, and the
    /// workspace stays where it was.
    @discardableResult
    func createGroup(named typed: String, for workspace: UUID) -> Task<Void, Never> {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return run { [store] in
            let group = try await store.createGroup(named: name)
            try await store.setGroup(of: workspace, to: group)
        }
    }

    /// Selects the group the section shows, or All for nil. The selection is the
    /// server's, shared by every viewer of that Mac (D3), so the section is filtered
    /// once the state that answers this comes in.
    @discardableResult
    func selectGroup(_ group: UUID?) -> Task<Void, Never> {
        run { [store] in try await store.selectGroup(group) }
    }

    /// Removes the workspace, its terminals included. Called once the user has
    /// confirmed it (`removal(of:in:)`).
    @discardableResult
    func delete(_ workspace: UUID) -> Task<Void, Never> {
        run { [store] in try await store.deleteWorkspace(workspace) }
    }

    /// Moves the workspace in front of `before`, or to the end for nil.
    @discardableResult
    func move(_ workspace: UUID, before: UUID?) -> Task<Void, Never> {
        run { [store] in try await store.moveWorkspace(workspace, before: before) }
    }

    /// Asks for the opposite of the collapse the state carries for the workspace.
    /// Nothing for a store that does not manage (a Mac of 2.1.0, whose cards are
    /// always open) or a workspace the state no longer has.
    @discardableResult
    func toggleCollapsed(_ workspace: UUID) -> Task<Void, Never>? {
        guard store.supportsManagement,
              let collapsed = store.workspaces.first(where: { $0.id == workspace })?.collapsed else {
            return nil
        }
        return run { [store] in try await store.setCollapsed(workspace, !collapsed) }
    }

    /// The question Remove asks for the workspace, from the state as it is now, or
    /// nil for one the state no longer has.
    func removal(of workspace: UUID, in source: SectionSource) -> WorkspaceRemoval? {
        WorkspaceRemoval.asking(workspace, in: source, workspaces: store.workspaces)
    }
}

/// The window's dialogs a card's management opens. Each is handed the workspace the
/// card was drawn with, for its id and the name to start from.
struct WorkspaceDialogs {
    var rename: (Workspace) -> Void
    var remove: (Workspace) -> Void
    var newGroup: (Workspace) -> Void
}

extension SectionActions {
    /// These actions, with the management of the section's workspaces on top: what
    /// needs no question is a request at once, and Rename, Remove and New group…
    /// open the window's dialogs, which make their request when answered.
    func managing(_ management: WorkspaceManagement, dialogs: WorkspaceDialogs) -> SectionActions {
        var actions = self
        actions.renameWorkspace = dialogs.rename
        actions.removeWorkspace = dialogs.remove
        actions.askNewGroup = dialogs.newGroup
        actions.resetWorkspaceName = { _ = management.resetName($0.id) }
        actions.setWorkspaceGroup = { _ = management.setGroup(of: $0.id, to: $1) }
        actions.moveWorkspace = { _ = management.move($0, before: $1) }
        actions.toggleWorkspaceCollapsed = { _ = management.toggleCollapsed($0) }
        return actions
    }
}

/// What Remove asks before a workspace goes: its name, and how many of its
/// terminals run, since they are closed with it.
struct WorkspaceRemoval: Equatable {
    let source: SectionSource
    let workspace: UUID
    let name: String
    /// The rows of the workspace that are running when the question is asked.
    let running: Int

    var title: String { "Remove “\(name)”?" }

    var message: String {
        let terminals: String
        switch running {
        case 0: terminals = "No terminal of it is running."
        case 1: terminals = "Its one running terminal is closed."
        default: terminals = "Its \(running) running terminals are closed."
        }
        return terminals + " Its folder on disk is left as it is."
    }

    /// The question for a workspace of `workspaces`, or nil when it is not there.
    static func asking(_ workspace: UUID, in source: SectionSource,
                       workspaces: [Workspace]) -> WorkspaceRemoval? {
        guard let found = workspaces.first(where: { $0.id == workspace }) else { return nil }
        return WorkspaceRemoval(source: source, workspace: workspace, name: found.name,
                                running: found.terminals.filter(\.running).count)
    }
}
