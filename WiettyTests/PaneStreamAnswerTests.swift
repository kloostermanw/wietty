import Foundation
import Testing
import WiettyCore
import WiettyShared

/// The hub hands a viewer's input on through that viewer's `ViewerAnswerFilter`, so
/// the program hears the model's answer to a query and no viewer's (issue 91).
/// The hold limit runs on an injected scheduler that fires only when the test does.
@Suite struct PaneStreamAnswerTests {
    private static let esc: UInt8 = 0x1B
    private static let deviceAttributes: [UInt8] = Array("\u{1B}[?62;22c".utf8)

    /// Timers the test fires by hand, synchronously on the queue the hub asked for.
    private final class Timers: @unchecked Sendable {
        private struct Scheduled {
            let delay: UInt64
            let queue: DispatchQueue
            let work: @Sendable () -> Void
            var cancelled = false
        }

        private let lock = NSLock()
        private var scheduled: [Scheduled] = []

        var scheduler: PaneStreamHub.ClaimScheduler {
            { [self] delay, queue, work in
                let index = lock.withLock {
                    scheduled.append(Scheduled(delay: delay, queue: queue, work: work))
                    return scheduled.count - 1
                }
                return { [self] in lock.withLock { scheduled[index].cancelled = true } }
            }
        }

        var count: Int { lock.withLock { scheduled.count } }
        func delay(_ index: Int) -> UInt64 { lock.withLock { scheduled[index].delay } }
        func isCancelled(_ index: Int) -> Bool { lock.withLock { scheduled[index].cancelled } }

        /// Runs timer `index` on its queue and waits for it, unless it was cancelled.
        @discardableResult
        func fire(_ index: Int) -> Bool {
            let timer = lock.withLock { scheduled[index] }
            guard !timer.cancelled else { return false }
            timer.queue.sync(execute: timer.work)
            return true
        }

        /// Runs timer `index` even though it was cancelled: a timer that fired at the
        /// instant it was cancelled.
        func runAnyway(_ index: Int) {
            let timer = lock.withLock { scheduled[index] }
            timer.queue.sync(execute: timer.work)
        }
    }

    /// What reached the terminal, in order.
    private final class Inputs: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [(session: String, bytes: [UInt8])] = []
        var all: [(session: String, bytes: [UInt8])] { lock.withLock { list } }
        var bytes: [UInt8] { lock.withLock { list.flatMap(\.bytes) } }
        func add(_ session: String, _ bytes: [UInt8]) { lock.withLock { list.append((session, bytes)) } }
    }

    private func hub(_ timers: Timers, _ inputs: Inputs) -> PaneStreamHub {
        let hub = PaneStreamHub(answerScheduler: timers.scheduler)
        hub.onInput = { session, bytes in inputs.add(session, bytes) }
        return hub
    }

    @Test func twoViewersAnsweringReachNothing() {
        let timers = Timers()
        let inputs = Inputs()
        let hub = hub(timers, inputs)
        let first = hub.attach(session: "gt:1", resize: .reflow) { _ in }
        let second = hub.attach(session: "gt:1", resize: .reflow) { _ in }

        hub.send(connectionId: first, bytes: Self.deviceAttributes)
        hub.send(connectionId: second, bytes: Self.deviceAttributes)
        #expect(inputs.all.isEmpty)
        #expect(timers.count == 0)

        // Their keys still go, to their session.
        hub.send(connectionId: second, bytes: Array("k".utf8))
        #expect(inputs.all.map(\.session) == ["gt:1"])
        #expect(inputs.bytes == Array("k".utf8))
    }

    /// A kitty graphics query is answered by the model (`GhosttyVtTerminalTests`
    /// pins its reply), so a viewer's reply to it reaches nothing: the program sees
    /// exactly the model's one.
    @Test func aViewersKittyGraphicsReplyReachesNothing() {
        let timers = Timers()
        let inputs = Inputs()
        let hub = hub(timers, inputs)
        let viewer = hub.attach(session: "gt:1", resize: .reflow) { _ in }
        let reply = Array("\u{1B}_Gi=31;OK\u{1B}\\".utf8)

        hub.send(connectionId: viewer, bytes: reply)
        // Split over two reads, as a socket may deliver it.
        hub.send(connectionId: viewer, bytes: Array(reply.prefix(6)))
        hub.send(connectionId: viewer, bytes: Array(reply.dropFirst(6)))
        #expect(inputs.all.isEmpty)
        hub.send(connectionId: viewer, bytes: Array("k".utf8))
        #expect(inputs.bytes == Array("k".utf8))
    }

    /// The Mac's own pane is filtered as every other viewer is.
    @Test func aLocalViewersAnswerReachesNothing() {
        let timers = Timers()
        let inputs = Inputs()
        let hub = hub(timers, inputs)
        let local = hub.attachLocal(session: "gt:1", resize: .reflow) { _ in }
        hub.send(connectionId: local, bytes: Self.deviceAttributes + Array("q".utf8))
        #expect(inputs.bytes == Array("q".utf8))
    }

    @Test func oneViewersHeldPrefixDoesNotHoldAnothersBytes() {
        let timers = Timers()
        let inputs = Inputs()
        let hub = hub(timers, inputs)
        let first = hub.attach(session: "gt:1", resize: .reflow) { _ in }
        let second = hub.attach(session: "gt:1", resize: .reflow) { _ in }

        hub.send(connectionId: first, bytes: Array("\u{1B}[?6".utf8))
        hub.send(connectionId: second, bytes: Array("x".utf8))
        #expect(inputs.bytes == Array("x".utf8))
        #expect(timers.count == 1)
        #expect(timers.delay(0) == ViewerAnswerFilter.holdLimit)
    }

    /// The limit hands the held prefix on, unfiltered, ahead of that viewer's next
    /// input, and the next input does not ask for a timer.
    @Test func theLimitReleasesHeldBytesBeforeTheNextSend() {
        let timers = Timers()
        let inputs = Inputs()
        let hub = hub(timers, inputs)
        let viewer = hub.attach(session: "gt:1", resize: .reflow) { _ in }

        hub.send(connectionId: viewer, bytes: [Self.esc, 0x5B])
        #expect(inputs.all.isEmpty)
        #expect(timers.fire(0))
        #expect(inputs.bytes == [Self.esc, 0x5B])

        hub.send(connectionId: viewer, bytes: Array("A".utf8))
        #expect(inputs.all.map(\.bytes) == [[Self.esc, 0x5B], Array("A".utf8)])
        #expect(timers.count == 1)
    }

    /// Input before the limit cancels its timer and completes what was held.
    @Test func theNextSendCancelsTheTimer() {
        let timers = Timers()
        let inputs = Inputs()
        let hub = hub(timers, inputs)
        let viewer = hub.attach(session: "gt:1", resize: .reflow) { _ in }

        hub.send(connectionId: viewer, bytes: [Self.esc, 0x5B])
        hub.send(connectionId: viewer, bytes: Array("A".utf8))
        #expect(timers.isCancelled(0))
        #expect(inputs.all.map(\.bytes) == [[Self.esc, 0x5B, 0x41]])
        // A timer that fired as it was cancelled hands nothing on twice.
        timers.runAnyway(0)
        #expect(inputs.all.count == 1)
    }

    @Test func detachDropsHeldBytesAndTheTimerNeverFires() {
        let timers = Timers()
        let inputs = Inputs()
        let hub = hub(timers, inputs)
        let viewer = hub.attach(session: "gt:1", resize: .reflow) { _ in }

        hub.send(connectionId: viewer, bytes: Array("\u{1B}[?".utf8))
        hub.detach(connectionId: viewer)
        #expect(timers.isCancelled(0))
        timers.runAnyway(0)
        hub.send(connectionId: viewer, bytes: Array("z".utf8))
        #expect(inputs.all.isEmpty)
    }

    @Test func stopDropsHeldBytes() {
        let timers = Timers()
        let inputs = Inputs()
        let hub = hub(timers, inputs)
        let viewer = hub.attach(session: "gt:1", resize: .reflow) { _ in }

        hub.send(connectionId: viewer, bytes: Array("\u{1B}]11;".utf8))
        hub.stop()
        #expect(timers.isCancelled(0))
        timers.runAnyway(0)
        #expect(inputs.all.isEmpty)
    }

    @Test func inputOfNoViewerIsDropped() {
        let timers = Timers()
        let inputs = Inputs()
        let hub = hub(timers, inputs)
        hub.send(connectionId: UUID(), bytes: Array("ls\r".utf8))
        #expect(inputs.all.isEmpty)
    }
}
