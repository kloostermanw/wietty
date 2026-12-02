import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What a row draws for the program status its terminal reported, as the control
/// channel carries it (`TerminalRow.status`).
@Suite struct ProgramStatusIndicatorTests {
    private func indicator(_ status: ProgramStatus) -> ProgramStatusIndicator? {
        ProgramStatusIndicator(status)
    }

    @Test func anIdleProgramDrawsNothing() {
        // At rest is what a terminal is when nothing is said at all.
        #expect(indicator(ProgramStatus(state: .idle, msg: "Ready")) == nil)
    }

    @Test func aWorkingProgramSpins() {
        let working = indicator(ProgramStatus(state: .working))
        #expect(working?.glyph == .spinner)
        #expect(working?.text == nil)
        #expect(working?.tint == .neutral)
    }

    @Test func aWorkingProgramWithProgressShowsThePercentage() {
        #expect(indicator(ProgramStatus(state: .working, progress: 40))?.text == "40%")
    }

    @Test func aBlockedProgramSaysItNeedsYou() {
        let blocked = indicator(ProgramStatus(state: .blocked, progress: 40))
        #expect(blocked?.text == "needs you")
        #expect(blocked?.tint == .attention)
    }

    @Test func whatABlockedProgramWaitsForChangesTheGlyph() {
        let kinds: [ProgramStatus.Kind?] = [nil, .permission, .question, .auth]
        let glyphs = kinds.map {
            indicator(ProgramStatus(state: .blocked, kind: $0))?.glyph
        }
        #expect(Set(glyphs.compactMap { $0 }).count == 4)
        #expect(!glyphs.contains(.spinner))
    }

    @Test func doneAndErrorAreTintedApart() {
        let done = indicator(ProgramStatus(state: .done))
        let error = indicator(ProgramStatus(state: .error))
        #expect(done?.tint == .success)
        #expect(error?.tint == .failure)
        #expect(done?.glyph != error?.glyph)
        #expect(done?.text == nil && error?.text == nil)
    }

    @Test func theTooltipIsTheProgramsMessage() {
        #expect(indicator(ProgramStatus(state: .done, msg: "Upgraded 12 packages"))?.tooltip
                == "Upgraded 12 packages")
    }

    @Test func theTooltipNamesTheRecordWhenItHasATitle() {
        #expect(indicator(ProgramStatus(state: .blocked, title: "EU West", msg: "Approve deploy?"))?.tooltip
                == "EU West: Approve deploy?")
    }

    @Test func withoutAMessageTheTooltipSaysWhatTheStateMeans() {
        #expect(indicator(ProgramStatus(state: .working))?.tooltip == "Working")
        #expect(indicator(ProgramStatus(state: .blocked, kind: .question))?.tooltip == "Waiting for your answer")
        #expect(indicator(ProgramStatus(state: .error, title: "Lint"))?.tooltip == "Lint: Failed")
    }
}
