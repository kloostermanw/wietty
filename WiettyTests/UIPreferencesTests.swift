import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The selected group is the store's (D3): `UIPreferences` has none, and neither
/// owns nor writes `selected-group`. A window selects a group through its section's
/// store, over the control channel (`group.select`).
@Suite @MainActor struct UIPreferencesTests {
    @Test func thePreferencesNeitherOwnNorWriteTheSelection() {
        let fixture = SettingsFixture(config: WiettyConfigFile.temporary())
        let work = fixture.store.createGroup(named: "Work")
        fixture.store.selectedGroupId = work.id

        #expect(!fixture.preferences.ownedKeys.contains(SettingsKeys.selectedGroup))
        #expect(!fixture.preferences.settingsPairs.map(\.key).contains(SettingsKeys.selectedGroup))
        #expect(fixture.store.ownedKeys.contains(SettingsKeys.selectedGroup))
        #expect(fixture.store.settingsPairs.contains {
            $0.key == SettingsKeys.selectedGroup && $0.value == work.id.uuidString
        })
    }
}
