import Foundation
import Observation
import WiettyShared

/// The failures the server reports that nobody waits for: a settings file that could
/// not be read at launch, a save on the `didSet` path that failed, a workspace's
/// `wietty.json` that could not be rewritten for a caller with nobody to tell, and the
/// reporting entry points (`openTerminal`, `activate`, `closeTerminal`,
/// `restartTerminal`). Each is one `ServerNotice`, shown until it is dismissed.
///
/// A sentence equal to one that is open raises nothing, so a failure that repeats
/// (every save while the file stays unwritable) is one notice, not a pile of them.
/// The list holds at most `limit`: raising another drops the oldest. Nothing is
/// persisted, a notice lives as long as the process.
@MainActor
@Observable
package final class ServerNotices {
    package static let limit = 20

    /// The open notices, oldest first.
    package private(set) var notices: [ServerNotice] = []

    /// The sentences of the open notices, in order.
    package var messages: [String] { notices.map(\.message) }

    package init() {}

    /// Appends a notice for `message` and answers its id.
    ///
    /// Nil when an equal sentence is open, and nothing is raised then.
    @discardableResult
    package func raise(_ message: String) -> UUID? {
        guard !notices.contains(where: { $0.message == message }) else { return nil }
        let notice = ServerNotice(id: UUID(), message: message)
        var next = notices
        next.append(notice)
        if next.count > Self.limit { next.removeFirst(next.count - Self.limit) }
        notices = next
        return notice.id
    }

    /// Removes the notice with `id`. An id that is not open changes nothing.
    package func dismiss(id: UUID) {
        guard notices.contains(where: { $0.id == id }) else { return }
        notices.removeAll { $0.id == id }
    }

    /// Puts the list back to an earlier value of `notices` (a refused change).
    package func restore(_ earlier: [ServerNotice]) {
        guard earlier != notices else { return }
        notices = earlier
    }
}
