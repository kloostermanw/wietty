import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// `frontend`, the window's own settings file: the move from `config` at launch,
/// an unreadable file left alone, and a failed write reported.
@Suite @MainActor struct FrontendSettingsFileTests {
    private let directory = TestScratch.root
        .appendingPathComponent("frontend-file-\(UUID().uuidString)")
    private var frontendURL: URL { directory.appendingPathComponent("frontend") }
    private var config: WiettyConfigFile { WiettyConfigFile(url: directory.appendingPathComponent("config")) }

    private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    private func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    @Test func withNoFileTheValuesComeFromConfigAndTheFileIsWritten() throws {
        defer { cleanUp() }
        try config.write([("bell-sound", "Glass"), ("sidebar-width", "300.0"),
                          ("color-background", "#112233"), ("remote-port", "7434")])
        let file = FrontendSettingsFile(url: frontendURL, config: config)
        #expect(file.values["bell-sound"] == "Glass")
        #expect(file.values["sidebar-width"] == "300.0")
        #expect(file.values["color-background"] == "#112233")
        #expect(file.values["remote-port"] == nil)
        #expect(file.readFailure == nil)
        let written = try WiettyConfigFile(url: frontendURL).read()
        #expect(written == ["bell-sound": "Glass", "sidebar-width": "300.0", "color-background": "#112233"])
    }

    @Test func theMoveLeavesConfigByteForByte() throws {
        defer { cleanUp() }
        try config.write([("bell-sound", "Glass"), ("remote-port", "7434")])
        let before = text(config.url)
        _ = FrontendSettingsFile(url: frontendURL, config: config)
        #expect(text(config.url) == before)
    }

    @Test func anExistingFileWinsOverConfig() throws {
        defer { cleanUp() }
        try config.write([("bell-sound", "Glass")])
        try WiettyConfigFile(url: frontendURL).write([("bell-sound", "Ping")])
        let file = FrontendSettingsFile(url: frontendURL, config: config)
        #expect(file.values == ["bell-sound": "Ping"])
    }

    @Test func withNeitherFileNothingIsWrittenUntilTheFirstChange() {
        defer { cleanUp() }
        let file = FrontendSettingsFile(url: frontendURL, config: config)
        #expect(file.values.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: frontendURL.path))
        #expect(file.write([("bell-sound", "Ping")]) == nil)
        #expect(FileManager.default.fileExists(atPath: frontendURL.path))
    }

    @Test func anUnreadableFileIsNeitherReadPastNorOverwritten() throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = Data([0xFF, 0xFE, 0x00, 0xD8])          // not UTF-8
        try bytes.write(to: frontendURL)
        try config.write([("bell-sound", "Glass")])
        let file = FrontendSettingsFile(url: frontendURL, config: config)
        #expect(file.values.isEmpty)
        #expect(file.readFailure == "Could not read the window's settings.")
        #expect(file.write([("bell-sound", "Ping")]) == nil)
        #expect(try Data(contentsOf: frontendURL) == bytes)
    }

    /// With no `frontend` and a `config` that cannot be read, the window runs on its
    /// defaults and writes nothing, so the move happens on the launch that can read
    /// `config`. No sentence: the store reports the unreadable `config` itself.
    @Test func anUnreadableConfigIsNotMovedPastAndNothingIsWritten() throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([0xFF, 0xFE, 0x00, 0xD8]).write(to: config.url)
        let file = FrontendSettingsFile(url: frontendURL, config: config)
        #expect(file.values.isEmpty)
        #expect(file.readFailure == nil)
        #expect(file.write([("bell-sound", "named:Ping")]) == nil)
        #expect(!FileManager.default.fileExists(atPath: frontendURL.path))
    }

    @Test func aWriteThatFailsSaysSo() throws {
        defer { cleanUp() }
        // A value with a line break is one the format refuses (`WriteError.multilineValue`).
        let file = FrontendSettingsFile(url: frontendURL, config: config)
        let failure = file.write([("bell-sound", "Pi\nng")])
        #expect(failure?.hasPrefix("Could not save the window's settings: ") == true)
        #expect(!FileManager.default.fileExists(atPath: frontendURL.path))
    }

    @Test func aKeyBackAtItsDefaultLosesItsLine() throws {
        defer { cleanUp() }
        let file = FrontendSettingsFile(url: frontendURL, config: config)
        _ = file.write([("bell-sound", "Ping"), ("color-background", "#112233")])
        _ = file.write([("bell-sound", "Ping")])
        #expect(try WiettyConfigFile(url: frontendURL).read() == ["bell-sound": "Ping"])
    }
}
