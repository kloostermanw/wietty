import Foundation
import os
import WiettyShared

package extension ControlLog {
    static let session = Logger(subsystem: "eu.kloosterman.wietty", category: "control")
}

/// One client's side of the channel on the server, whatever the transport.
///
/// A transport makes one per connection, hands it what the client sent
/// (`receive`, `receiveUnparsed`), says when its write queue has drained
/// (`writable`) and says when the connection is over (`end`). The session hands the
/// transport messages to send (`write`) and, in three cases, asks it to drop the
/// connection (`close`). It knows no socket and times nothing: the rule that a
/// write with no progress for five seconds ends a connection is the transport's.
///
/// **Handshake.** The first message has to be `hello`, and it is answered with
/// `hello` and this server's version. With the client's version equal, every state
/// part follows and the session subscribes to the source. With another version the
/// answer is the last thing written and `close` is called. Anything else first (a
/// request, a message that could not be read) calls `close` with no answer.
///
/// **State.** Per part the session keeps the bytes it last handed to `write`, and
/// it sends a part whose bytes in the source differ from those. A part the source
/// does not offer (too large, or not encodable) is not sent and what was last sent
/// stays the baseline, so the client keeps what it has.
///
/// **A `log_end` that only moves is sent at most four times a second.** A `jobs` part
/// that differs from the one this connection was last sent only in rows' `log_end`
/// (the source's `jobsShapeVersion` has not moved since) is held until
/// `logEndInterval` (250 ms) after this connection's last `jobs` message, and then the
/// part as it is by then is written. Nothing is copied: when the time is up the
/// session asks the source again. Any other change of the part (a state, an exit
/// code, a row added or removed, a check's result) is written at once, as every other
/// part is, and carries the current `log_end` values. A held part is not state that
/// waits: it holds back no response, event or `log` round, so a `log` message may
/// arrive ahead of the `log_end` that counts its lines. A session that ends drops a
/// held part unsent. Each connection holds on its own.
///
/// **A client that reads slowly.** After the session has written a state message,
/// state is *in flight* until the transport calls `writable()`, and no further
/// state message is written until then. That is one flag for the connection and
/// not one per part, because `writable()` names no part: the transport says its
/// queue is empty, which is true of every part at once. While state is in flight a
/// change writes nothing. The value that waits is not copied into the session at
/// all: on `writable()` the session asks the source, which holds the one current
/// encoding for every session, and writes the parts that differ from what this
/// connection was last sent. So a newer value replaces an older one that waited by
/// construction, and a value that went back to what the client has is not sent.
/// Nothing waits here, and as long as the transport keeps the contract of
/// `writable()` below, the most state a connection has outstanding is one message
/// per part in the transport's queue.
///
/// **The contract of `writable()`.** The transport calls `writable()` on the main
/// actor only when every message handed to `write` so far has left its queue, and
/// once after each such moment. The session cannot check this and relies on it. A
/// writer that tells of "drained" by a hop to the main actor can break it without
/// meaning to: it drains `hello`, posts its hop, and the hop lands after the first
/// state was handed to `write`, so the flag is cleared with that state still
/// queued. Each such early call admits one more round of state behind what is
/// queued (order is kept, the bound is not). A transport meets the contract by
/// counting the messages in `write`, on the main actor, having the writer's hop
/// carry the count it has written through, and calling `writable()` only when the
/// two are equal. A transport that never calls it sends no state after the first
/// and leaves a response held for good.
///
/// **A response follows the state its action produced.** After a handler returns
/// the session writes the parts that changed and then the response. When state is
/// in flight and a part has changed, it does not write that part past the flag:
/// it holds the response until `writable()`, which then writes the parts and the
/// response behind them in one go. Requests are handled one at a time, so at most
/// one response is held, and the request behind it waits. A response whose action
/// changed nothing this connection has not been sent already is written at once,
/// in flight or not.
///
/// **Events.** A session made with an event hub subscribes to it when it subscribes
/// to the source, after `hello`, and unsubscribes when it is over, so a client gets
/// no event before its first state and none of the past. An event follows the state
/// it follows by the rule a response does: with nothing waiting in the session and no
/// changed state held back by the flag, the session writes the parts that changed and
/// then the event, in the turn the store raised it. The source marks itself stale
/// before the store's mutation, so those parts carry the change the event is about (a
/// bell's `needs_attention`). Otherwise the event waits, in one queue with a held
/// response and in the order they came, and `writable()` writes the parts and then
/// that queue. A response that comes while an event waits waits behind it, also one
/// whose action changed nothing. `show_terminal` reaches a session made with
/// `local` only, which is a session of `LocalControlServer`. That session alone is also
/// sent the `settings` and `notices` parts: the source offers them like any part and this
/// session decides not to write them when it is not local.
///
/// **At most 256 events per connection.** At most `maxWaitingEvents` wait in the
/// session, and as many handed to the transport since its last `writable()` count
/// too: once that many were written, the next one waits. One more than may wait drops
/// the oldest waiting event, with a log line; the state stays complete, so a client
/// that missed a bell still sees `needs_attention`. Events are never coalesced, and a
/// response is never dropped. The transport's own bound and its five second rule are
/// unchanged.
///
/// **Requests one at a time, in arrival order.** `receive` may be called again
/// before an earlier call has returned, so the session queues. At most
/// `maxWaitingRequests` (64) are queued, the one being handled not counted: with a
/// handler running that is 64 behind it, and a burst that arrives within one turn
/// on an idle session, before any is taken up, closes at its 65th. One more calls `close`
/// instead of being answered `failed`: the bound has to hold against a client that
/// sends and does not read, and for that client an answer is only one more message
/// in the transport's queue. A client whose connection is closed sees every
/// request it had out fail as a lost connection, which it has to handle anyway.
///
/// **Logs.** The session answers `log.subscribe` and `log.unsubscribe` itself,
/// because a subscription belongs to one connection and the dispatcher knows none;
/// every other method goes to the dispatcher. Its `LogSubscriptions` says what each
/// subscription is to be sent next. A round of `log` messages, at most one per
/// subscription, is written only when the session is live, no round is in flight and
/// nothing waits that it may not pass (the outbox is empty, and no changed state is
/// held back by state in flight; a `jobs` part held for its `log_end` alone is not
/// such state), and writing it puts logs in flight until `writable()`, which
/// writes the state and the outbox first and then the next round. So at most one `log`
/// message per subscription is in the transport's queue, a burst or a long history goes
/// out in as many rounds as it takes, and state is never held behind more than one
/// round. A round is tried after a response is written (so a subscription's history
/// follows its response), when a watched log changed, when the source tells of a change
/// (a removed definition makes a subscription `gone`, after the `jobs` part that shows
/// it), and in `writable()`. A round writes the parts that changed before its logs. A
/// connection that never subscribes is sent no `log` message, so a 2.2.0 client never
/// meets one.
///
/// **Sizes.** The session checks no size of what it sends: the source offers no
/// part whose message is over the limit, the hub hands over no such event, a
/// response is a few hundred bytes, and a `log` message is kept under
/// `ControlProtocol.maxLogMessageSize` by `LogSubscriptions`.
/// What arrives is sized by the transport, which hands a message that is too
/// large to `receiveUnparsed`.
///
/// **Two things a transport has to do itself.** A read loop that awaits `receive`
/// is parked there until the request is answered, and sees no end of the
/// connection meanwhile: the transport detects the end independently of that loop
/// and calls `end()`, which lets the parked call return. And after the session
/// calls `close`, the transport sends what was already handed to `write` (the
/// `hello` that answers another version) before it drops the connection.
///
/// **Ownership.** The session holds the two closures until it is over and drops
/// them then, so a transport whose closures hold the connection that holds the
/// session has no cycle left after `end()`. The source and the hub hold the session weakly.
/// A transport calls `end()` for every session it made: without it the source
/// keeps an entry for a session that is gone, and a caller of `receive` that was
/// waiting is never resumed.
@MainActor
package final class ControlSession {
    /// How many requests may be queued, the one being handled not counted.
    package static let maxWaitingRequests = 64
    /// How many events may wait in the session, and how many may be handed to the
    /// transport between two calls of `writable()`.
    package static let maxWaitingEvents = 256
    /// The least time between two `jobs` messages of a connection when the second one
    /// differs from the first only in `log_end`.
    package static let logEndInterval: Duration = .milliseconds(250)
    /// Runs `work` on the main actor once, `delay` from now.
    package typealias Scheduler = @MainActor (_ delay: Duration, _ work: @escaping @MainActor () -> Void) -> Void
    package static let systemScheduler: Scheduler = { delay, work in
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            work()
        }
    }

    private enum Phase {
        case awaitingHello, live, over
    }

    private struct Work {
        enum Kind {
            case request(method: String, params: Data)
            /// A message with an id that could not be read: answered `invalid`.
            case unparsed
        }

        var id: Int
        var kind: Kind
        /// The key of the `receive` call that waits for this, when one does.
        var caller: Int?
    }

    /// What waits for `writable()`, in arrival order.
    private enum Outgoing {
        /// A response, and the handler's caller waiting for it to be written.
        case response(ControlMessage, written: CheckedContinuation<Void, Never>)
        case event(ControlMessage)

        var isEvent: Bool {
            if case .event = self { return true }
            return false
        }
    }

    private let dispatcher: ControlDispatcher
    private let source: ControlStateSource
    private let events: ControlEventHub?
    private let local: Bool
    private let logEndInterval: Duration
    private let now: @MainActor () -> ContinuousClock.Instant
    private let schedule: Scheduler
    private var write: (@MainActor (ControlMessage) -> Void)?
    private var close: (@MainActor () -> Void)?

    private var phase = Phase.awaitingHello
    private var subscription: UUID?
    private var eventSubscription: UUID?
    /// Per part, the bytes last handed to `write`.
    private var written: [String: Data] = [:]
    /// A state message was written and the transport has not said `writable()` since.
    private var stateInFlight = false
    /// When the last `jobs` message was written, and the source's `jobsShapeVersion`
    /// of the part it carried.
    private var lastJobsWrite: (at: ContinuousClock.Instant, shape: Int)?
    /// A wake for a held `jobs` part is scheduled.
    private var jobsWakeScheduled = false
    private var waiting: [Work] = []
    private var draining = false
    /// Responses and events that wait for `writable()`. At most one response.
    private var outbox: [Outgoing] = []
    /// Events handed to `write` since the last `writable()`.
    private var eventsInTransport = 0
    /// Events dropped on this connection, for the log.
    private var droppedEvents = 0
    private var callers: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextCaller = 0
    private lazy var logs = LogSubscriptions(resolve: { [dispatcher] in dispatcher.job($0) },
                                             changed: { [weak self] in self?.writeLogs() })
    /// A round of `log` messages was written and the transport has not said `writable()` since.
    private var logsInFlight = false
    /// What is left of the round being written. Taken off before each write, so a
    /// `writable()` from inside `write` carries the round on in its order.
    private var logRound: [LogChunk] = []

    /// How many requests are queued, the one being handled not counted. For tests and logs.
    package var waitingRequests: Int { waiting.count }
    /// Whether a response waits for `writable()`. For tests and logs.
    package var holdsResponse: Bool { outbox.contains { !$0.isEvent } }
    /// How many events wait for `writable()`. For tests and logs.
    package var waitingEvents: Int { outbox.filter(\.isEvent).count }
    /// How many log subscriptions this connection has. For tests and logs.
    package var logSubscriptions: Int { logs.count }

    /// `write` hands one message to the transport, in order. It must not block the main actor.
    ///
    /// - Parameter events: where the store's events come from, or nil for a session
    ///   that is sent none.
    /// - Parameter local: whether this is a session of the local socket. Only such a
    ///   session is sent `show_terminal` and the `settings` and `notices` parts.
    /// - Parameters logEndInterval, now, schedule: how long a `jobs` part that only
    ///   moved its `log_end` is held, and the clock and the timer that hold it. A test
    ///   passes its own, or a zero interval for no hold.
    package init(dispatcher: ControlDispatcher, source: ControlStateSource,
                 events: ControlEventHub? = nil, local: Bool = false,
                 logEndInterval: Duration = ControlSession.logEndInterval,
                 now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
                 schedule: @escaping Scheduler = ControlSession.systemScheduler,
                 write: @escaping @MainActor (ControlMessage) -> Void,
                 close: @escaping @MainActor () -> Void) {
        self.dispatcher = dispatcher
        self.source = source
        self.events = events
        self.local = local
        self.logEndInterval = logEndInterval
        self.now = now
        self.schedule = schedule
        self.write = write
        self.close = close
    }

    /// One message of the client. For a request it returns when the response has
    /// been written or the session is over, so a transport that awaits it reads no
    /// faster than the session answers. A transport that does not await it is
    /// served in the order of its calls all the same.
    package func receive(_ message: ControlMessage) async {
        switch phase {
        case .over:
            return
        case .awaitingHello:
            guard case let .hello(version) = message else {
                ControlLog.session.error("the first message was not hello, closing")
                closeConnection()
                return
            }
            write?(.hello(protocolVersion: ControlProtocol.version))
            guard version == ControlProtocol.version else {
                ControlLog.session.error("""
                    a client of protocol \(version, privacy: .public) was answered \
                    \(ControlProtocol.version, privacy: .public) and closed
                    """)
                closeConnection()
                return
            }
            // The transport may have ended the session from inside `write`.
            guard phase == .awaitingHello else { return }
            phase = .live
            writeChangedParts()
            guard phase == .live else { return }
            subscription = source.subscribe { [weak self] in
                self?.writeChangedParts()
                self?.writeLogs()
            }
            eventSubscription = events?.subscribe(showTerminal: local) { [weak self] message in
                self?.deliver(message)
            }
        case .live:
            switch message {
            case let .request(id, method, params):
                guard hasRoom() else { return }
                await withCheckedContinuation { continuation in
                    nextCaller += 1
                    callers[nextCaller] = continuation
                    enqueue(Work(id: id, kind: .request(method: method, params: params), caller: nextCaller))
                }
            case .hello:
                // A second one is ignored (spec section 14).
                break
            case .response, .state, .event, .log:
                ControlLog.session.info("a message only a server sends was ignored")
            }
        }
    }

    /// A frame of the client that is no message. `requestId` is the id the transport
    /// could still read from it, if any.
    package func receiveUnparsed(requestId: Int?) {
        switch phase {
        case .over:
            return
        case .awaitingHello:
            ControlLog.session.error("the first message could not be read, closing")
            closeConnection()
        case .live:
            guard let requestId else {
                ControlLog.session.info("a message that could not be read was ignored")
                return
            }
            // Through the queue, so its answer keeps its place among the others.
            guard hasRoom() else { return }
            enqueue(Work(id: requestId, kind: .unparsed, caller: nil))
        }
    }

    /// The transport calls this when every message handed to `write` so far has left
    /// its queue, and once after each such moment (see the type's comment), so the
    /// session can send the state that changed meanwhile and a response it held.
    package func writable() {
        guard phase == .live else { return }
        stateInFlight = false
        logsInFlight = false
        eventsInTransport = 0
        writeChangedParts()
        defer { writeLogs() }
        // Taken off before it is written: a transport may call `writable()` or `end()`
        // from inside `write`, and a nested call carries on from the next one.
        while phase == .live, let next = outbox.first {
            switch next {
            case let .response(response, written):
                outbox.removeFirst()
                write?(response)
                written.resume()
            case let .event(message):
                guard eventsInTransport < Self.maxWaitingEvents else { return }
                outbox.removeFirst()
                eventsInTransport += 1
                write?(message)
            }
        }
    }

    /// The connection is over. Nothing is written after this, not the response of a
    /// request whose handler is still running either. A second call does nothing.
    package func end() {
        finish()
        close = nil
    }

    // MARK: - State

    /// Writes every part whose bytes differ from what this connection was last
    /// sent, unless state is in flight. A `jobs` part that only moved its `log_end` is
    /// held, with a wake for when it is due.
    private func writeChangedParts() {
        guard phase == .live, !stateInFlight else { return }
        let parts = source.parts()
        let shape = source.jobsShapeVersion
        for name in parts.keys.sorted() where isSent(name) {
            // Looked at per part and not once before the loop: a transport may call
            // `writable()` or `end()` from inside `write`.
            guard phase == .live, let value = parts[name], written[name] != value else { continue }
            if name == ControlPart.jobs, let due = jobsHeld(shape: shape) {
                wakeForHeldJobs(at: due)
                continue
            }
            // Before the write, for the same reason.
            stateInFlight = true
            written[name] = value
            if name == ControlPart.jobs { lastJobsWrite = (now(), shape) }
            write?(.state(part: name, value: value))
        }
    }

    /// Whether a part differs from what this connection was last sent and is not held.
    private var hasUnwrittenState: Bool {
        let parts = source.parts()
        let shape = source.jobsShapeVersion
        return parts.contains { name, value in
            isSent(name) && written[name] != value
                && (name != ControlPart.jobs || jobsHeld(shape: shape) == nil)
        }
    }

    /// Whether this session is sent the part. The source offers every part to every
    /// session and knows no transport, so `settings` and `notices`, which are for the local
    /// socket only, are left out here, in both places that walk the parts: a session that
    /// skipped one only when writing would see state that differs for ever and never settle.
    private func isSent(_ part: String) -> Bool {
        local || !Self.localOnlyParts.contains(part)
    }

    /// The parts only a session of the local socket is sent.
    private static let localOnlyParts: Set<String> = [ControlPart.settings, ControlPart.notices]

    /// When a `jobs` part that differs from the last one written may be written, if
    /// that is later than now: it differs only in `log_end` (the shape is the one
    /// last written), and the last `jobs` message is less than `logEndInterval` ago.
    private func jobsHeld(shape: Int) -> ContinuousClock.Instant? {
        guard let last = lastJobsWrite, last.shape == shape else { return nil }
        let due = last.at + logEndInterval
        return now() < due ? due : nil
    }

    private func wakeForHeldJobs(at due: ContinuousClock.Instant) {
        guard !jobsWakeScheduled else { return }
        jobsWakeScheduled = true
        schedule(due - now()) { [weak self] in
            guard let self else { return }
            jobsWakeScheduled = false
            // Nothing is written for a session that is over, so a held part is dropped.
            writeChangedParts()
            writeLogs()
        }
    }

    /// Whether what comes now has to wait for `writable()`: something already waits,
    /// and it may not be passed, or state it follows may not be written yet.
    private var mustWait: Bool {
        !outbox.isEmpty || (stateInFlight && hasUnwrittenState)
    }

    // MARK: - Logs

    /// Writes the next round of `log` messages, or the rest of the one being written,
    /// when it may: the session is live, no round is in flight, and nothing waits that
    /// it may not pass (a response or an event in the outbox, or changed state held back
    /// by state in flight). So a line, or a `gone`, never goes out ahead of the state it
    /// follows; `writable()` writes that state and then the round. A `log_end` that only
    /// moved is not such state: a line may go out ahead of it. The parts that
    /// changed go first.
    private func writeLogs() {
        guard phase == .live, !mustWait else { return }
        if logRound.isEmpty {
            guard !logsInFlight else { return }
            logRound = logs.nextMessages()
            guard !logRound.isEmpty else { return }
            // Before the parts are written: a transport may call `writable()` or `end()`
            // from inside `write`, and a nested call carries this round on.
            logsInFlight = true
            writeChangedParts()
        }
        while phase == .live, !logRound.isEmpty {
            // Set again before each write: a `writable()` from inside an earlier write
            // cleared it, and this message is in the transport's queue after that.
            logsInFlight = true
            write?(.log(logRound.removeFirst()))
        }
    }

    /// The answer to a method the session answers itself, or nil for one it hands to
    /// the dispatcher. The params are decoded as the dispatcher decodes them, and an
    /// unknown job gets the dispatcher's own `not-found`.
    private func answerLogMethod(_ method: String, params: Data) -> Result<Data, ControlError>? {
        switch method {
        case ControlMethod.logSubscribe:
            return Self.result {
                let job = try dispatcher.decode(JobRef.self, from: params)
                _ = try dispatcher.resolvedJob(job)
                return try ControlJSON.encode(LogSubscribeResult(subscription: try logs.subscribe(job)))
            }
        case ControlMethod.logUnsubscribe:
            return Self.result {
                try logs.unsubscribe(try dispatcher.decode(LogUnsubscribeParams.self, from: params).subscription)
                return ControlJSON.emptyObject
            }
        default:
            return nil
        }
    }

    private static func result(_ body: () throws -> Data) -> Result<Data, ControlError> {
        do {
            return .success(try body())
        } catch let error as ControlError {
            return .failure(error)
        } catch {
            return .failure(ControlError(code: ControlErrorCode.failed, message: "The result could not be encoded."))
        }
    }

    // MARK: - Events

    /// One event from the hub: written behind the state that changed, or queued.
    private func deliver(_ message: ControlMessage) {
        guard phase == .live else { return }
        if !mustWait, eventsInTransport < Self.maxWaitingEvents {
            writeChangedParts()
            guard phase == .live else { return }
            eventsInTransport += 1
            write?(message)
            return
        }
        outbox.append(.event(message))
        guard waitingEvents > Self.maxWaitingEvents,
              let oldest = outbox.firstIndex(where: \.isEvent),
              case let .event(.event(name, _)) = outbox.remove(at: oldest) else { return }
        droppedEvents += 1
        ControlLog.session.error("""
            more than \(Self.maxWaitingEvents, privacy: .public) events were waiting, \
            the oldest (\(name, privacy: .public)) was dropped, \
            \(self.droppedEvents, privacy: .public) on this connection
            """)
    }

    // MARK: - Requests

    /// Whether one more may wait. When not, the connection is closed.
    private func hasRoom() -> Bool {
        guard waiting.count < Self.maxWaitingRequests else {
            ControlLog.session.error("""
                more than \(Self.maxWaitingRequests, privacy: .public) requests were waiting, closing
                """)
            closeConnection()
            return false
        }
        return true
    }

    private func enqueue(_ work: Work) {
        waiting.append(work)
        guard !draining else { return }
        draining = true
        // The session is not held across a handler: one that ended while a handler
        // runs is released, and the handler's answer finds nobody.
        Task { @MainActor [weak self, dispatcher] in
            while let work = self?.nextWork() {
                let outcome: Result<Data, ControlError>
                let local = self?.local ?? false
                switch work.kind {
                case let .request(method, params):
                    if let answered = self?.answerLogMethod(method, params: params) {
                        outcome = answered
                    } else {
                        outcome = await dispatcher.handle(method: method, params: params, local: local)
                    }
                case .unparsed:
                    outcome = .failure(ControlError(code: ControlErrorCode.invalid,
                                                    message: "The message could not be read."))
                }
                await self?.answer(work, with: outcome)
            }
        }
    }

    private func nextWork() -> Work? {
        guard phase == .live, !waiting.isEmpty else {
            draining = false
            return nil
        }
        return waiting.removeFirst()
    }

    /// Writes the state the action produced and then its response, or holds the
    /// response until `writable()` when that state may not be written yet.
    private func answer(_ work: Work, with outcome: Result<Data, ControlError>) async {
        guard phase == .live else { return }
        let response = ControlMessage.response(id: work.id, outcome: outcome)
        if mustWait {
            // Resumed by `writable()`, which has written the parts and whatever came
            // before it by then, or by `finish()`.
            await withCheckedContinuation { outbox.append(.response(response, written: $0)) }
        } else {
            writeChangedParts()
            write?(response)
            writeLogs()
        }
        if let caller = work.caller { callers.removeValue(forKey: caller)?.resume() }
    }

    // MARK: - The end

    private func closeConnection() {
        finish()
        let close = self.close
        self.close = nil
        close?()
    }

    private func finish() {
        guard phase != .over else { return }
        phase = .over
        lastJobsWrite = nil
        if let subscription { source.unsubscribe(subscription) }
        subscription = nil
        if let eventSubscription { events?.unsubscribe(eventSubscription) }
        eventSubscription = nil
        logs.removeAll()
        logRound = []
        logsInFlight = false
        write = nil
        written = [:]
        waiting = []
        let resumed = Array(callers.values)
        callers = [:]
        resumed.forEach { $0.resume() }
        let outgoing = outbox
        outbox = []
        for case let .response(_, written) in outgoing { written.resume() }
    }
}
