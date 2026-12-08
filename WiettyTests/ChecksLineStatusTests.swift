import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The colour of the checks line, which the card used to take from the core's
/// `ChecksSummary.status` and now works out from the model's counts.
@MainActor
@Suite struct ChecksLineStatusTests {
    @Test(arguments: [
        [0, 0, 0, 0, 0], [3, 0, 0, 0, 0], [3, 0, 0, 2, 0], [3, 0, 0, 0, 1],
        [3, 1, 0, 0, 0], [3, 0, 1, 0, 0], [3, 1, 0, 0, 4], [0, 0, 1, 0, 4], [0, 0, 0, 5, 0],
    ])
    func theStatusIsTheCoresForTheSameCounts(_ counts: [Int]) {
        let core = ChecksSummary(passing: counts[0], failing: counts[1], cancelled: counts[2],
                                 skipped: counts[3], pending: counts[4])
        let model = ControlStateEncoder.git(GitInfo(branch: "b", behind: 0, ahead: 0,
                                                    hasUpstream: false, checks: core)).checks
        let status = model.map(ChecksLineView.status(of:))
        switch core.status {
        case .failed: #expect(status == .failed)
        case .running: #expect(status == .running)
        case .passed: #expect(status == .passed)
        }
        // The line's text is the serving side's wording, carried in the model.
        #expect(model?.summary == core.summaryText)
    }
}
