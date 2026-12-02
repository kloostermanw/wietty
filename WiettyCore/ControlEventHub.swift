import Foundation
import os
import WiettyShared

package extension ControlLog {
    static let events = Logger(subsystem: "eu.kloosterman.wietty", category: "control")
}

/// The store's events as the channel's, encoded once and handed to every session that
/// subscribed, synchronously, in the order the store raised them.
///
/// One per server, shared by every `ControlSession` of both transports, as the
/// `ControlStateSource` is for state: nobody else owns the set of sessions, so the hub
/// is that set.
///
/// **Synchronous, on purpose.** The store raises an event from inside the mutation it
/// follows (`StoreEventSink`), and the hub hands it on in that same call. The source
/// marks its encoding stale inside Observation's `onChange`, which runs before the
/// mutation, so a session that asks the source for its parts while it is handed the
/// event encodes the state the event follows and can write it first. A hop to another
/// turn would lose nothing of that, but it would let a later change slip between the
/// state and its event for no gain.
///
/// **What goes where.** Every event goes to every subscriber, except `show_terminal`,
/// which goes only to one that asked for it: a session of `LocalControlServer`, whose
/// client is this Mac's own window. MCP is its only source (spec section 5), so no
/// other client ever moves a pane.
///
/// **Size.** An event whose message is above `ControlProtocol.maxMessageSize` is not
/// sent, with a fault log: a notification's title and body are the program's, and the
/// reader on the other side would refuse the message.
///
/// **Ownership.** The hub holds the store weakly and the store's sink holds the hub's
/// handler, which holds the hub weakly, so neither keeps the other. The hub keeps the
/// id its handler was registered under and cancels it when it goes (`stop()`, and the
/// isolated `deinit` that calls it), so a hub that is gone leaves nothing in the sink.
@MainActor
package final class ControlEventHub {
    private struct Subscriber {
        var id: UUID
        var showTerminal: Bool
        var deliver: @MainActor (ControlMessage) -> Void
    }

    private weak var store: ProjectStore?
    /// The sink's id for this hub's handler, until `stop()` cancels it.
    private var sinkSubscription: UUID?
    private let maxMessageSize: Int
    /// Ordered, so subscribers are handed an event in the order they subscribed.
    private var subscribers: [Subscriber] = []

    /// How many are subscribed: one per session that is past its `hello` and not
    /// over. For tests and logs.
    package var subscriberCount: Int { subscribers.count }

    /// Subscribes to `store.events`, holding the store weakly.
    ///
    /// - Parameter maxMessageSize: the most bytes an event's message may have. A test
    ///   may pass a small one.
    package init(store: ProjectStore, maxMessageSize: Int = ControlProtocol.maxMessageSize) {
        self.store = store
        self.maxMessageSize = maxMessageSize
        sinkSubscription = store.events.subscribe { [weak self] event in self?.publish(event) }
    }

    /// Cancels the hub's handler in the store's sink and drops every subscriber, so
    /// nothing is delivered afterwards. Idempotent.
    package func stop() {
        if let id = sinkSubscription { store?.events.cancel(id) }
        sinkSubscription = nil
        subscribers.removeAll()
    }

    /// A hub that is let go cancels its handler, which is main actor state.
    isolated deinit {
        stop()
    }

    /// `showTerminal`: whether this subscriber gets `show_terminal` (local socket only).
    package func subscribe(showTerminal: Bool,
                           _ deliver: @escaping @MainActor (ControlMessage) -> Void) -> UUID {
        let id = UUID()
        subscribers.append(Subscriber(id: id, showTerminal: showTerminal, deliver: deliver))
        return id
    }

    package func unsubscribe(_ id: UUID) {
        subscribers.removeAll { $0.id == id }
    }

    /// What one store event is on the wire, in sending order. Internal for the tests.
    ///
    /// Every event names its row by the row's id. What rings and what is dropped
    /// (`NotificationSource`, the 2 second banner rate) was decided by the store
    /// before it raised the event, so this only translates.
    package static func events(for event: StoreEvent, in store: ProjectStore) -> [ControlEvent] {
        switch event {
        case let .bell(_, ref):
            return [.bell(terminal: ref.id)]
        case let .notification(_, ref, title, body):
            return [.notification(terminal: ref.id, title: title, body: body)]
        case let .programStatus(_, ref, record):
            return [.programStatus(terminal: ref.id, status: ControlStateEncoder.status(record))]
        case let .attentionCleared(ids):
            // A set has no order. Sorted, so two connections, and two runs, see the same.
            return ids.sorted { $0.uuidString < $1.uuidString }.map { .attentionCleared(terminal: $0) }
        case let .showTerminal(sessionId):
            // The store raises it once the row holds the session, so a row has it. One
            // that does not (closed in the meantime) has nothing to show.
            guard let (_, ref) = store.terminal(paneId: sessionId) else {
                ControlLog.events.info("a request to show a session no row has was dropped")
                return []
            }
            return [.showTerminal(terminal: ref.id)]
        }
    }

    // MARK: - Delivery

    private func publish(_ event: StoreEvent) {
        guard let store, !subscribers.isEmpty else { return }
        for controlEvent in Self.events(for: event, in: store) {
            guard let message = encode(controlEvent) else { continue }
            let local = controlEvent.name == ControlEventName.showTerminal
            // A snapshot: a subscriber that ends another session while being handed
            // this changes who hears the next event, not this one. A session that is
            // over ignores what it is handed.
            for subscriber in subscribers where !local || subscriber.showTerminal {
                subscriber.deliver(message)
            }
        }
    }

    private func encode(_ event: ControlEvent) -> ControlMessage? {
        let message: ControlMessage
        do {
            message = try event.message()
        } catch {
            // The error's type and not its description, which may quote the value.
            ControlLog.events.fault("""
                event \(event.name, privacy: .public) could not be encoded \
                (\(String(describing: type(of: error)), privacy: .public)) and is not sent
                """)
            return nil
        }
        let size = ControlCodec.text(for: message).utf8.count
        guard size <= maxMessageSize else {
            ControlLog.events.fault("""
                event \(event.name, privacy: .public) is \(size, privacy: .public) bytes, over the \
                \(self.maxMessageSize, privacy: .public) a message may have, and is not sent
                """)
            return nil
        }
        return message
    }
}
