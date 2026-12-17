import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// What the window says of a server from another build, and when it asks.
@Suite struct ServerMismatchTests {
    /// Two known identities, as `BuildIdentity.joined` makes them.
    private let own = "11111111-1111-1111-1111-111111111111+22222222-2222-2222-2222-222222222222"
    private let other = "33333333-3333-3333-3333-333333333333+22222222-2222-2222-2222-222222222222"
    private let third = "44444444-4444-4444-4444-444444444444+55555555-5555-5555-5555-555555555555"

    @Test func withNoTerminalTheSentenceIsTheFirstAlone() {
        #expect(ServerMismatch.sentence(terminals: 0) == "The server is from another build of Wietty.")
    }

    @Test func oneTerminalIsSaidInTheSingular() {
        #expect(ServerMismatch.sentence(terminals: 1)
                == "The server is from another build of Wietty. Restarting it closes 1 terminal.")
    }

    @Test func moreTerminalsAreCounted() {
        #expect(ServerMismatch.sentence(terminals: 3)
                == "The server is from another build of Wietty. Restarting it closes 3 terminals.")
    }

    @Test func theButtonsAreRestartAndKeep() {
        #expect(ServerMismatch.restart == "Restart Server")
        #expect(ServerMismatch.keep == "Keep")
    }

    /// A server before 2.8.0 says nothing of its build.
    @Test func aServerWithNoBuildIsNotAsked() {
        #expect(!ServerMismatch.asks(server: nil, own: own, kept: []))
    }

    @Test func theSameBuildIsNotAsked() {
        #expect(!ServerMismatch.asks(server: own, own: own, kept: []))
    }

    @Test func anotherBuildIsAsked() {
        #expect(ServerMismatch.asks(server: other, own: own, kept: []))
    }

    /// Keep is remembered for that build.
    @Test func aKeptBuildIsNotAskedAgain() {
        #expect(!ServerMismatch.asks(server: other, own: own, kept: [other]))
    }

    /// Keep is for one build: a second other build is asked about.
    @Test func aSecondOtherBuildIsAskedWithTheFirstKept() {
        #expect(ServerMismatch.asks(server: third, own: own, kept: [other]))
    }

    /// An identity that is not known says nothing of the code behind it, on either side,
    /// so it is not compared: two such builds would look equal, and a broken one would
    /// ask on every launch to close every terminal.
    @Test(arguments: ["unknown+unknown", "unknown+22222222-2222-2222-2222-222222222222",
                      "11111111-1111-1111-1111-111111111111+unknown", "", "nonsense"])
    func anIdentityThatIsNotKnownIsNotCompared(_ unknown: String) {
        #expect(!ServerMismatch.asks(server: unknown, own: own, kept: []))
        #expect(!ServerMismatch.asks(server: other, own: unknown, kept: []))
        #expect(!ServerMismatch.asks(server: unknown, own: unknown, kept: []))
    }

    private func row(session: String, jobName: String? = nil) -> TerminalRow {
        TerminalRow(id: UUID(), session: session, label: "zsh", kind: "terminal", running: false,
                    exited: jobName == "", needsAttention: false, jobName: jobName)
    }

    private func workspace(_ rows: [TerminalRow]) -> Workspace {
        Workspace(id: UUID(), name: "w", terminals: rows, path: "/tmp/w")
    }

    /// A row with a session counts unless it ended (the empty job name); a row with no
    /// session counts for nothing; every workspace is counted.
    @Test func openTerminalsCountsTheRowsWithALiveSession() {
        let workspaces = [
            workspace([row(session: "a"), row(session: "b", jobName: "vim"), row(session: "")]),
            workspace([row(session: "c", jobName: ""), row(session: "d")]),
            workspace([]),
        ]
        #expect(ServerMismatch.openTerminals(in: workspaces) == 3)
        #expect(ServerMismatch.openTerminals(in: []) == 0)
    }
    // MARK: The window's decision

    private func step(_ server: String?, kept: Set<String> = [], shown: WindowChoice? = nil,
                      terminals: Int = 2) -> ServerMismatch.Step {
        ServerMismatch.step(server: server, own: own, kept: kept, shown: shown, terminals: terminals)
    }

    @Test func aConnectionToAnotherBuildAsks() {
        #expect(step(other) == .ask(.mismatch(build: other, terminals: 2)))
    }

    /// Keep, then the store drops and connects again to the same server: not asked again.
    @Test func aKeptBuildIsNotAskedAgainAcrossAReconnect() {
        #expect(step(nil, kept: [other]) == .nothing)
        #expect(step(other, kept: [other]) == .nothing)
    }

    /// A question still up when the store connects to a server of this window's build
    /// (restarted by other means) is taken back.
    @Test func aConnectionToTheWindowsOwnBuildTakesTheQuestionBack() {
        #expect(step(own, shown: .mismatch(build: other, terminals: 1)) == .takeBack)
        #expect(step(own) == .nothing)
    }

    /// Not connected, or a server whose identity is not known: nothing.
    @Test func nothingForNoServerOrAnUnknownIdentity() {
        #expect(step(nil) == .nothing)
        #expect(step(nil, shown: .mismatch(build: other, terminals: 1)) == .nothing)
        #expect(step("unknown+unknown") == .nothing)
    }

    /// The same question already up is left, also with another count of terminals.
    @Test func nothingWhileTheSameQuestionIsShown() {
        #expect(step(other, shown: .mismatch(build: other, terminals: 1), terminals: 3) == .nothing)
        #expect(step(third, shown: .mismatch(build: other, terminals: 1)) == .ask(.mismatch(build: third, terminals: 2)))
    }
}
