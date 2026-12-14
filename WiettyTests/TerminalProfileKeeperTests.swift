import Foundation
import Testing
import WiettyCore
import WiettyShared

/// What the server does with a profile the window sent: apply it, then save it.
@MainActor
@Suite struct TerminalProfileKeeperTests {
    /// A fresh directory of this test's own, which does not exist yet.
    private let directory = TestScratch.root.appendingPathComponent("keeper-\(UUID().uuidString)")

    @Test func aProfileIsAppliedAndSaved() throws {
        var applied: [TerminalProfile] = []
        var raised: [String] = []
        let file = TerminalProfileFile(url: directory.appendingPathComponent("terminal-profile.json"))
        let keeper = TerminalProfileKeeper(file: file, apply: { applied.append($0) }, raise: { raised.append($0) })
        let profile = TerminalProfileSettingsTests.unusual
        keeper.set(profile, as: profile.settings)
        #expect(applied == [profile])
        #expect(file.read() == profile)
        #expect(raised.isEmpty)
    }

    @Test func aSaveThatFailsStillAppliesAndRaisesOneSentence() throws {
        // The parent is a regular file, so the write fails.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        var applied = 0
        var raised: [String] = []
        let keeper = TerminalProfileKeeper(file: TerminalProfileFile(url: blocker.appendingPathComponent("p.json")),
                                           apply: { _ in applied += 1 }, raise: { raised.append($0) })
        keeper.set(.ghosttyDefault, as: TerminalProfile.ghosttyDefault.settings)
        #expect(applied == 1)
        #expect(raised.count == 1)
        #expect(raised.first?.hasPrefix("Could not save the terminal profile: ") == true)
    }
}
