import Foundation
import Observation
import os
import WiettyShared

/// Where one subscriber is in one log. Pure: it reads a buffer and says what to send
/// next, by the rule of a `log` message: the client drops every line below `first`, then
/// replaces every line from `from` on with `lines`.
///
/// It remembers the number it sends from next, the `first` it last told, the text of the
/// open last line it last sent, and whether it has sent anything. After a message that
/// ended at line `n` it sends next from `min(n + 1, settledEnd)`, so an open last line is
/// looked at again and sent when its text changed, and a settled line never is.
package struct LogCursor: Equatable {
    /// The `first` it last told. 0 before its first message.
    package private(set) var first = 0
    /// The number it sends from next, before it is raised to the buffer's first line.
    package private(set) var from = 0
    /// The open last line it last sent: its number and its text.
    private var openLine: OpenLine?
    private var started = false

    private struct OpenLine: Equatable {
        var number: Int
        var text: String
    }

    package init() {}

    /// The next message's `first`, `from` and `lines` for this subscriber, holding as many
    /// lines as fit in `budget` bytes of JSON strings (at least one), or nil when the
    /// subscriber is up to date. Advances the cursor by what it returns.
    package mutating func next(from buffer: ProcessLogBuffer, budget: Int) -> (first: Int, from: Int, lines: [String])? {
        let bufferFirst = buffer.firstLineNumber
        // A trim or a clear passed what the client holds.
        let raised = max(from, bufferFirst)
        var start = raised
        // The open line it sent, unchanged (still open, or settled with the same text):
        // the client has it.
        if let openLine, openLine.number == start, buffer.line(start) == openLine.text {
            start += 1
        }
        guard !started || start < buffer.end || bufferFirst != first else { return nil }

        var lines: [String] = []
        var size = 0
        var number = start
        while number < buffer.end, let line = buffer.line(number) {
            let cost = ControlCodec.jsonStringSize(line) + 1
            guard lines.isEmpty || size + cost <= budget else { break }
            lines.append(line)
            size += cost
            number += 1
        }

        started = true
        first = bufferFirst
        if let last = lines.last {
            let lastNumber = start + lines.count - 1
            from = min(lastNumber + 1, buffer.settledEnd)
            openLine = lastNumber >= buffer.settledEnd ? OpenLine(number: lastNumber, text: last) : nil
        } else {
            from = raised
        }
        return (bufferFirst, start, lines)
    }
}

/// The log subscriptions of one connection: which job each follows and where its
/// subscriber is.
///
/// Ids count up from 1 per instance and are never used twice. At most
/// `ControlProtocol.maxLogSubscriptions` are open at once. A subscription holds the
/// `ManagedProcess` it subscribed to, and is gone when its ref resolves to another
/// object or to nothing (the definition removed while idle, the workspace removed, an
/// orphan that stopped); a restart or a new run of the same object keeps it.
///
/// **Watched by the round.** Each `nextMessages()` leaves the logs it read under
/// observation tracking, so the next change of any of them calls `changed` on the next
/// main actor turn, once, however many lines came in between. A change after that is
/// told only once another round has watched again, which is what the session's one
/// round per `writable()` wants: it asks when it may write and not before. A round that
/// finds the same logs already watched, with no change since, registers nothing more, so
/// rounds on a quiet log do not pile registrations up on it.
@MainActor
package final class LogSubscriptions {
    /// The room a message keeps for its envelope and its numbers.
    package static let budget = ControlProtocol.maxLogMessageSize - 256

    private struct Subscription {
        let id: Int
        let job: JobRef
        let process: ManagedProcess
        var cursor = LogCursor()
    }

    private let resolve: @MainActor (JobRef) -> ManagedProcess?
    private let changed: @MainActor () -> Void
    /// In the order of their ids.
    private var subscriptions: [Subscription] = []
    private var nextId = 1
    /// What `onChange` writes, which Observation may call from any thread.
    private struct Marks {
        /// A turn that calls `changed` is on its way.
        var turnScheduled = false
        /// A registration is live: none of the logs in `watched` has changed since.
        var watching = false
    }

    private let marks = OSAllocatedUnfairLock(initialState: Marks())
    /// The processes whose logs the live registration reads, held and compared as
    /// objects, so a process freed and another made at its address are never taken for
    /// one. Emptied when no subscription is left.
    private var watched: [ManagedProcess] = []

    package init(resolve: @escaping @MainActor (JobRef) -> ManagedProcess?,
                 changed: @escaping @MainActor () -> Void) {
        self.resolve = resolve
        self.changed = changed
    }

    package var count: Int { subscriptions.count }

    /// Throws `invalid` at the limit, `not-found` when the ref resolves to nothing.
    package func subscribe(_ job: JobRef) throws(ControlError) -> Int {
        guard subscriptions.count < ControlProtocol.maxLogSubscriptions else {
            throw ControlError(code: ControlErrorCode.invalid, message: "Too many logs are open on this connection.")
        }
        guard let process = resolve(job) else { throw ControlDispatcher.noJobNamed(job.kind) }
        let id = nextId
        nextId += 1
        subscriptions.append(Subscription(id: id, job: job, process: process))
        return id
    }

    /// `not-found` for an id it does not have.
    package func unsubscribe(_ id: Int) throws(ControlError) {
        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else {
            throw ControlError(code: ControlErrorCode.notFound, message: "No log subscription has that id.")
        }
        subscriptions.remove(at: index)
    }

    /// At most one `log` message per subscription, in the order of their ids. A subscription
    /// whose job no longer resolves to the process it subscribed to answers one `gone` and is dropped.
    /// The `gone` message carries the cursor's `first` and `from` and no lines; a client
    /// ignores the lines and numbers of a `gone` message and keeps what it holds.
    package func nextMessages() -> [LogChunk] {
        guard !subscriptions.isEmpty else {
            watched = []
            return []
        }
        // Resolved outside the tracking: a removal reaches the session through the state
        // source, which writes the `jobs` part that shows it before this round says gone.
        var messages: [LogChunk] = []
        var kept: [Subscription] = []
        for var subscription in subscriptions {
            guard resolve(subscription.job) === subscription.process else {
                messages.append(LogChunk(subscription: subscription.id, first: subscription.cursor.first,
                                         from: subscription.cursor.from, lines: [], gone: true))
                continue
            }
            if let next = subscription.cursor.next(from: subscription.process.log, budget: Self.budget) {
                messages.append(LogChunk(subscription: subscription.id, first: next.first,
                                         from: next.from, lines: next.lines))
            }
            kept.append(subscription)
        }
        subscriptions = kept
        watch()
        return messages
    }

    /// Registers for the next change of the logs of every subscription, unless a live
    /// registration reads exactly those already. Called on the main actor after the
    /// logs were read, and the logs change only on the main actor, so no change falls
    /// between the reading and the registration.
    private func watch() {
        let processes = subscriptions.map(\.process)
        guard !processes.isEmpty else {
            watched = []
            return
        }
        let same = processes.count == watched.count && zip(processes, watched).allSatisfy { $0 === $1 }
        guard !(same && marks.withLock { $0.watching }) else { return }
        watched = processes
        marks.withLock { $0.watching = true }
        withObservationTracking {
            for process in processes { _ = process.log }
        } onChange: { [weak self] in
            self?.logWillChange()
        }
    }

    /// The connection is over: every subscription goes, and a turn already on its way
    /// calls nothing.
    package func removeAll() {
        subscriptions = []
        watched = []
    }

    /// Observation's `onChange`: on whatever thread the change is made, and before it.
    private nonisolated func logWillChange() {
        let schedule = marks.withLock { marks in
            marks.watching = false
            defer { marks.turnScheduled = true }
            return !marks.turnScheduled
        }
        guard schedule else { return }
        Task { @MainActor [weak self] in self?.tell() }
    }

    private func tell() {
        marks.withLock { $0.turnScheduled = false }
        guard !subscriptions.isEmpty else { return }
        changed()
    }
}
