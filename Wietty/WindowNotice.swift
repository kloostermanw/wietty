import Foundation
import Observation

/// The window's own sentence for its alert: libghostty's setup error, the window's
/// own settings file failing (`UIPreferences.failure`), the server that did not come up
/// (`ServerRuntime.failure`, after the launch's sentence), the server's setup error once
/// it arrives, and
/// "Select a terminal first, then pick a prompt template.", and the window's one
/// question (`choice`): a server from another build (`ServerMismatch`). The frontend's,
/// held here and sent nowhere. The server's other failures reach the alert as the local
/// store's notices (`ActionAlert.shown`).
///
/// Owned by the app rather than by `ContentView`, because the app menu's Quit and Stop
/// Server says a refused stop in it, and a scene's `commands` cannot reach a view's
/// `@State`.
@MainActor
@Observable
final class WindowNotice {
    var sentence: String?
    /// The question the alert asks with two buttons, after `sentence` and before the
    /// server's notices. Answering it, with either button, clears it
    /// (`ActionAlert.afterDismissing`).
    var choice: WindowChoice?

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
    /// launch's sentence was made, once the wait has ended (`join`). Also a restart of
    /// the server that failed, and a refused stop (`ServerControl`).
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

/// Whether the server's setup error is said now, as a pure step of the window's
/// `onChange` of the local store's connection and its error.
///
/// Said once per error: a drop keeps what was said, so a reconnect to a server with the
/// same error says nothing. A connected server with no error clears it, so the error
/// coming back after that is said again.
enum ServerSetupErrorStep {
    /// What the window's `onChange` is keyed on, so a change of the connection alone
    /// (a server that comes back with no error) is a step too.
    struct Seen: Equatable {
        let connected: Bool
        /// The setup error of the connected server's `settings`, nil while not connected.
        let error: String?
    }

    /// - Parameter stackError: `TerminalStack.setupError`. The server's is said only when
    ///   it is what that says (no failure of the window's own comes first).
    /// - Parameter said: the error already said.
    /// - Returns: the sentence to say, or nil, and the new value of `said`.
    static func step(_ seen: Seen, stackError: String?, said: String?)
        -> (say: String?, said: String?) {
        guard seen.connected else { return (nil, said) }
        guard let error = seen.error else { return (nil, nil) }
        guard stackError == error, said != error else { return (nil, said) }
        return (error, error)
    }
}

/// A question of the window's alert with two buttons: `confirm` acts, `cancel` leaves
/// things as they are and is the default button, so Return never confirms by accident.
/// `build` is the server build it asks about, which Keep remembers.
struct WindowChoice: Equatable {
    let sentence: String
    let build: String
    var confirm: String = ServerMismatch.restart
    var cancel: String = ServerMismatch.keep

    /// The question for a server of build `build` that has `terminals` open terminals.
    static func mismatch(build: String, terminals: Int) -> WindowChoice {
        WindowChoice(sentence: ServerMismatch.sentence(terminals: terminals), build: build)
    }
}
