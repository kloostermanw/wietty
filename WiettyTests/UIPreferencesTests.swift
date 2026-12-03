import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The active group moved into the store. Until the menu and the sidebar read it
/// there, `UIPreferences.selectedGroupId` forwards to the store, both ways, and
/// writes nothing of its own.
@Suite @MainActor struct UIPreferencesTests {
    @Test func theSelectionForwardsToTheStoreBothWays() {
        let fixture = SettingsFixture(config: WiettyConfigFile.temporary())
        let work = fixture.store.createGroup(named: "Work")
        let home = fixture.store.createGroup(named: "Home")

        fixture.preferences.selectedGroupId = work.id
        #expect(fixture.store.selectedGroupId == work.id)

        fixture.store.selectedGroupId = home.id
        #expect(fixture.preferences.selectedGroupId == home.id)

        fixture.preferences.selectedGroupId = nil
        #expect(fixture.store.selectedGroupId == nil)
    }

    @Test func thePreferencesNeitherOwnNorWriteTheSelection() {
        let fixture = SettingsFixture(config: WiettyConfigFile.temporary())
        let work = fixture.store.createGroup(named: "Work")
        fixture.preferences.selectedGroupId = work.id

        #expect(!fixture.preferences.ownedKeys.contains(SettingsKeys.selectedGroup))
        #expect(!fixture.preferences.settingsPairs.map(\.key).contains(SettingsKeys.selectedGroup))
        #expect(fixture.store.ownedKeys.contains(SettingsKeys.selectedGroup))
        #expect(fixture.store.settingsPairs.contains {
            $0.key == SettingsKeys.selectedGroup && $0.value == work.id.uuidString
        })
    }
}
