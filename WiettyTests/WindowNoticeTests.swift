import Foundation
import Testing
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
