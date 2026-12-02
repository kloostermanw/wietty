import Foundation
import Testing
import WiettyShared
@testable import Wietty

@MainActor
struct TypedKeyAttentionTests {
    /// A send the test answers itself: each call waits for `answer`.
    @MainActor final class Sent {
        var rows: [RowAddress] = []
        var fail = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var arrived: [CheckedContinuation<Void, Never>] = []

        func record(_ row: RowAddress) async throws {
            rows.append(row)
            let waiters = arrived
            arrived = []
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { waiting.append($0) }
            if fail { throw Failure() }
        }
        /// Returns once `count` sends have started.
        func started(_ count: Int) async {
            while rows.count < count {
                await withCheckedContinuation { arrived.append($0) }
            }
        }
        /// Answers every send in flight.
        func answer() {
            let all = waiting
            waiting = []
            all.forEach { $0.resume() }
        }
    }
    struct Failure: Error {}

    private func make() -> (TypedKeyAttention, Sent) {
        let sent = Sent()
        return (TypedKeyAttention { row in try await sent.record(row) }, sent)
    }

    private func row(attention: Bool = false, status: ProgramStatus.State? = nil) -> TerminalRow {
        TerminalRow(id: UUID(), session: "s", label: "l", kind: RowKind.terminal, running: true,
                    exited: false, needsAttention: attention,
                    status: status.map { ProgramStatus(state: $0) })
    }

    /// Lets the tasks `typed` started run, for a test that asserts nothing was sent.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func keysWhileARequestIsInFlightSendNothingMore() async {
        let (attention, sent) = make()
        let flagged = row(attention: true)
        attention.typed(in: .local(flagged.id), current: flagged)
        await sent.started(1)
        for _ in 0..<9 { attention.typed(in: .local(flagged.id), current: flagged) }
        await settle()
        #expect(sent.rows == [.local(flagged.id)])
        sent.answer()
    }

    @Test func aQuietRowSendsNothing() async {
        let (attention, sent) = make()
        let quiet = row()
        attention.typed(in: .local(quiet.id), current: quiet)
        attention.typed(in: .local(quiet.id), current: nil)
        await settle()
        #expect(sent.rows.isEmpty)
    }

    @Test func aDoneOrErrorStatusWithNoFlagSendsOne() async {
        let (attention, sent) = make()
        let done = row(status: .done)
        let failed = row(status: .error)
        let working = row(status: .working)
        for _ in 0..<3 { attention.typed(in: .local(done.id), current: done) }
        attention.typed(in: .local(failed.id), current: failed)
        attention.typed(in: .local(working.id), current: working)
        await sent.started(2)
        await settle()
        #expect(sent.rows == [.local(done.id), .local(failed.id)])
        sent.answer()
    }

    @Test func aRowIsFreeAgainAfterItsRequestAnswered() async {
        let (attention, sent) = make()
        let flagged = row(attention: true)
        let id = RowAddress.local(flagged.id)
        attention.typed(in: id, current: flagged)
        await sent.started(1)
        sent.answer()
        await settle()
        // The store shows the row quiet now: a key sends nothing.
        var quiet = flagged
        quiet.needsAttention = false
        attention.typed(in: id, current: quiet)
        await settle()
        #expect(sent.rows.count == 1)
        // A new bell finds the row free.
        attention.typed(in: id, current: flagged)
        await sent.started(2)
        #expect(sent.rows.count == 2)
        sent.answer()
    }

    @Test func aFailedSendFreesTheRow() async {
        let (attention, sent) = make()
        sent.fail = true
        let flagged = row(attention: true)
        attention.typed(in: .local(flagged.id), current: flagged)
        await sent.started(1)
        sent.answer()
        await settle()
        attention.typed(in: .local(flagged.id), current: flagged)
        await sent.started(2)
        #expect(sent.rows.count == 2)
        sent.answer()
    }

    @Test func aRemoteAndALocalRowWithTheSameIdAreTwoRows() async {
        let (attention, sent) = make()
        let flagged = row(attention: true)
        attention.typed(in: .local(flagged.id), current: flagged)
        attention.typed(in: RowAddress(source: .connection(UUID()), terminal: flagged.id), current: flagged)
        attention.typed(in: RowAddress(source: .connection(UUID()), terminal: flagged.id), current: flagged)
        await sent.started(3)
        #expect(sent.rows.count == 3)
        sent.answer()
    }
}
