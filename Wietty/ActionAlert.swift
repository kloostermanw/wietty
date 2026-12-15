import Foundation
import WiettyShared

/// What the window's one alert says.
///
/// Four things reach it. The window's own sentence (`WindowNotice`) and a notice of
/// the server (one of the local store's `notices`) are a sentence each, which is the
/// alert's title with nothing under it, as it always was. The window's question
/// (`WindowNotice.choice`) is a sentence too, drawn with its two buttons instead of OK. An action that has a method
/// (one of a section's six, or the refresh of git state) throws a `ControlError`,
/// whichever section it was for, and the alert then names what was tried and where as
/// its title, with the reason under it in the words of whoever gave it: the Mac that
/// serves, or the store for a request that timed out or lost its connection.
struct ActionAlert: Equatable {
    let title: String
    /// Nil draws the title alone.
    let message: String?

    /// A sentence: the window's own, or a notice's.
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

    /// The alert to show and where it came from, or nil for none. In this order: the
    /// window's own sentence, the window's question (`choice`), the first of the local
    /// store's notices (the oldest, as the state lists them) whose id is not in
    /// `dismissed`, and the failure of an awaited action. Each waits behind the ones before it and is shown once they
    /// have been dismissed (`afterDismissing`).
    ///
    /// One failure waits at most: a second awaited action that fails before the
    /// first one's alert was shown or dismissed takes its place, and the first is
    /// never shown.
    ///
    /// - Parameter notices: the local store's `notices`, empty while it has none.
    /// - Parameter dismissed: the notices this window has dismissed and the state
    ///   still lists, so a slow or refused `notice.dismiss` does not put the same
    ///   alert up again.
    static func shown(window: String?, choice: WindowChoice? = nil, notices: [ServerNotice],
                      dismissed: Set<UUID>, failure: ActionAlert?) -> ShownAlert? {
        if let window { return ShownAlert(alert: local(window), source: .window) }
        if let choice { return ShownAlert(alert: local(choice.sentence), source: .choice(choice)) }
        if let notice = notices.first(where: { !dismissed.contains($0.id) }) {
            return ShownAlert(alert: local(notice.message), source: .notice(notice.id))
        }
        return failure.map { ShownAlert(alert: $0, source: .failure) }
    }

    /// What is left of the four sources once the alert `dismissed` has been
    /// dismissed: the source it came from is emptied, and the others are left as they
    /// are. A notice is emptied by adding its id to the window's set, and the answer
    /// names it in `dismissNotice`, to be sent to the server once.
    ///
    /// By the alert that was shown and not by "whatever is showing", because
    /// SwiftUI dismisses an alert twice for one press of a button: the button's action
    /// runs, and `isPresented` is set to false as well. The second call finds the
    /// source of `dismissed` empty already and changes nothing (and names no notice
    /// to send), so what waited behind it is still there to be shown.
    static func afterDismissing(_ dismissed: ShownAlert, window: String?, choice: WindowChoice? = nil,
                                dismissedNotices: Set<UUID>, failure: ActionAlert?) -> AlertDismissal {
        var left = AlertDismissal(window: window, dismissedNotices: dismissedNotices, failure: failure,
                                  dismissNotice: nil, choice: choice)
        switch dismissed.source {
        case .window:
            if let window, local(window) == dismissed.alert { left.window = nil }
        case .choice(let asked):
            if choice == asked { left.choice = nil }
        case .notice(let id):
            if left.dismissedNotices.insert(id).inserted { left.dismissNotice = id }
        case .failure:
            if failure == dismissed.alert { left.failure = nil }
        }
        return left
    }

    /// The window's dismissed notices, less every id the state no longer lists, so
    /// the set does not grow. Kept as it is with no `notices` part, which lists
    /// nothing and so says nothing of what is gone.
    static func pruned(_ dismissed: Set<UUID>, to notices: [ServerNotice]?) -> Set<UUID> {
        guard let notices else { return dismissed }
        return dismissed.intersection(notices.map(\.id))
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

/// Which of the four sources an alert on screen came from.
enum AlertSource: Equatable {
    case window
    /// The window's question, drawn with its two buttons.
    case choice(WindowChoice)
    case notice(UUID)
    case failure
}

/// An alert to show, with the source a dismissal empties.
struct ShownAlert: Equatable {
    let alert: ActionAlert
    let source: AlertSource
}

/// The four sources after a dismissal (`ActionAlert.afterDismissing`).
struct AlertDismissal: Equatable {
    var window: String?
    var dismissedNotices: Set<UUID>
    var failure: ActionAlert?
    /// The notice this dismissal took, to be sent as `notice.dismiss`. Nil for any
    /// other source, and for a notice this window had dismissed already.
    var dismissNotice: UUID?
    var choice: WindowChoice? = nil
}

/// The alert that is up, and the two halves of one press of a button (OK, or either
/// button of the window's question).
///
/// SwiftUI dismisses an alert twice for one press: the button's action runs, and
/// `isPresented` is set to false as well, in either order. Between the two the window
/// may already have put up the next alert (`show`), so the half that arrives second
/// must not be taken for a dismissal of that one, which nobody has seen. Each half
/// answers the alert to dismiss, or nil when it is the second half of a press the
/// other half already answered. A plain box: nothing is drawn from it.
@MainActor
final class PresentedAlert {
    private enum Half { case button, binding }

    /// The alert that is up, as the window last put it up.
    private(set) var alert: ShownAlert?
    /// The first half of a press, waiting for the second.
    private var firstHalf: (alert: ShownAlert, by: Half)?

    /// The window puts `shown` up, or nil for none.
    func show(_ shown: ShownAlert?) {
        alert = shown
    }

    /// A button of `shown` was pressed. Nil when the binding's half of the same press
    /// came first and dismissed it already. What the button does besides dismissing
    /// (Keep, Restart Server) is the button's own and runs once either way.
    func dismissedByButton(_ shown: ShownAlert) -> ShownAlert? {
        if let first = firstHalf, first.by == .binding, first.alert == shown {
            firstHalf = nil
            return nil
        }
        firstHalf = (shown, .button)
        if alert == shown { alert = nil }
        return shown
    }

    /// `isPresented` was set to false, which names no alert. Nil when it is the second
    /// half of a press whose button came first, whatever is up by now; otherwise the
    /// alert that is up.
    func dismissedByBinding() -> ShownAlert? {
        if let first = firstHalf, first.by == .button {
            firstHalf = nil
            return nil
        }
        guard let shown = alert else { return nil }
        alert = nil
        firstHalf = (shown, .binding)
        return shown
    }
}
