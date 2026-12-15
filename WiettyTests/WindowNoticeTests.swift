import Foundation
import Testing
@testable import Wietty

/// What the window's own sentence becomes at launch and when the window's settings
/// fail later: no sentence hides another.
@Suite @MainActor struct WindowNoticeTests {
    @Test func atLaunchNeitherIsNothing() {
        #expect(WindowNotice.atLaunch(setupError: nil, settingsFailure: nil, serverFailure: nil) == nil)
    }

    @Test func atLaunchEitherAlone() {
        #expect(WindowNotice.atLaunch(setupError: "libghostty failed.", settingsFailure: nil, serverFailure: nil)
                == "libghostty failed.")
        #expect(WindowNotice.atLaunch(setupError: nil, settingsFailure: "Could not read the window's settings.",
                                      serverFailure: nil)
                == "Could not read the window's settings.")
    }

    /// The setup error no longer hides an unreadable `frontend`'s sentence.
    @Test func atLaunchBothAreJoinedByABlankLine() {
        #expect(WindowNotice.atLaunch(setupError: "libghostty failed.",
                                      settingsFailure: "Could not read the window's settings.",
                                      serverFailure: nil)
                == "libghostty failed.\n\nCould not read the window's settings.")
    }

    /// The server that could not be started is said after the window's own two, each
    /// part left out when nil.
    @Test func atLaunchTheServersFailureComesLast() {
        let server = "Could not start the server: could not lock server.lock (Permission denied)"
        #expect(WindowNotice.atLaunch(setupError: nil, settingsFailure: nil, serverFailure: server) == server)
        #expect(WindowNotice.atLaunch(setupError: "libghostty failed.", settingsFailure: nil,
                                      serverFailure: server)
                == "libghostty failed.\n\n\(server)")
        #expect(WindowNotice.atLaunch(setupError: nil, settingsFailure: "Could not read the window's settings.",
                                      serverFailure: server)
                == "Could not read the window's settings.\n\n\(server)")
        #expect(WindowNotice.atLaunch(setupError: "libghostty failed.",
                                      settingsFailure: "Could not read the window's settings.",
                                      serverFailure: server)
                == "libghostty failed.\n\nCould not read the window's settings.\n\n\(server)")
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
}
