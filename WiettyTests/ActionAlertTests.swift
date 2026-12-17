import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// What the window's alert says of a failed action: what was tried and where as the
/// title, the reason in the words it came with as the text.
@Suite struct ActionAlertTests {
    private func alert(_ error: ControlError, _ action: SectionAction = .restart,
                       on section: String? = "Studio") -> ActionAlert? {
        ActionAlert.failed(action, on: section, error: error)
    }

    // MARK: Each code

    /// The server's four codes come with the server's own words, and the two the
    /// store makes with the store's. All are shown as they are.
    @Test(arguments: [
        ("not-found", "No terminal has that id."),
        ("invalid", "kind must be 'terminal' or 'claude'."),
        ("failed", "The shell could not be started: no such file."),
        ("unknown-method", "Unknown method."),
        ("timeout", "The request got no answer in time."),
        ("connection-lost", "The connection was lost before the request was answered."),
    ])
    func theReasonIsShownAsItWasGiven(_ code: String, _ message: String) {
        let alert = alert(ControlError(code: code, message: message))
        #expect(alert == ActionAlert(title: "Could not restart the terminal on Studio", message: message))
    }

    /// A code this client has never heard of is no different: the words are the
    /// server's to choose.
    @Test func anUnknownCodeIsShownWithItsWords() {
        #expect(alert(ControlError(code: "busy-elsewhere", message: "Try again later."))?.message
                == "Try again later.")
    }

    /// Words are trimmed, and an error that came with none still says something,
    /// with the code, which is all there is to look up.
    @Test func anErrorWithNoWordsNamesItsCode() {
        #expect(alert(ControlError(code: "failed", message: "  \n"))?.message
                == "No reason was given (failed).")
        #expect(alert(ControlError(code: "", message: ""))?.message == "No reason was given.")
        #expect(alert(ControlError(code: "failed", message: " The disk is full. \n"))?.message
                == "The disk is full.")
    }

    // MARK: The title

    @Test func theTitleSaysWhatWasTriedAndWhere() {
        let error = ControlError(code: "failed", message: "No.")
        let titles = SectionAction.allCases.map { alert(error, $0)?.title }
        #expect(titles == [
            "Could not open a terminal on Studio",
            "Could not open Claude on Studio",
            "Could not start the agent on Studio",
            "Could not show the terminal on Studio",
            "Could not restart the terminal on Studio",
            "Could not stop the terminal on Studio",
            "Could not close the terminal on Studio",
            "Could not rename the terminal on Studio",
            "Could not type the prompt on Studio",
            "Could not refresh git status on Studio",
        ])
    }

    /// This Mac's own section is not named.
    @Test func aSectionWithNoNameIsNotNamed() {
        #expect(alert(ControlError(code: "failed", message: "No."), .close, on: nil)?.title
                == "Could not close the terminal")
    }

    // MARK: What is no failure, and what is another kind

    /// A press that was not started because the section was busy shows nothing.
    @Test func aBusySectionShowsNoAlert() {
        #expect(ActionAlert.failed(.restart, on: "Studio", error: SectionActionFailure.busy) == nil)
    }

    private struct Odd: LocalizedError {
        var errorDescription: String? { "Something else went wrong." }
    }

    /// An error that is no `ControlError` is not dropped: it is described as it
    /// describes itself.
    @Test func anotherErrorIsShownAsItDescribesItself() {
        #expect(ActionAlert.failed(.stop, on: "Studio", error: Odd())
                == ActionAlert(title: "Could not stop the terminal on Studio",
                               message: "Something else went wrong."))
    }

    // MARK: Which failures are said

    private let lost = ControlError(code: "connection-lost", message: "The connection was lost.")
    private let refused = ControlError(code: "not-found", message: "No terminal has that id.")

    @Test func aFailureOfTheConnectionsOwnStoreIsReported() {
        #expect(ActionAlert.reports(refused, storeIsCurrent: true, abandoned: false))
        #expect(ActionAlert.reports(lost, storeIsCurrent: true, abandoned: false))
    }

    /// The connection was removed, or edited and given another store. That stops the
    /// old store and fails what it had in flight, which the user did themselves.
    @Test func aFailureOfAStoreThatWasRemovedOrReplacedIsNotReported() {
        #expect(!ActionAlert.reports(lost, storeIsCurrent: false, abandoned: false))
        #expect(!ActionAlert.reports(refused, storeIsCurrent: false, abandoned: false))
    }

    /// Reconnect under an action causes its lost connection, and only that: another
    /// error of the same action is news all the same.
    @Test func theLostConnectionOfAReconnectIsNotReported() {
        #expect(!ActionAlert.reports(lost, storeIsCurrent: true, abandoned: true))
        #expect(ActionAlert.reports(refused, storeIsCurrent: true, abandoned: true))
    }

    // MARK: The four sources

    private let failure = ActionAlert(title: "Could not close the terminal on Studio", message: "No.")
    private let first = ServerNotice(id: UUID(), message: "The settings file could not be read.")
    private let second = ServerNotice(id: UUID(), message: "The folder is gone.")
    private let sentence = "Select a terminal first, then pick a prompt template."

    private let choice = WindowChoice.mismatch(build: "a+b", terminals: 1)

    private func shown(window: String? = nil, choice: WindowChoice? = nil, notices: [ServerNotice] = [],
                       dismissed: Set<UUID> = [], failure: ActionAlert? = nil) -> ShownAlert? {
        ActionAlert.shown(window: window, choice: choice, notices: notices, dismissed: dismissed,
                          failure: failure)
    }

    /// The window's question goes after its sentence and before a notice and a failure,
    /// and is drawn as its sentence with the question as its source.
    @Test func theQuestionGoesAfterTheSentenceAndBeforeANotice() {
        #expect(shown(choice: choice) == ShownAlert(alert: .local(choice.sentence), source: .choice(choice)))
        #expect(shown(window: sentence, choice: choice)?.source == .window)
        #expect(shown(choice: choice, notices: [first], failure: failure)?.source == .choice(choice))
    }

    /// Answering the question empties it and leaves what waited behind it, which is
    /// shown next: a notice, then a failure.
    @Test func answeringTheQuestionLeavesTheNoticeAndTheFailure() {
        let asked = shown(choice: choice, notices: [first], failure: failure)!
        let after = ActionAlert.afterDismissing(asked, window: nil, choice: choice, dismissedNotices: [],
                                                failure: failure)
        #expect(after == AlertDismissal(window: nil, dismissedNotices: [], failure: failure, dismissNotice: nil,
                                        choice: nil))
        #expect(shown(choice: after.choice, notices: [first], failure: after.failure)?.source
                == .notice(first.id))
        // The second half of the same press finds it empty and changes nothing.
        let again = ActionAlert.afterDismissing(asked, window: nil, choice: after.choice, dismissedNotices: [],
                                                failure: after.failure)
        #expect(again == after)
    }

    /// A question put up in place of the one answered (another build) is not taken
    /// with it.
    @Test func answeringAQuestionLeavesANewerOne() {
        let newer = WindowChoice.mismatch(build: "c+d", terminals: 0)
        let after = ActionAlert.afterDismissing(ShownAlert(alert: .local(choice.sentence), source: .choice(choice)),
                                                window: nil, choice: newer, dismissedNotices: [], failure: nil)
        #expect(after.choice == newer)
    }

    /// Either button of the question is one press, as OK is: its two halves are taken
    /// once in either order, and the binding's late half leaves the notice put up after.
    @MainActor @Test func aPressOfEitherButtonOfTheQuestionIsTakenOnce() {
        let asked = ShownAlert(alert: .local(choice.sentence), source: .choice(choice))
        let next = ShownAlert(alert: .local(first.message), source: .notice(first.id))
        let byButton = PresentedAlert()
        byButton.show(asked)
        #expect(byButton.dismissedByButton(asked) == asked)
        byButton.show(next)
        #expect(byButton.dismissedByBinding() == nil)
        #expect(byButton.alert == next)
        let byBinding = PresentedAlert()
        byBinding.show(asked)
        #expect(byBinding.dismissedByBinding() == asked)
        #expect(byBinding.dismissedByButton(asked) == nil)
    }

    /// A sentence, of the window or of a notice, is drawn as it always was: as the
    /// title, with nothing under it.
    @Test func aLocalSentenceIsTheTitleAlone() {
        #expect(ActionAlert.local("The folder is gone.")
                == ActionAlert(title: "The folder is gone.", message: nil))
    }

    @Test func nothingToSayShowsNoAlert() {
        #expect(shown() == nil)
    }

    @Test func eitherSourceAloneIsShown() {
        #expect(shown(window: sentence) == ShownAlert(alert: .local(sentence), source: .window))
        #expect(shown(notices: [first])
                == ShownAlert(alert: .local(first.message), source: .notice(first.id)))
        #expect(shown(failure: failure) == ShownAlert(alert: failure, source: .failure))
    }

    /// The state lists the oldest notice first, and that one is shown first.
    @Test func theOldestNoticeIsShownFirst() {
        #expect(shown(notices: [first, second])?.source == .notice(first.id))
    }

    /// With two waiting, the window's sentence goes before a notice and a failure, and
    /// a notice before a failure.
    @Test func theLocalSentenceGoesFirst() {
        #expect(shown(window: sentence, notices: [first])?.source == .window)
        #expect(shown(window: sentence, failure: failure)?.source == .window)
        #expect(shown(notices: [first], failure: failure)?.source == .notice(first.id))
    }

    @Test func withAllThreeTheWindowsSentenceGoesFirst() {
        #expect(shown(window: sentence, notices: [first, second], failure: failure)?.source == .window)
    }

    /// A notice dismissed in this window is not shown again while the state still
    /// lists it: the next one is, and then the failure.
    @Test func aDismissedNoticeGivesWayToTheNextThenToTheFailure() {
        let notices = [first, second]
        #expect(shown(notices: notices, dismissed: [first.id], failure: failure)
                == ShownAlert(alert: .local(second.message), source: .notice(second.id)))
        #expect(shown(notices: notices, dismissed: [first.id, second.id], failure: failure)
                == ShownAlert(alert: failure, source: .failure))
        #expect(shown(notices: notices, dismissed: [first.id, second.id]) == nil)
    }

    // MARK: Dismissing

    private func left(_ dismissed: ShownAlert, window: String? = nil, notices: Set<UUID> = [],
                      failure: ActionAlert? = nil) -> AlertDismissal {
        ActionAlert.afterDismissing(dismissed, window: window, dismissedNotices: notices, failure: failure)
    }

    /// The window's sentence is emptied, and a notice and a failure are left.
    @Test func dismissingTheWindowsSentenceLeavesTheOthers() {
        let after = left(ShownAlert(alert: .local(sentence), source: .window),
                         window: sentence, failure: failure)
        #expect(after == AlertDismissal(window: nil, dismissedNotices: [], failure: failure, dismissNotice: nil))
    }

    /// A notice's id joins the window's set, and is to be sent once; the window's
    /// sentence (one that arrived after the alert) and the failure are left.
    @Test func dismissingANoticeLeavesTheOthers() {
        let after = left(ShownAlert(alert: .local(first.message), source: .notice(first.id)),
                         window: sentence, failure: failure)
        #expect(after == AlertDismissal(window: sentence, dismissedNotices: [first.id], failure: failure,
                                        dismissNotice: first.id))
    }

    @Test func dismissingTheFailureLeavesTheOthers() {
        let after = left(ShownAlert(alert: failure, source: .failure),
                         window: sentence, notices: [second.id], failure: failure)
        #expect(after == AlertDismissal(window: sentence, dismissedNotices: [second.id], failure: nil,
                                        dismissNotice: nil))
    }

    /// One press of OK dismisses twice: the button's action, and `isPresented` set
    /// to false. The second call must not take what waited behind the alert, which is
    /// then the alert that appears, and must not send a notice's dismissal again.
    @Test func dismissingTwiceLeavesTheAlertThatWaited() {
        let notices = [first]
        let windowAlert = shown(window: sentence, notices: notices, failure: failure)!
        var after = left(windowAlert, window: sentence, failure: failure)
        after = left(windowAlert, window: after.window, notices: after.dismissedNotices, failure: after.failure)
        #expect(after == AlertDismissal(window: nil, dismissedNotices: [], failure: failure, dismissNotice: nil))

        let noticeAlert = shown(notices: notices, failure: failure)!
        #expect(noticeAlert.source == .notice(first.id))
        after = left(noticeAlert, notices: after.dismissedNotices, failure: after.failure)
        #expect(after.dismissNotice == first.id)
        after = left(noticeAlert, notices: after.dismissedNotices, failure: after.failure)
        #expect(after == AlertDismissal(window: nil, dismissedNotices: [first.id], failure: failure,
                                        dismissNotice: nil))

        let failureAlert = shown(notices: notices, dismissed: after.dismissedNotices, failure: after.failure)!
        #expect(failureAlert == ShownAlert(alert: failure, source: .failure))
        after = left(failureAlert, notices: after.dismissedNotices, failure: after.failure)
        after = left(failureAlert, notices: after.dismissedNotices, failure: after.failure)
        #expect(after.failure == nil)
        #expect(shown(notices: notices, dismissed: after.dismissedNotices, failure: after.failure) == nil)
    }

    /// A sentence that replaced the one being dismissed is not taken with it.
    @Test func dismissingOneAlertLeavesANewerSentence() {
        let after = left(ShownAlert(alert: .local("An older sentence."), source: .window),
                         window: sentence, failure: failure)
        #expect(after.window == sentence)
        #expect(after.failure == failure)
    }

    /// One press of OK, the button first: the button's half names its alert, and the
    /// binding's half that follows names none.
    @MainActor @Test func aPressIsTakenOnceWhenTheButtonComesFirst() {
        let presented = PresentedAlert()
        let shown = ShownAlert(alert: .local("The folder is gone."), source: .window)
        presented.show(shown)
        #expect(presented.dismissedByButton(shown) == shown)
        #expect(presented.dismissedByBinding() == nil)
    }

    /// The binding's half first: it names the alert that is up, and the button's half
    /// that follows names none.
    @MainActor @Test func aPressIsTakenOnceWhenTheBindingComesFirst() {
        let presented = PresentedAlert()
        let shown = ShownAlert(alert: .local("The folder is gone."), source: .window)
        presented.show(shown)
        #expect(presented.dismissedByBinding() == shown)
        #expect(presented.dismissedByButton(shown) == nil)
    }

    /// A dismissal with no button press (if the system makes one) names the alert that
    /// is up, and does not swallow the next press.
    @MainActor @Test func aDismissalByTheBindingAloneNamesTheAlertThatIsUp() {
        let presented = PresentedAlert()
        let a = ShownAlert(alert: .local("A."), source: .window)
        let b = ShownAlert(alert: .local("B."), source: .window)
        presented.show(a)
        #expect(presented.dismissedByBinding() == a)
        presented.show(b)
        #expect(presented.dismissedByButton(b) == b)
        #expect(presented.dismissedByBinding() == nil)
    }

    /// The button dismissed A, the next alert B was put up, and only then did the
    /// binding's half of the same press arrive. It must not dismiss B, which nobody
    /// has seen, for every source B can be.
    @MainActor @Test(arguments: [0, 1, 2, 3])
    func theBindingsLateHalfLeavesTheNextAlert(_ kind: Int) {
        let presented = PresentedAlert()
        let a = ShownAlert(alert: .local("A."), source: .window)
        let b: ShownAlert = switch kind {
        case 0: ShownAlert(alert: .local("B."), source: .window)
        case 1: ShownAlert(alert: .local(first.message), source: .notice(first.id))
        case 2: ShownAlert(alert: .local(choice.sentence), source: .choice(choice))
        default: ShownAlert(alert: failure, source: .failure)
        }
        presented.show(a)
        #expect(presented.dismissedByButton(a) == a)
        presented.show(b)
        #expect(presented.dismissedByBinding() == nil)
        #expect(presented.alert == b)
    }

    // MARK: The dismissed set

    /// An id the state no longer lists is dropped, so the set does not grow.
    @Test func theDismissedSetKeepsOnlyWhatTheStateLists() {
        let gone = UUID()
        #expect(ActionAlert.pruned([first.id, gone], to: [first, second]) == [first.id])
        #expect(ActionAlert.pruned([first.id, gone], to: []) == [])
    }

    /// With no `notices` part (the local store has not had its first state), nothing
    /// is listed and nothing is known to be gone.
    @Test func withNoNoticesPartTheDismissedSetIsKept() {
        #expect(ActionAlert.pruned([first.id], to: nil) == [first.id])
    }

    // MARK: In the window

    /// A dismissal of a notice, twice as SwiftUI makes it, sends one `notice.dismiss`
    /// on the local store, for that notice.
    @MainActor @Test func dismissingANoticeSendsNoticeDismissOnce() async throws {
        let served = await ServedStore.local()
        await served.send(notices: [first, second])
        let requests = SectionRequests()
        let window = WindowNotice()
        var dismissed: Set<UUID> = []
        var failure: ActionAlert? = nil
        let alert = try #require(ActionAlert.shown(window: window.sentence, notices: served.store.notices ?? [],
                                                   dismissed: dismissed, failure: failure))
        let task = ContentView.dismissAlert(alert, window: window, dismissedNotices: &dismissed,
                                            failure: &failure, local: served.store, requests: requests)
        let again = ContentView.dismissAlert(alert, window: window, dismissedNotices: &dismissed,
                                             failure: &failure, local: served.store, requests: requests)
        #expect(again == nil)
        let request = await served.request(1)
        served.answer(request)
        await task?.value
        let sent = served.requests.filter { $0.method == ControlMethod.noticeDismiss }
        #expect(sent.count == 1)
        #expect(sent.first?.params == String(decoding: try ControlJSON.encode(NoticeParams(notice: first.id)),
                                             as: UTF8.self))
        #expect(dismissed == [first.id])
    }

    /// The race of one press in the window: OK on notice A, notice B put up before
    /// the binding's half arrives, then that half. B stays: its id is not dismissed,
    /// and A's `notice.dismiss` is the only one sent.
    @MainActor @Test func aLateDismissalLeavesTheNextNoticeAlone() async throws {
        let served = await ServedStore.local()
        await served.send(notices: [first, second])
        let requests = SectionRequests()
        let window = WindowNotice()
        let presented = PresentedAlert()
        var dismissed: Set<UUID> = []
        var failure: ActionAlert? = nil
        func current() -> ShownAlert? {
            ActionAlert.shown(window: window.sentence, notices: served.store.notices ?? [],
                              dismissed: dismissed, failure: failure)
        }
        let a = try #require(current())
        presented.show(a)
        let task = ContentView.dismissAlert(presented.dismissedByButton(a), window: window,
                                            dismissedNotices: &dismissed, failure: &failure,
                                            local: served.store, requests: requests)
        let b = try #require(current())
        #expect(b.source == .notice(second.id))
        presented.show(b)
        let late = ContentView.dismissAlert(presented.dismissedByBinding(), window: window,
                                            dismissedNotices: &dismissed, failure: &failure,
                                            local: served.store, requests: requests)
        #expect(late == nil)
        served.answer(await served.request(1))
        await task?.value
        #expect(dismissed == [first.id])
        #expect(current() == b)
        let sent = served.requests.filter { $0.method == ControlMethod.noticeDismiss }
        #expect(sent.map(\.params) == [String(decoding: try ControlJSON.encode(NoticeParams(notice: first.id)),
                                               as: UTF8.self)])
    }

    /// A refused `notice.dismiss` shows no banner: the notice stays in the state, and
    /// its id stays dismissed in this window, so the alert does not come back.
    @MainActor @Test func aRefusedDismissalShowsNoBanner() async throws {
        let served = await ServedStore.local()
        await served.send(notices: [first])
        let requests = SectionRequests()
        var dismissed: Set<UUID> = []
        var failure: ActionAlert? = nil
        let alert = ShownAlert(alert: .local(first.message), source: .notice(first.id))
        let task = ContentView.dismissAlert(alert, window: WindowNotice(), dismissedNotices: &dismissed,
                                            failure: &failure, local: served.store, requests: requests)
        served.fail(await served.request(1), ControlError(code: "failed", message: "No."))
        await task?.value
        #expect(requests.message == nil)
        #expect(dismissed == [first.id])
        #expect(ActionAlert.shown(window: nil, notices: served.store.notices ?? [], dismissed: dismissed,
                                  failure: nil) == nil)
    }

    /// The window's sentence and a failure are the window's own: dismissing them
    /// sends nothing.
    @MainActor @Test func dismissingTheWindowsOwnSourcesSendsNothing() async {
        let served = await ServedStore.local()
        let requests = SectionRequests()
        let window = WindowNotice()
        window.sentence = sentence
        var dismissed: Set<UUID> = []
        var failure: ActionAlert? = self.failure
        let byWindow = ContentView.dismissAlert(ShownAlert(alert: .local(sentence), source: .window),
                                                window: window, dismissedNotices: &dismissed,
                                                failure: &failure, local: served.store, requests: requests)
        #expect(byWindow == nil)
        #expect(window.sentence == nil)
        let byFailure = ContentView.dismissAlert(ShownAlert(alert: self.failure, source: .failure),
                                                 window: window, dismissedNotices: &dismissed,
                                                 failure: &failure, local: served.store, requests: requests)
        #expect(byFailure == nil)
        #expect(failure == nil)
        #expect(served.requests.isEmpty)
    }
}
