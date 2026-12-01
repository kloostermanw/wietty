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
            "Could not show the terminal on Studio",
            "Could not restart the terminal on Studio",
            "Could not stop the terminal on Studio",
            "Could not close the terminal on Studio",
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
