import Foundation
import WiettyShared

/// What the server does with a profile `terminal.set_profile` brought: applies it to the
/// terminals' models, then saves it for the next start (`TerminalProfileFile`).
///
/// A save that fails leaves the profile applied and raises one notice, since nobody
/// waits for it: the window's request has already been answered.
@MainActor
package final class TerminalProfileKeeper {
    private let file: TerminalProfileFile
    private let apply: @MainActor (TerminalProfile) -> Void
    private let raise: @MainActor (String) -> Void

    /// - Parameters:
    ///   - apply: hands the profile to every open model and to those opened later.
    ///   - raise: says a failure nobody waits for (the store's notices).
    package init(file: TerminalProfileFile, apply: @escaping @MainActor (TerminalProfile) -> Void,
                 raise: @escaping @MainActor (String) -> Void) {
        self.file = file
        self.apply = apply
        self.raise = raise
    }

    /// Applies `profile`, then writes `settings`, the same profile as it arrived.
    package func set(_ profile: TerminalProfile, as settings: TerminalProfileSettings) {
        apply(profile)
        do {
            try file.write(settings)
        } catch {
            raise("Could not save the terminal profile: \(error.localizedDescription)")
        }
    }
}
