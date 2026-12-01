import Foundation
import Observation
import WiettyShared

/// Follows every connection's `WorkspaceStore`, and says when one's `workspaces`
/// changed, when a store was first seen, and when one went.
///
/// By observation and not from a view, and that is a correctness requirement rather
/// than a preference: the sidebar is a `LazyVStack`, so a section scrolled out of view
/// is not built, and a view that never runs would never notice a bell or a restarted
/// row. Both have to work while nobody is looking.
///
/// **When it tells.** Observation announces a change before it is made, so the watch
/// reads again one main actor turn later. Several changes within one turn are then
/// one reading, of the last of them: whoever listens is told where a store stands,
/// not every state it passed through. A store whose list reads the same as the last
/// time is not told of again.
@MainActor
final class WorkspaceStoresWatch {
    /// The stores to follow, by connection. Read inside the observation, so it has to
    /// read an `@Observable`: `WorkspaceStoresController.stores` in the app.
    private let stores: @MainActor () -> [UUID: WorkspaceStore]
    /// Called with a connection and what its store holds. `first` is true for the
    /// reading that found the store, which is what it held then and no news: a store
    /// just made holds nothing, also the one that replaces an edited connection's.
    private let onWorkspaces: (_ connection: UUID, _ workspaces: [Workspace], _ first: Bool) -> Void
    /// Called when a connection's store is no longer followed: the connection was
    /// removed, or it was edited and the controller put a new store under its id,
    /// which is then found as a first one.
    private let onGone: (UUID) -> Void
    private var seen: [UUID: (store: WorkspaceStore, workspaces: [Workspace])] = [:]
    private var started = false
    /// Counts the readings, so that only the last one's observation reads again.
    private var reading = 0

    init(stores: @escaping @MainActor () -> [UUID: WorkspaceStore],
         onWorkspaces: @escaping (UUID, [Workspace], Bool) -> Void,
         onGone: @escaping (UUID) -> Void = { _ in }) {
        self.stores = stores
        self.onWorkspaces = onWorkspaces
        self.onGone = onGone
    }

    /// Starts following, and keeps following as connections are added and removed.
    ///
    /// Idempotent: called from `ContentView.task`, which can run again for the same
    /// window, and following twice would double every notification.
    func start() {
        guard !started else { return }
        started = true
        read()
    }

    /// Reads every store now and tells of what is different from the last reading.
    /// Also what the observation calls, a turn after a change was announced. Not
    /// private, so a test can read at a moment it chooses.
    func read() {
        reading += 1
        let reading = reading
        let current = withObservationTracking {
            stores().mapValues { (store: $0, workspaces: $0.workspaces) }
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.reading == reading else { return }
                self.read()
            }
        }
        for id in seen.keys where current[id] == nil {
            seen[id] = nil
            onGone(id)
        }
        // In the order of the ids, so two connections that changed in one turn are
        // told of in the same order every time.
        for (id, now) in current.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            if let before = seen[id], before.store === now.store {
                guard before.workspaces != now.workspaces else { continue }
                seen[id] = now
                onWorkspaces(id, now.workspaces, false)
            } else {
                if seen[id] != nil { onGone(id) }
                seen[id] = now
                onWorkspaces(id, now.workspaces, true)
            }
        }
    }
}

/// Watches every connected Mac's states for bells.
///
/// Holds no bell logic of its own. `RemoteBellWatcher` decides what changed, and the
/// caller decides what to do about it. `WorkspaceStoresWatch` says why this is not a
/// view's job.
@MainActor
final class RemoteBellObserver {
    private var watcher = RemoteBellWatcher()
    private var watch: WorkspaceStoresWatch?
    private let onDiff: (UUID, RemoteBellDiff) -> Void

    /// - Parameter onDiff: called with the connection and what changed, and never
    ///   with an empty diff, so a caller cannot be woken for nothing.
    init(onDiff: @escaping (UUID, RemoteBellDiff) -> Void) {
        self.onDiff = onDiff
    }

    /// Starts watching, and keeps watching as connections are added and removed.
    /// Idempotent, as `WorkspaceStoresWatch.start` is.
    ///
    /// - Parameter stores: the stores by connection, read from an `@Observable`.
    func start(stores: @escaping @MainActor () -> [UUID: WorkspaceStore]) {
        guard watch == nil else { return }
        let watch = WorkspaceStoresWatch(
            stores: stores,
            onWorkspaces: { [weak self] connection, workspaces, first in
                // Not the value the store holds when it is first seen. A store just
                // made holds no state, and adopting that nothing as the first state
                // would make the real first one announce every agent that has been
                // waiting for an hour.
                guard !first else { return }
                self?.apply(connection: connection, workspaces: workspaces)
            },
            // A connection that went, or one that was edited and may now be another
            // Mac altogether. What was known of it is forgotten, so one removed and
            // added again is silent rather than announcing its backlog.
            onGone: { [weak self] connection in self?.watcher.forget(connection: connection) })
        self.watch = watch
        watch.start()
    }

    /// Reads the stores now. For a test, which cannot wait for a turn by an ordering.
    func read() {
        watch?.read()
    }

    private func apply(connection: UUID, workspaces: [Workspace]) {
        let diff = watcher.diff(connection: connection,
                                flagged: RemoteBellWatcher.flagged(in: workspaces))
        guard !diff.isEmpty else { return }
        onDiff(connection, diff)
    }
}
