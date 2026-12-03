import Foundation
import Observation
import WiettyCore

/// Tracks which sidebar sections are collapsed: Local and every remote connection.
/// Backed by an `@Observable` stored property so toggling one triggers SwiftUI view
/// invalidation; changes are also persisted to `UserDefaults` so collapse survives
/// relaunch.
///
/// A section passes `"local"` or `"remote-<connectionId>"`. Collapsing a whole
/// section is a preference of the Mac doing the viewing. A workspace card's collapse
/// is not here: it is the serving Mac's, shared by every viewer, and a card draws
/// `Workspace.collapsed` from its store (D1).
@MainActor
@Observable
final class SectionCollapseState {
    private var map: [String: Bool]
    @ObservationIgnored private let defaults: UserDefaults
    /// The `UserDefaults` key the map is stored under.
    static let storageKey = "wietty.sidebar.collapsed"
    /// The prefix of the entries this map once kept for the cards of other Macs,
    /// which are dropped when the map is read.
    private static let cardPrefix = "remote-card-"

    init(defaults: UserDefaults = TestHost.defaults) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: Self.storageKey) as? [String: Bool] ?? [:]
        let sections = stored.filter { !$0.key.hasPrefix(Self.cardPrefix) }
        map = sections
        if sections.count != stored.count {
            defaults.set(sections, forKey: Self.storageKey)
        }
    }

    /// Whether the section `k` is collapsed. A section nobody has toggled is open.
    func isCollapsed(_ k: String) -> Bool { map[k] ?? false }

    func setCollapsed(_ k: String, _ value: Bool) {
        map[k] = value
        defaults.set(map, forKey: Self.storageKey)
    }
}
