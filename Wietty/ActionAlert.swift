import Foundation
import WiettyShared

/// What the window's one alert for a failed action says.
///
/// Two things reach it. A local action that has no method on the control channel yet
/// reports in `ProjectStore.lastError`, a sentence, which is the alert's title with
/// nothing under it, as it always was. An action that has a method (one of a
/// section's six, or the refresh of git state) throws a `ControlError`, whichever
/// section it was for, and the alert then names what was tried and where as its
/// title, with the reason under it in the words of whoever gave it: the Mac that
/// serves, or the store for a request that timed out or lost its connection.
struct ActionAlert: Equatable {
    let title: String
    /// Nil draws the title alone.
    let message: String?

    /// A sentence from `ProjectStore.lastError`.
    static func local(_ text: String) -> ActionAlert {
        ActionAlert(title: text, message: nil)
    }

    /// One of the six actions threw.
    ///
    /// - Parameter section: the name of the connection the action was for. Nil for
    ///   this Mac's own section, which the title then does not name.
    ///
    /// Nil for an action that was not started because its section was busy: nothing
    /// failed, and the press does nothing.
    static func failed(_ action: SectionAction, on section: String?, error: any Error) -> ActionAlert? {
        if let failure = error as? SectionActionFailure, failure == .busy { return nil }
        let title = section.map { "\(what(action)) on \($0)" } ?? what(action)
        guard let error = error as? ControlError else {
            return ActionAlert(title: title, message: error.localizedDescription)
        }
        return ActionAlert(title: title, message: reason(error))
    }

    /// What was tried, as the start of the title.
    static func what(_ action: SectionAction) -> String {
        switch action {
        case .openTerminal: return "Could not open a terminal"
        case .openClaude: return "Could not open Claude"
        case .openAgent: return "Could not start the agent"
        case .activate: return "Could not show the terminal"
        case .restart: return "Could not restart the terminal"
        case .stop: return "Could not stop the terminal"
        case .close: return "Could not close the terminal"
        case .rename: return "Could not rename the terminal"
        case .sendText: return "Could not type the prompt"
        case .refreshGit: return "Could not refresh git status"
        }
    }

    /// The reason, as it was given. The server words its own errors, and the store
    /// words `timeout` and `connection-lost`, so the message is shown as it is. Only
    /// an error that came with no words gets some here, which name its code so that
    /// it can be looked up.
    static func reason(_ error: ControlError) -> String {
        let message = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard message.isEmpty else { return message }
        return error.code.isEmpty ? "No reason was given." : "No reason was given (\(error.code))."
    }

    /// The alert to show, or nil for none. A sentence in `lastError` goes first, as
    /// it did when it was the only source. The failure of an awaited action waits
    /// behind it and is shown once that sentence has been dismissed
    /// (`afterDismissing`).
    ///
    /// One failure waits at most: a second awaited action that fails before the
    /// first one's alert was shown or dismissed takes its place, and the first is
    /// never shown.
    static func shown(lastError: String?, failure: ActionAlert?) -> ActionAlert? {
        lastError.map(local) ?? failure
    }

    /// What is left of the two sources once the alert `dismissed` has been
    /// dismissed: the source it came from is emptied, and the other is left as it
    /// is.
    ///
    /// By the alert that was shown and not by "whatever is showing", because
    /// SwiftUI dismisses an alert twice for one press of OK: the button's action
    /// runs, and `isPresented` is set to false as well. The second call finds the
    /// source of `dismissed` empty already and changes nothing, so a failure that
    /// waited behind a local sentence is still there to be shown.
    static func afterDismissing(_ dismissed: ActionAlert, lastError: String?,
                                failure: ActionAlert?) -> (lastError: String?, failure: ActionAlert?) {
        if let lastError, local(lastError) == dismissed { return (nil, failure) }
        if failure == dismissed { return (lastError, nil) }
        return (lastError, failure)
    }

    /// Whether the failure of an awaited action is worth an alert. Not when the user
    /// brought it about themselves:
    /// - the store that failed is no longer the one the controller holds for its
    ///   connection, because the connection was removed or edited, which stops the
    ///   store and fails what it had in flight;
    /// - the header's Reconnect was pressed under the action (`SectionBusy.abandon`),
    ///   and the failure is the `connection-lost` that press causes. Any other error
    ///   of an abandoned action is still reported.
    static func reports(_ error: any Error, storeIsCurrent: Bool, abandoned: Bool) -> Bool {
        guard storeIsCurrent else { return false }
        if abandoned, (error as? ControlError)?.code == "connection-lost" { return false }
        return true
    }
}

/// The alert that is up, remembered for a dismissal that does not say which alert it
/// dismisses (`isPresented` set to false). A plain box: nothing is drawn from it.
@MainActor
final class PresentedAlert {
    var alert: ActionAlert?

    /// The alert that is up, once: a second dismissal finds none.
    func take() -> ActionAlert? {
        defer { alert = nil }
        return alert
    }
}
