import Foundation
import WiettyShared

/// What the Edit workspace page draws, from its section's store. Pure.
enum WorkspaceSettingsContent: Equatable {
    /// The workspace is not in the section's state, or the section has no `config` part
    /// or no entry for it. A missing entry is unknown, never "sync off".
    case removed
    /// The lines of the file that wait for approval, with Allow in place of the editors.
    case pending([String])
    /// The file cannot be read: its error, and no editor.
    case unreadable(String)
    /// No `wietty.json`: Enable config sync.
    case syncOff
    /// The editors, with the workspace's rows for whether an agent row has a session.
    case editors(WorkspaceConfigState, rows: [TerminalRow])

    /// In this order: no workspace or no entry is `removed`, pending lines are
    /// `pending`, an error is `unreadable`, sync off is `syncOff`, else the editors.
    static func resolve(workspace: Workspace?, entry: WorkspaceConfigState?) -> WorkspaceSettingsContent {
        guard let workspace, let entry else { return .removed }
        if !entry.pending.isEmpty { return .pending(entry.pending) }
        if let error = entry.error { return .unreadable(error) }
        if !entry.sync { return .syncOff }
        return .editors(entry, rows: workspace.terminals)
    }
}

/// The page's requests on its section's store, each through the section's
/// `SectionRequests`, so a refusal is the section's banner with the server's words and a
/// `not-found` (the state already shows the change) says nothing.
///
/// An edit the editor has to know the outcome of, to close its form or keep it, is
/// awaited (`perform`) and answers true when the server agreed, and so is a drag's move,
/// whose own order is drawn until the answer. Remove, Enable config sync and Allow are
/// started: the state that follows draws the change.
/// Nothing is changed ahead of the answer.
///
/// The same requests for a section of this Mac and of another: the page is one page.
@MainActor
struct ConfigEdits {
    /// Adds a process, test or check named `name`, or replaces the one named `replacing`.
    let setItem: @MainActor (_ name: String, _ replacing: String?, _ value: ConfigItemValue) async -> Bool
    let removeItem: (JobKind, String) -> Void
    let addRow: @MainActor (ConfigRowKind, _ slot: String, _ type: String?, _ prefix: String?, _ fixedNaming: Bool?) async -> Bool
    /// A field passed as nil is not sent and keeps its value on the server; an empty
    /// string clears it. The page sends what the person sees.
    let updateRow: @MainActor (UUID, _ slot: String, _ type: String?, _ prefix: String?, _ fixedNaming: Bool?) async -> Bool
    let removeRow: (UUID) -> Void
    /// `to` is the row's index among the rows of its kind after the move
    /// (`ConfigDraft.drop`). Awaited, so a drag's own order is kept until the answer,
    /// by which time the state the move produced has arrived.
    let moveRow: @MainActor (UUID, _ to: Int) async -> Bool
    let setShellInit: @MainActor ([String]) async -> Bool
    let enableSync: () -> Void
    /// Approves exactly the lines handed in: the ones the page shows.
    let approve: ([String]) -> Void

    /// - Parameter reports: whether a failure is still this section's to show: false
    ///   for a store that an edited connection has replaced since (`SectionRequests.run`).
    static func make(store: WorkspaceStore, requests: SectionRequests, workspace: UUID,
                     reports: @escaping @MainActor () -> Bool = { true }) -> ConfigEdits {
        @MainActor func awaited(_ request: @escaping @MainActor () async throws -> Void) async -> Bool {
            await requests.perform(reports: reports, request)
        }
        @MainActor func started(_ request: @escaping @MainActor () async throws -> Void) {
            requests.run(reports: reports, request)
        }
        return ConfigEdits(
            setItem: { name, replacing, value in
                await awaited { try await store.setConfigItem(in: workspace, name: name, replacing: replacing, value: value) }
            },
            removeItem: { kind, name in
                started { try await store.removeConfigItem(JobRef(workspace: workspace, kind: kind, name: name)) }
            },
            addRow: { kind, slot, type, prefix, fixedNaming in
                await awaited {
                    try await store.addConfigRow(in: workspace, kind: kind, slot: slot, type: type, prefix: prefix,
                                                 fixedNaming: fixedNaming)
                }
            },
            updateRow: { row, slot, type, prefix, fixedNaming in
                await awaited {
                    try await store.updateConfigRow(row, in: workspace, slot: slot, type: type, prefix: prefix,
                                                    fixedNaming: fixedNaming)
                }
            },
            removeRow: { row in started { try await store.removeConfigRow(row, in: workspace) } },
            moveRow: { row, to in await awaited { try await store.moveConfigRow(row, in: workspace, to: to) } },
            setShellInit: { lines in await awaited { try await store.setShellInit(lines, in: workspace) } },
            // The page shows its own `pending` state, so Enable config sync asks nothing here.
            enableSync: {
                Task { await ConfigActions.enableSync(workspace, on: store, requests: requests, reports: reports) }
            },
            approve: { lines in
                Task { await ConfigApproval.allow(lines, of: workspace, on: store, requests: requests, reports: reports) }
            })
    }
}

/// How an editor's draft meets the state that arrives, and the index a drag sends.
enum ConfigDraft {
    /// `config.row.move`'s `to` for a drag dropped in the order `dropped`, against the
    /// rows of its kind as the state has them now (`state`), or nil when nothing moves.
    ///
    /// The row goes right behind the row it was dropped behind (the nearest one before
    /// it in `dropped` that the state still has), or first when it was dropped first. So a
    /// state that arrived during the drag, with a row added or removed by another client,
    /// does not shift where it lands, and a drag that came back to where it started, or a
    /// row the state already has there, sends nothing. A row the state no longer has is
    /// nothing to move.
    static func drop(_ row: UUID, dropped: [UUID], state: [UUID]) -> Int? {
        guard let from = state.firstIndex(of: row), let at = dropped.firstIndex(of: row) else { return nil }
        let rest = state.filter { $0 != row }
        let before = dropped[..<at].reversed().first { rest.contains($0) }
        let to = before.flatMap { rest.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        return to == from ? nil : to
    }

    /// A draft that was not edited follows the state; an edited one is kept.
    static func next<Value: Equatable>(draft: Value, shown: Value, arrived: Value) -> Value {
        draft == shown ? arrived : draft
    }

    /// `config.row.move`'s `to` for a SwiftUI move of one row (`Array.move`'s offsets),
    /// or nil when nothing moves: no row, more than one, or a row dropped on its own place.
    static func move(from offsets: IndexSet, toOffset offset: Int) -> (from: Int, to: Int)? {
        guard offsets.count == 1, let from = offsets.first else { return nil }
        let to = offset > from ? offset - 1 : offset
        return to == from ? nil : (from, to)
    }
}
