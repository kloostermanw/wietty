import Foundation
import Observation

/// The window's own sentence for its alert: libghostty's setup error, the window's
/// own settings file failing (`UIPreferences.failure`), the server that could not be
/// started (`ServerRuntime.failure`), the server's setup error once it arrives, and
/// "Select a terminal first, then pick a prompt template.". The frontend's, held here
/// and sent nowhere. The server's other failures reach the alert as the local store's
/// notices (`ActionAlert.shown`).
@MainActor
@Observable
final class WindowNotice {
    var sentence: String?

    /// The sentence at launch: the setup error, the settings failure and the server's
    /// failure, in that order, each when present, joined by blank lines, so none hides
    /// another.
    static func atLaunch(setupError: String?, settingsFailure: String?, serverFailure: String?) -> String? {
        let parts = [setupError, settingsFailure, serverFailure].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// The server's setup error arrived with the local store's `settings`, after the
    /// launch's sentence: with nothing shown it is the sentence, and a sentence still
    /// shown is kept, with this one joined to it by a blank line (as `atLaunch` joins),
    /// unless it already says it. Nil or empty changes nothing.
    func serverSetupErrorArrived(_ error: String?) {
        guard let error, !error.isEmpty else { return }
        guard let shown = sentence, !shown.isEmpty else {
            sentence = error
            return
        }
        if !shown.contains(error) { sentence = shown + "\n\n" + error }
    }

    /// The window's settings changed their failure after launch: a sentence is shown,
    /// and nil (a save that succeeded) leaves the alert as it is.
    func settingsFailed(_ failure: String?) {
        if let failure { sentence = failure }
    }
}
