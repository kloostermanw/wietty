import Foundation
import Testing
import WiettyShared
@testable import Wietty

@MainActor
struct TypedKeyAttentionTests {
    final class Sent {
        var rows: [RowAddress] = []
        var fail = false
    }
    struct Failure: Error {}

    private func make() -> (TypedKeyAttention, Sent) {
        let sent = Sent()
        let attention = TypedKeyAttention { row in
            sent.rows.append(row)
            if sent.fail { throw Failure() }
        }
        return (attention, sent)
    }

    private func row(attention: Bool = false, status: ProgramStatus.State? = nil) -> TerminalRow {
        TerminalRow(id: UUID(), session: "s", label: "l", kind: RowKind.terminal, running: true,
                    exited: false, needsAttention: attention,
                    status: status.map { ProgramStatus(state: $0) })
    }

    /// Lets the tasks `typed` started run.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func tenKeysOnAFlaggedRowSendOneRequest() async {
        let (attention, sent) = make()
        let flagged = row(attention: true)
        for _ in 0..<10 { attention.typed(in: .local(flagged.id), current: flagged) }
        await settle()
        #expect(sent.rows == [.local(flagged.id)])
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
        await settle()
        #expect(sent.rows == [.local(done.id), .local(failed.id)])
    }

    @Test func aNewRequestFollowsTheFlagGoingDownAndComingBack() async {
        let (attention, sent) = make()
        let flagged = row(attention: true)
        let id = RowAddress.local(flagged.id)
        attention.typed(in: id, current: flagged)
        await settle()
        // Seen quiet by a key.
        var quiet = flagged
        quiet.needsAttention = false
        attention.typed(in: id, current: quiet)
        attention.typed(in: id, current: flagged)
        await settle()
        #expect(sent.rows.count == 2)
        // Seen quiet by a state change, with no key typed meanwhile.
        attention.settled(loud: [])
        attention.typed(in: id, current: flagged)
        await settle()
        #expect(sent.rows.count == 3)
        // Still loud in the state: stays out.
        attention.settled(loud: [id])
        attention.typed(in: id, current: flagged)
        await settle()
        #expect(sent.rows.count == 3)
    }

    @Test func aFailedSendFreesTheRow() async {
        let (attention, sent) = make()
        sent.fail = true
        let flagged = row(attention: true)
        attention.typed(in: .local(flagged.id), current: flagged)
        await settle()
        attention.typed(in: .local(flagged.id), current: flagged)
        await settle()
        #expect(sent.rows.count == 2)
    }

    @Test func aRemoteAndALocalRowWithTheSameIdAreTwoRows() async {
        let (attention, sent) = make()
        let flagged = row(attention: true)
        let connection = UUID()
        attention.typed(in: .local(flagged.id), current: flagged)
        attention.typed(in: RowAddress(source: .connection(connection), terminal: flagged.id), current: flagged)
        attention.typed(in: RowAddress(source: .connection(UUID()), terminal: flagged.id), current: flagged)
        await settle()
        #expect(sent.rows.count == 3)
    }
}
