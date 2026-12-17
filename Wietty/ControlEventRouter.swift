import Foundation
import os
import WiettyShared

/// Reads the events of every section's store, one reader per store, and turns them into
/// notifications, withdrawals and, for this Mac's store, a selection.
///
/// **One path.** A bell, a message a program sent (`OSC 9`, `OSC 777`) and a program
/// status worth coming back for arrive the same way from this Mac and from another:
/// as an `event` of the control channel (`docs/remote-access.md`, "The control
/// channel"). So does the withdrawal of a banner whose row has been visited, and the
/// one request that may move this window's pane, `show_terminal`, which the serving
/// core raises for MCP only and sends on its Unix socket only.
///
/// **When it is decided.** An event is handled when it is read, a main actor turn or
/// more after the core raised it. Whether a banner is posted (`BellAlert`) is asked
/// then, of the window as it is then. The state an event is about was sent before it,
/// so the store already holds its row when the event is read.
///
/// **Who reads.** A store's `events` has one reader. `follow` starts it once per store
/// object, and `keep` ends the readers of connections whose store went or was
/// replaced (an edited connection gets a new store under the same id). A store that
/// is deinitialized finishes its stream, and its reader ends with it.
@MainActor
final class ControlEventRouter {
    /// What a decision needs of the window, read when an event is handled.
    struct Context {
        var appIsFrontmost: @MainActor () -> Bool
        var selection: @MainActor () -> PaneSelection
        var sound: @MainActor () -> BellSound
        var connectionName: @MainActor (UUID) -> String?
        /// Puts a row of this Mac in the pane: `PaneRouter.show(_:local:)`.
        var showLocal: @MainActor (RowAddress) -> Void
    }

    private struct Reader {
        weak var store: WorkspaceStore?
        let source: SectionSource
        let task: Task<Void, Never>
    }

    private static let log = Logger(subsystem: "eu.kloosterman.wietty", category: "control-events")

    private let bells: BellNotifier
    private let context: Context
    private var readers: [ObjectIdentifier: Reader] = [:]

    init(bells: BellNotifier, context: Context) {
        self.bells = bells
        self.context = context
    }

    /// Ends every reader, so a router that is let go of leaves none behind to take a
    /// live store's events from the router that follows it.
    deinit {
        for reader in readers.values { reader.task.cancel() }
    }

    /// Starts one reader for this store object; a second call for the same object does nothing.
    func follow(_ store: WorkspaceStore, as source: SectionSource) {
        let key = ObjectIdentifier(store)
        if let reader = readers[key] {
            // The same object still. An identifier is only unique while its object
            // lives, so an entry whose store is gone is one to replace.
            if reader.store === store { return }
            reader.task.cancel()
        }
        let events = store.events
        let task = Task { @MainActor [weak self, weak store] in
            for await event in events {
                guard let self, let store else { return }
                self.handle(event, from: source, workspaces: store.workspaces)
            }
        }
        readers[key] = Reader(store: store, source: source, task: task)
    }

    /// Ends the readers of connections whose store is gone or was replaced.
    func keep(_ stores: [UUID: WorkspaceStore]) {
        for (key, reader) in readers {
            guard case let .connection(id) = reader.source else { continue }
            if let store = reader.store, stores[id] === store { continue }
            reader.task.cancel()
            readers[key] = nil
        }
    }

    /// The reader of a store, or nil when none reads it. For the tests.
    func reader(of store: WorkspaceStore) -> Task<Void, Never>? {
        guard let reader = readers[ObjectIdentifier(store)], reader.store === store else { return nil }
        return reader.task
    }

    /// What one event does. Internal for the tests.
    func handle(_ event: ControlEvent, from source: SectionSource, workspaces: [Workspace]) {
        let row = RowAddress(source: source, terminal: event.terminal)
        switch event {
        case .bell, .notification, .programStatus:
            guard BellAlert.shouldPost(appIsFrontmost: context.appIsFrontmost(),
                                       terminalIsOnScreen: context.selection().selects(row)) else { return }
            let name: String?
            if case let .connection(id) = source { name = context.connectionName(id) } else { name = nil }
            guard let notification = BellNotification.forEvent(event, from: source, workspaces: workspaces,
                                                               connectionName: name,
                                                               sound: context.sound()) else { return }
            let bells = bells
            Task { await bells.post(notification) }
        case .attentionCleared:
            // Visiting a row takes its banner back, so Notification Center does not
            // keep bells that have been dealt with.
            bells.withdraw([BellTarget(row)])
        case .showTerminal:
            guard source == .local else {
                // The server sends it on its Unix socket only, so no client but MCP
                // moves a pane. One that came from another Mac moves nothing.
                Self.log.error("show_terminal from another Mac ignored")
                return
            }
            context.showLocal(row)
        }
    }
}
