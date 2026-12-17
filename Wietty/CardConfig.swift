import Foundation
import WiettyShared

/// What a card draws of its workspace's entry of the `config` part, and nothing
/// else of it.
///
/// The card compares this and not the entry, so an edit of a process, an agent, the
/// shell init lines or the lines that wait for approval, which the part carries for
/// the Edit page and the approval sheet, does not draw the card again and close an
/// open menu.
struct CardConfig: Equatable, Sendable {
    /// Whether the workspace writes a `wietty.json`: whether the menu offers to turn
    /// sync on.
    let sync: Bool
    /// The file changed on disk and waits to be applied: the orange marker.
    let changed: Bool
    /// Some of its lines wait for approval: the shield marker. Which lines, and how
    /// many, are the sheet's to read from the entry.
    let pending: Bool
    /// Why the file cannot be read, or nil: the yellow marker.
    let error: String?

    /// Nil without an entry: a store with no `config` part (a Mac of 2.3.0), or a
    /// workspace it does not list. That is unknown, not "sync off", so a card with no
    /// config draws no marker and offers no Enable config sync.
    static func make(_ entry: WorkspaceConfigState?) -> CardConfig? {
        entry.map {
            CardConfig(sync: $0.sync, changed: $0.changed, pending: !$0.pending.isEmpty, error: $0.error)
        }
    }
}

/// One marker of a card's header that comes from its `config`.
enum CardMarker: Hashable, Sendable {
    /// `wietty.json` changed on disk: a click applies it.
    case changed
    /// Some of its lines wait for approval: a click opens them.
    case approval
    /// The file cannot be read, for this reason. No click.
    case error(String)
}

extension WorkspaceCardView {
    /// The markers a card draws after its name, in the order they are drawn, before
    /// the red `!` of the checks.
    static func markers(_ config: CardConfig?) -> [CardMarker] {
        guard let config else { return [] }
        var markers: [CardMarker] = []
        if config.changed { markers.append(.changed) }
        if config.pending { markers.append(.approval) }
        if let error = config.error { markers.append(.error(error)) }
        return markers
    }
}
