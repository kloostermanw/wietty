import Testing
import WiettyShared
@testable import Wietty

@Suite struct TestButtonStyleTests {
    /// A test's button from the state of its row in the channel's `jobs` part.
    @Test func mapping() {
        #expect(testButtonAppearance(for: .idle) == TestButtonAppearance(style: .neutral, running: false))
        #expect(testButtonAppearance(for: .starting) == TestButtonAppearance(style: .neutral, running: true))
        #expect(testButtonAppearance(for: .running) == TestButtonAppearance(style: .neutral, running: true))
        #expect(testButtonAppearance(for: .stopping) == TestButtonAppearance(style: .neutral, running: true))
        #expect(testButtonAppearance(for: .finished) == TestButtonAppearance(style: .passed, running: false))
        #expect(testButtonAppearance(for: .failed) == TestButtonAppearance(style: .failed, running: false))
        #expect(testButtonAppearance(for: .orphaned) == TestButtonAppearance(style: .neutral, running: false))
    }
}
