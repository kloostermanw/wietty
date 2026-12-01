import Foundation
import WiettyShared

/// Hands every connected Mac's rows to whoever follows them, at each state its store
/// is sent.
///
/// Through a `WorkspaceStoresWatch` rather than from a view, for the reason
/// `RemoteBellObserver` is: a remote section scrolled out of view is not built, and
/// the pane's selection has to follow a restarted row whether or not its section is
/// on screen.
///
/// Holds no rule of its own. `PaneRouter.remoteRowsChanged` decides what a state
/// means for the selection.
@MainActor
final class RemoteRowsObserver {
    private var watch: WorkspaceStoresWatch?
    private let onRows: (UUID, [RemoteRow]) -> Void

    /// - Parameter onRows: called with a connection and its rows: once with what a
    ///   store holds when it is first seen (nothing, for a store just made, also the
    ///   one that replaces an edited connection's), then whenever they are different
    ///   a main actor turn after a state.
    init(onRows: @escaping (UUID, [RemoteRow]) -> Void) {
        self.onRows = onRows
    }

    /// Starts watching, and keeps watching as connections are added and removed.
    /// Idempotent, as `WorkspaceStoresWatch.start` is.
    ///
    /// - Parameter stores: the stores by connection, read from an `@Observable`.
    func start(stores: @escaping @MainActor () -> [UUID: WorkspaceStore]) {
        guard watch == nil else { return }
        let onRows = onRows
        let watch = WorkspaceStoresWatch(stores: stores, onWorkspaces: { connection, workspaces, _ in
            onRows(connection, RemoteRow.rows(in: workspaces))
        })
        self.watch = watch
        watch.start()
    }

    /// Reads the stores now. For a test, which cannot wait for a turn by an ordering.
    func read() {
        watch?.read()
    }
}
