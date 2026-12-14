import Foundation
import Observation

/// The window's own sentence for its alert: libghostty's setup error, the window's
/// own settings file failing (`UIPreferences.failure`), and "Select a terminal first,
/// then pick a prompt template.". The frontend's, held here and sent nowhere. The
/// server's failures reach the alert as the local store's notices (`ActionAlert.shown`).
@MainActor
@Observable
final class WindowNotice {
    var sentence: String?

    /// The sentence at launch: the setup error and the settings failure, each when
    /// present, joined by a blank line, so neither hides the other.
    static func atLaunch(setupError: String?, settingsFailure: String?) -> String? {
        let parts = [setupError, settingsFailure].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// The window's settings changed their failure after launch: a sentence is shown,
    /// and nil (a save that succeeded) leaves the alert as it is.
    func settingsFailed(_ failure: String?) {
        if let failure { sentence = failure }
    }
}
