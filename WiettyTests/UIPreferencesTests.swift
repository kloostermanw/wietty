import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// `UIPreferences` on its own file (`frontend`), and the selected group, which is the
/// store's (D3): `UIPreferences` has none, and neither owns nor writes `selected-group`. A window selects a group through its section's
/// store, over the control channel (`group.select`).
@Suite @MainActor struct UIPreferencesTests {
    @Test func thePreferencesNeitherOwnNorWriteTheSelection() throws {
        let fixture = SettingsFixture(config: WiettyConfigFile.temporary())
        let work = fixture.store.createGroup(named: "Work")
        fixture.store.selectedGroupId = work.id

        fixture.preferences.bellSound = .named("Ping")       // the window's file exists now
        #expect(!UIPreferencesKeys.all.contains(SettingsKeys.selectedGroup))
        #expect(try WiettyConfigFile(url: fixture.frontend).read()[SettingsKeys.selectedGroup] == nil)
        #expect(fixture.store.ownedKeys.contains(SettingsKeys.selectedGroup))
        #expect(fixture.store.settingsPairs.contains {
            $0.key == SettingsKeys.selectedGroup && $0.value == work.id.uuidString
        })
    }

    /// The window's settings are in `frontend`, so a change of one leaves the core's
    /// `config` as it was.
    @Test func changingTheBellSoundLeavesConfigByteForByte() throws {
        let fixture = SettingsFixture()
        fixture.store.scrollbackLines = 4321                 // config exists now
        let before = try String(contentsOf: fixture.store.configFile.url, encoding: .utf8)
        // `.named`, not `BellSound(stored: "Glass")`: that reads as the default sound,
        // no change at all, and the test would pass without a write.
        fixture.preferences.bellSound = .named("Glass")
        #expect(try String(contentsOf: fixture.store.configFile.url, encoding: .utf8) == before)
        #expect(try WiettyConfigFile(url: fixture.frontend).read()[SettingsKeys.bellSound] == "named:Glass")
    }

    /// A file that could not be read at launch is the window's sentence, and keeps it:
    /// nothing is written over it during the run.
    @Test func anUnreadableFileIsTheFailureAndStaysIt() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("frontend-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("frontend")
        let bytes = Data([0xFF, 0xFE, 0x00, 0xD8])
        try bytes.write(to: url)
        let preferences = UIPreferences(file: FrontendSettingsFile(url: url, config: .temporary()))
        #expect(preferences.failure == "Could not read the window's settings.")
        preferences.bellSound = .named("Ping")
        #expect(preferences.failure == "Could not read the window's settings.")
        #expect(try Data(contentsOf: url) == bytes)
    }

    /// A save that fails is the window's sentence, and a save that succeeds clears it.
    @Test func aFailedSaveIsTheFailureUntilASaveSucceeds() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("frontend-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // A directory where the file should be: every write of it fails.
        let url = directory.appendingPathComponent("frontend")
        let preferences = UIPreferences(file: FrontendSettingsFile(url: url, config: .temporary()))
        #expect(preferences.failure == nil)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        preferences.bellSound = .named("Ping")
        #expect(preferences.failure?.hasPrefix("Could not save the window's settings: ") == true)
        try FileManager.default.removeItem(at: url)
        preferences.bellSound = .named("Glass")
        #expect(preferences.failure == nil)
        #expect(try WiettyConfigFile(url: url).read()[SettingsKeys.bellSound] == "named:Glass")
    }
}
