import Foundation
import Observation

/// The window's own sentence for its alert: libghostty's setup error, the window's
/// own settings file failing (`UIPreferences.failure`), the server that did not come up
/// (`ServerRuntime.failure`, after the launch's sentence), the server's setup error once
/// it arrives, and
/// "Select a terminal first, then pick a prompt template.". The frontend's, held here
/// and sent nowhere. The server's other failures reach the alert as the local store's
/// notices (`ActionAlert.shown`).
@MainActor
@Observable
final class WindowNotice {
    var sentence: String?

    /// The sentence at launch: the setup error and the settings failure, in that
    /// order, each when present, joined by a blank line, so neither hides the other.
    static func atLaunch(setupError: String?, settingsFailure: String?) -> String? {
        let parts = [setupError, settingsFailure].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// The server's setup error arrived with the local store's `settings`, after the
    /// launch's sentence (`join`).
    func serverSetupErrorArrived(_ error: String?) {
        join(error)
    }

    /// No server came up (`ServerRuntime.failure`), which is known only after the
    /// launch's sentence was made, once the wait has ended (`join`).
    func serverFailed(_ failure: String?) {
        join(failure)
    }

    /// A sentence known after the launch: with nothing shown it is the sentence, and a
    /// sentence still shown is kept, with this one joined to it by a blank line (as
    /// `atLaunch` joins), unless it already says it. Nil or empty changes nothing.
    private func join(_ later: String?) {
        guard let later, !later.isEmpty else { return }
        guard let shown = sentence, !shown.isEmpty else {
            sentence = later
            return
        }
        if !shown.contains(later) { sentence = shown + "\n\n" + later }
    }

    /// The window's settings changed their failure after launch: a sentence is shown,
    /// and nil (a save that succeeded) leaves the alert as it is.
    func settingsFailed(_ failure: String?) {
        if let failure { sentence = failure }
    }
}
