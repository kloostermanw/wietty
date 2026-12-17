import Foundation
import Testing
@testable import Wietty

@Suite struct ServerLossTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func aServerThatAnswersNeedsNothing() {
        #expect(ServerLoss.step(presence: .up, lastRelaunch: nil, now: now) == .nothing)
        #expect(ServerLoss.step(presence: .up, lastRelaunch: now, now: now) == .nothing)
    }

    @Test func aStoppedServerIsOfferedNeverLaunched() {
        #expect(ServerLoss.step(presence: .stopped, lastRelaunch: nil,
            now: now) == .offerStart(.stopped))
        #expect(ServerLoss.step(presence: .stopped, lastRelaunch: now.addingTimeInterval(-3600),
            now: now)
                == .offerStart(.stopped))
    }

    @Test func aDeadServerIsLaunchedOnce() {
        #expect(ServerLoss.step(presence: .died, lastRelaunch: nil, now: now) == .relaunch)
    }

    @Test func aSecondDeathWithinTheGapIsOffered() {
        #expect(ServerLoss.step(presence: .died, lastRelaunch: now.addingTimeInterval(-59.9),
            now: now)
                == .offerStart(.diedAgain))
        #expect(ServerLoss.step(presence: .died, lastRelaunch: now,
            now: now) == .offerStart(.diedAgain))
    }

    @Test func aDeathAtOrAfterTheGapIsLaunchedAgain() {
        #expect(ServerLoss.step(presence: .died, lastRelaunch: now.addingTimeInterval(-60),
            now: now) == .relaunch)
        #expect(ServerLoss.step(presence: .died, lastRelaunch: now.addingTimeInterval(-600),
            now: now) == .relaunch)
    }

    /// A clock set back is no reason to launch in a loop: a last launch in the future
    /// counts as within the gap.
    @Test func aLastLaunchInTheFutureCountsAsRecent() {
        #expect(ServerLoss.step(presence: .died, lastRelaunch: now.addingTimeInterval(30), now: now)
                == .offerStart(.diedAgain))
    }

    @Test func theSectionsWords() {
        #expect(ServerLoss.text(.stopped) == "The server was stopped.")
        #expect(ServerLoss.text(.diedAgain) == "The server stopped unexpectedly.")
        #expect(ServerLoss.text(.notStarted) == "The server is not running.")
        #expect(ServerLoss.startTitle == "Start Server")
    }
}
