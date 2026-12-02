import Foundation
import os
import WiettyShared

/// Sends `terminal.clear_attention` for a key typed in a pane, at most once per bell for
/// each row.
///
/// A key typed in the pane answers whatever bell the row it shows rang, so the row's flag
/// comes down (and a `done` or `error` status is acknowledged) without a click on the row
/// first. A key is reported for every keystroke, so a request is not sent per key: one is
/// out from its send until a state of the row shows neither a flag nor a `done` or `error`
/// status, or until the send throws.
///
/// It is not a section action and never goes through `SectionBusy`: a typed key is never
/// refused, and it never makes a section busy.
@MainActor
final class TypedKeyAttention {
    private static let log = Logger(subsystem: "eu.kloosterman.wietty", category: "typed-key")

    private let send: @MainActor (RowAddress) async throws -> Void
    /// Rows a request is out for.
    private var out: Set<RowAddress> = []

    init(send: @escaping @MainActor (RowAddress) async throws -> Void) {
        self.send = send
    }

    /// Whether a row asks for a request: a flag is up, or a status the server
    /// acknowledges on a key (`done`, `error`).
    static func isLoud(_ row: TerminalRow) -> Bool {
        row.needsAttention || row.status?.state == .done || row.status?.state == .error
    }

    /// A key was typed in the pane showing `row`, whose state is `current` (nil when no
    /// state has it).
    func typed(in row: RowAddress, current: TerminalRow?) {
        guard let current, Self.isLoud(current) else {
            out.remove(row)
            return
        }
        guard out.insert(row).inserted else { return }
        let send = send
        Task { [weak self] in
            do {
                try await send(row)
            } catch {
                Self.log.error("clear_attention failed: \(String(describing: error), privacy: .public)")
                self?.out.remove(row)
            }
        }
    }

    /// The rows whose state shows a flag or an acknowledgeable status now. A row a request
    /// is out for that is not among them is free again, so its next bell sends one even
    /// when no key was typed while it was quiet.
    func settled(loud: Set<RowAddress>) {
        out.formIntersection(loud)
    }
}
