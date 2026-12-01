import Foundation
import WiettyShared

/// A row of another Mac that is asking for attention, with what a notification needs
/// to say about it.
///
/// By the row's id, as its notification is addressed (`BellTarget.remote`). A row that
/// is restarted while it asks keeps asking as the same row, and is not announced again
/// for its new session.
struct RemoteRinger: Equatable {
    let terminal: UUID
    let label: String
    let workspace: String
}

/// What changed about one connection's bells since the last snapshot.
struct RemoteBellDiff: Equatable {
    /// Rows whose flag just turned on, in snapshot order.
    var ringing: [RemoteRinger] = []
    /// Ids of rows whose flag just turned off, or that left, whose notifications can
    /// be withdrawn.
    var cleared: Set<UUID> = []

    var isEmpty: Bool { ringing.isEmpty && cleared.isEmpty }
}

/// Turns a stream of whole states into bell events.
///
/// A local bell arrives as an event, so it happens once by construction. A remote
/// one does not: the control channel sends the complete workspace list on every
/// change (see `docs/remote-access.md`), so "a bell rang" is only visible as a
/// `needs_attention` flag that was off in the previous state and is on in this
/// one. This keeps the previous answer per connection so that difference can be
/// taken.
///
/// Two rules matter more than the diff itself:
///
/// The first snapshot from a connection is adopted in silence. Connecting to a Mac
/// whose agent has been waiting for an hour must not announce it as something that
/// just happened, and on app launch every connection delivers such a snapshot at
/// once.
///
/// What is known survives a drop. `WorkspaceStore` keeps its last state
/// when a connection drops and replaces it on reconnect, so treating a reconnect as
/// a first snapshot would re announce every waiting agent on every network blip,
/// while forgetting nothing means a bell that rang while the link was down is still
/// reported once the link is back. Both are what keeping the set gives.
struct RemoteBellWatcher {
    /// The flagged row ids per connection, as of the last snapshot seen. Absent
    /// means no snapshot has been seen yet, which is not the same as an empty set.
    private var known: [UUID: Set<UUID>] = [:]

    mutating func diff(connection: UUID, flagged: [RemoteRinger]) -> RemoteBellDiff {
        let ids = Set(flagged.map(\.terminal))
        defer { known[connection] = ids }
        guard let before = known[connection] else { return RemoteBellDiff() }
        return RemoteBellDiff(ringing: flagged.filter { !before.contains($0.terminal) },
                              cleared: before.subtracting(ids))
    }

    /// Forgets a connection, so one removed and added again starts silent rather
    /// than reporting its whole backlog as new bells.
    mutating func forget(connection: UUID) {
        known.removeValue(forKey: connection)
    }

    /// The rows a state says are asking for attention.
    static func flagged(in workspaces: [Workspace]) -> [RemoteRinger] {
        workspaces.flatMap { workspace in
            workspace.terminals.filter(\.needsAttention).map {
                RemoteRinger(terminal: $0.id, label: $0.label, workspace: workspace.name)
            }
        }
    }
}
