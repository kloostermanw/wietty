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

    // MARK: Dismissing

    /// One press of OK dismisses twice: the button's action, and `isPresented` set
    /// to false. The second call must not take the failure that waited behind the
    /// local sentence, which is then the alert that appears.
    @Test func dismissingTwiceLeavesTheAlertThatWaited() {
        let failure = ActionAlert(title: "Could not close the terminal on Studio", message: "No.")
        let shown = ActionAlert.shown(lastError: "The folder is gone.", failure: failure)
        #expect(shown == .local("The folder is gone."))

        var left = ActionAlert.afterDismissing(shown!, lastError: "The folder is gone.", failure: failure)
        #expect(left.lastError == nil)
        #expect(left.failure == failure)
        left = ActionAlert.afterDismissing(shown!, lastError: left.lastError, failure: left.failure)
        #expect(left.lastError == nil)
        #expect(left.failure == failure)
        // The failure is the alert now, and dismissing it, twice, leaves nothing.
        let next = ActionAlert.shown(lastError: left.lastError, failure: left.failure)
        #expect(next == failure)
        left = ActionAlert.afterDismissing(failure, lastError: left.lastError, failure: left.failure)
        left = ActionAlert.afterDismissing(failure, lastError: left.lastError, failure: left.failure)
        #expect(left.lastError == nil)
        #expect(left.failure == nil)
        #expect(ActionAlert.shown(lastError: left.lastError, failure: left.failure) == nil)
    }

    /// A sentence that arrived after the alert that is being dismissed is not taken
    /// with it.
    @Test func dismissingOneAlertLeavesANewerSentence() {
        let failure = ActionAlert(title: "Could not close the terminal on Studio", message: "No.")
        let left = ActionAlert.afterDismissing(failure, lastError: "The folder is gone.", failure: failure)
        #expect(left.lastError == "The folder is gone.")
        #expect(left.failure == nil)
        let other = ActionAlert.afterDismissing(.local("An older sentence."),
                                                lastError: "The folder is gone.", failure: failure)
        #expect(other.lastError == "The folder is gone.")
        #expect(other.failure == failure)
    }

    /// The box the window keeps the alert that is up in hands it out once.
    @MainActor @Test func theAlertThatIsUpIsTakenOnce() {
        let presented = PresentedAlert()
        presented.alert = .local("The folder is gone.")
        #expect(presented.take() == .local("The folder is gone."))
        #expect(presented.take() == nil)
    }

    // MARK: One alert for both sources

    /// A sentence of `ProjectStore.lastError` is drawn as it always was: as the
    /// title, with nothing under it.
    @Test func aLocalSentenceIsTheTitleAlone() {
        #expect(ActionAlert.local("The folder is gone.")
                == ActionAlert(title: "The folder is gone.", message: nil))
    }

    @Test func nothingToSayShowsNoAlert() {
        #expect(ActionAlert.shown(lastError: nil, failure: nil) == nil)
    }

    @Test func eitherSourceAloneIsShown() {
        let failure = ActionAlert(title: "Could not close the terminal on Studio", message: "No.")
        #expect(ActionAlert.shown(lastError: nil, failure: failure) == failure)
        #expect(ActionAlert.shown(lastError: "The folder is gone.", failure: nil)
                == .local("The folder is gone."))
    }

    /// With both waiting, the local sentence goes first, and the failure is still
    /// there when it has been dismissed.
    @Test func theLocalSentenceGoesFirst() {
        let failure = ActionAlert(title: "Could not close the terminal on Studio", message: "No.")
        #expect(ActionAlert.shown(lastError: "The folder is gone.", failure: failure)
                == .local("The folder is gone."))
    }
}
