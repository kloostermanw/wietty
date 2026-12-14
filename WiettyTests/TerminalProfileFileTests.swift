import Foundation
import Testing
import WiettyCore
import WiettyShared

/// `terminal-profile.json`: the last profile the window sent, kept for the next start.
@Suite struct TerminalProfileFileTests {
    /// A fresh directory of this test's own, which does not exist yet.
    private let directory = TestScratch.root.appendingPathComponent("profile-\(UUID().uuidString)")
    private var url: URL { directory.appendingPathComponent("terminal-profile.json") }

    @Test func theFileIsInTheSettingsDirectory() {
        #expect(TerminalProfileFile.defaultURL == SettingsDirectory.url.appendingPathComponent("terminal-profile.json"))
    }

    @Test func aWrittenProfileReadsBack() throws {
        let file = TerminalProfileFile(url: url)
        let profile = TerminalProfileSettingsTests.unusual
        try file.write(profile.settings)
        #expect(file.read() == profile)
    }

    /// The wire object as it arrived, in snake case.
    @Test func theFileHoldsTheWireObject() throws {
        let file = TerminalProfileFile(url: url)
        try file.write(TerminalProfileSettingsTests.unusual.settings)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"primary_attributes\""))
        #expect(text.contains("\"desktop_notifications\""))
    }

    @Test func aMissingFileReadsTheDefault() {
        #expect(TerminalProfileFile(url: url).read() == .ghosttyDefault)
    }

    @Test func aFileThatIsNotAProfileReadsTheDefault() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"nope":1}"#.utf8).write(to: url)
        #expect(TerminalProfileFile(url: url).read() == .ghosttyDefault)
    }

    @Test func aFileHoldingARefusedValueReadsTheDefault() throws {
        var settings = TerminalProfileSettingsTests.unusual.settings
        settings.foreground = "red"
        let file = TerminalProfileFile(url: url)
        try file.write(settings)
        #expect(file.read() == .ghosttyDefault)
    }

    @Test func aWriteWhoseParentIsAFileThrows() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let file = TerminalProfileFile(url: blocker.appendingPathComponent("terminal-profile.json"))
        #expect(throws: (any Error).self) { try file.write(TerminalProfile.ghosttyDefault.settings) }
    }
}
