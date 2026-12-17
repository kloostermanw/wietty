import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// What the window's own sentence becomes at launch and when the window's settings
/// fail later: no sentence hides another.
@Suite @MainActor struct WindowNoticeTests {
    @Test func atLaunchNeitherIsNothing() {
        #expect(WindowNotice.atLaunch(setupError: nil, settingsFailure: nil) == nil)
    }

    @Test func atLaunchEitherAlone() {
        #expect(WindowNotice.atLaunch(setupError: "libghostty failed.", settingsFailure: nil)
                == "libghostty failed.")
        #expect(WindowNotice.atLaunch(setupError: nil, settingsFailure: "Could not read the window's settings.")
                == "Could not read the window's settings.")
    }

    /// The setup error no longer hides an unreadable `frontend`'s sentence.
    @Test func atLaunchBothAreJoinedByABlankLine() {
        #expect(WindowNotice.atLaunch(setupError: "libghostty failed.",
                                      settingsFailure: "Could not read the window's settings.")
                == "libghostty failed.\n\nCould not read the window's settings.")
    }

    /// No server came up, known after the launch's sentence: with nothing shown it is
    /// the sentence, a sentence still shown is kept with it joined by a blank line, and
    /// nil changes nothing.
    @Test func aServerFailureIsJoinedToTheSentenceShown() {
        let notice = WindowNotice()
        notice.serverFailed(nil)
        #expect(notice.sentence == nil)
        notice.serverFailed("Could not start the server.")
        #expect(notice.sentence == "Could not start the server.")
        let shown = WindowNotice()
        shown.sentence = "libghostty failed."
        shown.serverFailed("Could not start the server.")
        shown.serverFailed("Could not start the server.")
        #expect(shown.sentence == "libghostty failed.\n\nCould not start the server.")
        // The failure cleared later (`ServerRuntime.serverAnswered`): the alert still up stays.
        shown.serverFailed(nil)
        #expect(shown.sentence == "libghostty failed.\n\nCould not start the server.")
    }

    /// The server's setup error arrives after the launch: with nothing shown it is the
    /// sentence.
    @Test func aServerSetupErrorWithNothingShownIsTheSentence() {
        let notice = WindowNotice()
        notice.serverSetupErrorArrived("no stream")
        #expect(notice.sentence == "no stream")
    }

    /// A sentence still shown is not lost: the server's is joined to it by a blank line.
    @Test func aServerSetupErrorIsJoinedToTheSentenceShown() {
        let notice = WindowNotice()
        notice.sentence = "Could not read the window's settings."
        notice.serverSetupErrorArrived("no stream")
        #expect(notice.sentence == "Could not read the window's settings.\n\nno stream")
    }

    /// Nil or empty changes nothing.
    @Test func noServerSetupErrorChangesNothing() {
        let notice = WindowNotice()
        notice.serverSetupErrorArrived(nil)
        notice.serverSetupErrorArrived("")
        #expect(notice.sentence == nil)
        notice.sentence = "shown"
        notice.serverSetupErrorArrived(nil)
        notice.serverSetupErrorArrived("")
        #expect(notice.sentence == "shown")
    }

    /// The same error arriving twice is shown once.
    @Test func theSameServerSetupErrorIsShownOnce() {
        let notice = WindowNotice()
        notice.sentence = "shown"
        notice.serverSetupErrorArrived("no stream")
        notice.serverSetupErrorArrived("no stream")
        #expect(notice.sentence == "shown\n\nno stream")
    }

    /// A later failure sets the sentence; a save that succeeded leaves it as it is.
    @Test func aLaterSettingsFailureSetsTheSentence() {
        let notice = WindowNotice()
        notice.settingsFailed("Could not save the window's settings: full.")
        #expect(notice.sentence == "Could not save the window's settings: full.")
        notice.sentence = nil
        notice.settingsFailed(nil)
        #expect(notice.sentence == nil)
        notice.sentence = "Select a terminal first, then pick a prompt template."
        notice.settingsFailed(nil)
        #expect(notice.sentence == "Select a terminal first, then pick a prompt template.")
    }
    // MARK: The window's question

    private let choice = WindowChoice.mismatch(build: "a+b", terminals: 2)

    private func shown(_ notice: WindowNotice) -> ShownAlert? {
        ActionAlert.shown(window: notice.sentence, choice: notice.choice, notices: [], dismissed: [], failure: nil)
    }

    private func dismiss(_ alert: ShownAlert?, _ notice: WindowNotice, store: WorkspaceStore) {
        var dismissed: Set<UUID> = []
        var failure: ActionAlert?
        ContentView.dismissAlert(alert, window: notice, dismissedNotices: &dismissed, failure: &failure,
                                 local: store, requests: SectionRequests())
    }

    @Test func theMismatchQuestionHasRestartAndKeep() {
        #expect(choice == WindowChoice(sentence: "The server is from another build of Wietty. "
                                       + "Restarting it closes 2 terminals.",
                                       build: "a+b", confirm: "Restart Server", cancel: "Keep"))
    }

    /// The sentence and the question are kept apart: neither replaces the other, the
    /// sentence is shown first, and answering the question clears it and nothing else.
    @Test func aChoiceAndASentenceAreKeptApart() async {
        let served = await ServedStore.local()
        let notice = WindowNotice()
        notice.choice = choice
        notice.serverFailed("Could not start the server.")
        #expect(notice.sentence == "Could not start the server.")
        #expect(notice.choice == choice)
        #expect(shown(notice)?.source == .window)
        dismiss(shown(notice), notice, store: served.store)
        #expect(notice.choice == choice)
        let asked = shown(notice)
        #expect(asked == ShownAlert(alert: .local(choice.sentence), source: .choice(choice)))
        dismiss(asked, notice, store: served.store)
        #expect(notice.choice == nil)
        #expect(shown(notice) == nil)
        #expect(served.requests.isEmpty)
    }

    // MARK: When the server's setup error is said

    private typealias Seen = ServerSetupErrorStep.Seen

    private func run(_ steps: [(Seen, String?)]) -> [String?] {
        var said: String?
        return steps.map { seen, stack in
            let step = ServerSetupErrorStep.step(seen, stackError: stack, said: said)
            said = step.said
            return step.say
        }
    }

    @Test func aServerSetupErrorIsSaidOnceAndNotAgainAfterADropAndAReconnect() {
        let up = Seen(connected: true, error: "no stream")
        let down = Seen(connected: false, error: nil)
        #expect(run([(up, "no stream"), (down, nil), (up, "no stream")]) == ["no stream", nil, nil])
    }

    @Test func aDifferentErrorIsSaidAndNoneSaysNothing() {
        let first = Seen(connected: true, error: "a")
        let second = Seen(connected: true, error: "b")
        let none = Seen(connected: true, error: nil)
        #expect(run([(first, "a"), (second, "b"), (none, nil)]) == ["a", "b", nil])
    }

    @Test func theErrorComingBackAfterAServerWithNoneIsSaidAgain() {
        let up = Seen(connected: true, error: "no stream")
        let none = Seen(connected: true, error: nil)
        #expect(run([(up, "no stream"), (none, nil), (up, "no stream")])
                == ["no stream", nil, "no stream"])
    }

    @Test func aDropAloneKeepsWhatWasSaid() {
        let up = Seen(connected: true, error: "no stream")
        let down = Seen(connected: false, error: nil)
        #expect(run([(up, "no stream"), (down, nil), (down, nil), (up, "no stream")])
                == ["no stream", nil, nil, nil])
    }

    @Test func theStacksOwnDifferentErrorIsNotSaid() {
        let up = Seen(connected: true, error: "no stream")
        #expect(run([(up, "libghostty failed.")]) == [nil])
    }
}
