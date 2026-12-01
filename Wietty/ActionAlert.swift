import Foundation
import WiettyShared

/// What the window's one alert for a failed action says.
///
/// Two things reach it. A local action that has no method on the control channel yet
/// reports in `ProjectStore.lastError`, a sentence, which is the alert's title with
/// nothing under it, as it always was. One of the six awaited actions throws a
/// `ControlError`, and the alert then names what was tried and where as its title,
/// with the reason under it in the words of whoever gave it: the other Mac, or the
/// store for a request that timed out or lost its connection.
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
        case .activate: return "Could not show the terminal"
        case .restart: return "Could not restart the terminal"
        case .stop: return "Could not stop the terminal"
        case .close: return "Could not close the terminal"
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
    /// it did when it was the only source, and the failure of an awaited action
    /// after it has been dismissed.
    static func shown(lastError: String?, failure: ActionAlert?) -> ActionAlert? {
        lastError.map(local) ?? failure
    }
}
