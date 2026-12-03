import Foundation
import os
import WiettyShared

/// Sends `terminal.clear_attention` for a key typed in a pane, at most once per bell for
/// each row.
///
/// A key typed in the pane answers whatever bell the row it shows rang, so the row's flag
/// comes down (and a `done` or `error` status is acknowledged) without a click on the row
/// first. A key is reported for every keystroke, so a request is not sent per key: one is
/// out from its send until it answers or throws. A response follows the state it caused,
/// so once it returned the store shows the row quiet, later keys find nothing to send,
/// and a new bell finds the row free.
///
/// It is not a section action and never goes through `SectionBusy`: a typed key is never
/// refused, and it never makes a section busy.
@MainActor
final class TypedKeyAttention {
    private static let log = Logger(subsystem: "eu.kloosterman.wietty", category: "typed-key")

    private let send: @MainActor (RowAddress) async throws -> Void
    /// Rows a request is in flight for.
    private var out: Set<RowAddress> = []

    init(send: @escaping @MainActor (RowAddress) async throws -> Void) {
        self.send = send
    }

    /// Whether a row asks for a request: a flag is up, or a status the server
    /// acknowledges on a key (`done`, `error`).
    private static func isLoud(_ row: TerminalRow) -> Bool {
        row.needsAttention || row.status?.state == .done || row.status?.state == .error
    }

    /// A key was typed in surface `id`. The pane that has the surface says which row it
    /// answers: for a terminal of this Mac, the row of the local state that has the
    /// pane's session (`LocalRows.find`), whatever is selected; for one of another Mac,
    /// the selected row of another Mac, the one the pane shows. A surface no pane has
    /// (one of the core's, never shown) answers nothing here.
    ///
    /// - Parameter workspaces: the state of a section.
    func typed(inSurface id: String, panes: TerminalPanes?, selection: PaneSelection,
               workspaces: (SectionSource) -> [Workspace]) {
        guard let ref = panes?.pane(ofSurface: id)?.ref else { return }
        switch ref.source {
        case .local:
            guard let found = LocalRows.find(session: ref.session, in: workspaces(.local)) else { return }
            typed(in: .local(found.row.id), current: found.row)
        case .connection:
            guard case let .row(address) = selection, address.connection != nil else { return }
            typed(in: address, current: SelectedRow.find(address.terminal, in: workspaces(address.source))?.row)
        }
    }

    /// A key was typed in the pane showing `row`, whose state is `current` (nil when no
    /// state has it).
    func typed(in row: RowAddress, current: TerminalRow?) {
        guard let current, Self.isLoud(current), out.insert(row).inserted else { return }
        let send = send
        Task { [weak self] in
            do {
                try await send(row)
            } catch {
                Self.log.error("clear_attention failed: \(String(describing: error), privacy: .public)")
            }
            self?.out.remove(row)
        }
    }
}
