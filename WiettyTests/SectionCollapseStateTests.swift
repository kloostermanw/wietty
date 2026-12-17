import Testing
import Foundation
@testable import Wietty

@MainActor
@Suite struct SectionCollapseStateTests {
    @Test func persistsPerKey() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let s = SectionCollapseState(defaults: defaults)
        #expect(s.isCollapsed("local") == false)
        s.setCollapsed("local", true)
        #expect(s.isCollapsed("local") == true)
        #expect(SectionCollapseState(defaults: defaults).isCollapsed("local") == true)
    }

    /// A card's collapse is the serving Mac's now (D1), so the entries this map once
    /// kept for the cards of other Macs are dropped when it is read, and the sections'
    /// entries stay.
    @Test func noLongerHoldsCards() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let card = "remote-card-\(UUID().uuidString)-\(UUID().uuidString)"
        let section = "remote-\(UUID().uuidString)"
        defaults.set([card: false, section: true, "local": true], forKey: SectionCollapseState.storageKey)
        let state = SectionCollapseState(defaults: defaults)
        #expect(state.isCollapsed(section))
        #expect(state.isCollapsed("local"))
        #expect(defaults.dictionary(forKey: SectionCollapseState.storageKey) as? [String: Bool]
            == [section: true, "local": true])
        state.setCollapsed("local", false)
        #expect(defaults.dictionary(forKey: SectionCollapseState.storageKey)?[card] == nil)
    }
}
