import Testing
import Foundation
@testable import Wietty

/// What uncovers the local terminal.
///
/// These rules used to live inside `ContentView`'s `.task` closure and its
/// `onChange`, where nothing could assert them, and one of them was wrong: leaving
/// the settings panel depended on the local selection *changing*, which activating
/// the terminal the panel is covering does not do. `GhosttyService.select` returns
/// early when the session is already selected, so its callback never fires. On this
/// side of the move each rule is a method, and the two that a user's way out depends
/// on are the first two tests below.
@MainActor
@Suite struct PaneRouterTests {
    private let connection = UUID()
    private let otherConnection = UUID()
    private let project = UUID()

    /// One workspace's id for the whole suite, so two calls with the same name are the
    /// same log. A fresh `UUID` per call would make every comparison fail.
    private func log(_ name: String) -> ProcessLogRef {
        ProcessLogRef(projectId: project, name: name)
    }

    private func remote(on id: UUID) -> RemoteSessionRef {
        RemoteSessionRef(connectionId: id, sessionId: "%3")
    }

    @Test func aNewRouterCoversNothing() {
        #expect(PaneRouter().override == nil)
    }

    /// The gear toggles. Without this the panel has no exit at all when no local
    /// terminal is selected, which is a fresh install and every moment after the last
    /// terminal is closed: there is no row to activate, and the gear would only
    /// re-assign `.settings`.
    @Test func theGearClosesTheSettingsItOpened() {
        let router = PaneRouter()
        router.toggleSettings()
        #expect(router.override == .settings)
        router.toggleSettings()
        #expect(router.override == nil)
    }

    /// Toggling from something else opens settings rather than closing that thing,
    /// because the gear is not a general "clear the pane" button.
    @Test func theGearOpensSettingsOverAnythingElse() {
        let router = PaneRouter()
        router.show(.log(log("npm")))
        router.toggleSettings()
        #expect(router.override == .settings)
    }

    /// Activating a terminal row takes the pane back even when the selection does not
    /// change, which is the case that matters: the row a user clicks to leave the
    /// panel is the row the panel is covering, and that terminal is already selected.
    @Test func activatingATerminalUncoversItWithoutASelectionChange() {
        let router = PaneRouter()
        router.show(.settings)
        router.localTerminalActivated()
        #expect(router.override == nil)
    }

    @Test func activatingATerminalAlsoLeavesALogAndARemoteSession() {
        let router = PaneRouter()
        router.show(.log(log("npm")))
        router.localTerminalActivated()
        #expect(router.override == nil)
        router.show(.remote(remote(on: connection)))
        router.localTerminalActivated()
        #expect(router.override == nil)
    }

    /// A selection made anywhere else (another row, the MCP server, a remote client)
    /// takes the pane too.
    @Test func aLocalSelectionElsewhereUncoversThePane() {
        let router = PaneRouter()
        router.show(.settings)
        router.localSelectionChanged(to: "gt:1")
        #expect(router.override == nil)
    }

    /// Deliberately not on a nil selection. The service selects nil when the last
    /// local terminal closes, and blanking a panel someone is reading would be a bug
    /// rather than an intent.
    @Test func losingTheLastTerminalLeavesThePaneAlone() {
        let router = PaneRouter()
        router.show(.settings)
        router.localSelectionChanged(to: nil)
        #expect(router.override == .settings)
    }

    /// A connection removed while its session is on screen takes the session with it,
    /// because the rows went with the connection and the pane would otherwise sit on a
    /// placeholder with nothing left to click out of it.
    @Test func removingAConnectionUncoversItsSession() {
        let router = PaneRouter()
        router.show(.remote(remote(on: connection)))
        router.connectionsChanged(to: [otherConnection])
        #expect(router.override == nil)
    }

    @Test func aConnectionStillPresentKeepsItsSession() {
        let router = PaneRouter()
        router.show(.remote(remote(on: connection)))
        router.connectionsChanged(to: [otherConnection, connection])
        #expect(router.override == .remote(remote(on: connection)))
    }

    /// The settings panel is where connections are deleted now, so it has to survive
    /// the deletion. Clearing any override on a connection change would make the panel
    /// vanish under the cursor of the person using it.
    @Test func deletingAConnectionLeavesTheSettingsPanelUp() {
        let router = PaneRouter()
        router.show(.settings)
        router.connectionsChanged(to: [])
        #expect(router.override == .settings)
    }

    @Test func deletingAConnectionLeavesALogUp() {
        let router = PaneRouter()
        router.show(.log(log("npm")))
        router.connectionsChanged(to: [])
        #expect(router.override == .log(log("npm")))
    }

    // MARK: - A selected remote session follows its row

    private func session(_ id: String, on connection: UUID) -> RemoteSessionRef {
        RemoteSessionRef(connectionId: connection, sessionId: id)
    }

    /// A restart on the other Mac gives the row a new session. The selection moves to
    /// it, which is what closes the ended pane and opens the replacement's.
    @Test func aRestartedRowTakesTheSelectionToItsNewSession() {
        let router = PaneRouter()
        let row = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old")])
        router.show(.remote(session("old", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "new")])
        #expect(router.override == .remote(session("new", on: connection)))
    }

    // MARK: - A restart this Mac asked for has answered

    /// The answer names the row's new session. The pane was showing the old one, so
    /// it shows the new one, whether or not the state has been read yet.
    @Test func theAnswerToARestartMovesThePaneToTheNewSession() {
        let router = PaneRouter()
        router.show(.remote(session("old", on: connection)))
        router.remoteSession(session("old", on: connection), replacedBy: "new")
        #expect(router.override == .remote(session("new", on: connection)))
    }

    /// The state came first and the selection has followed the row already: the
    /// answer finds it moved and changes nothing.
    @Test func theAnswerToARestartChangesNothingOnceTheSelectionHasFollowed() {
        let router = PaneRouter()
        let row = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old")])
        router.show(.remote(session("old", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "new")])
        router.remoteSession(session("old", on: connection), replacedBy: "new")
        #expect(router.override == .remote(session("new", on: connection)))
        // And the selection still follows the row from there.
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "newer")])
        #expect(router.override == .remote(session("newer", on: connection)))
    }

    /// A restart of a row the pane is not showing moves nothing: not another remote
    /// session, not settings, not a local terminal.
    @Test func theAnswerToARestartOfARowThatIsNotShownMovesNothing() {
        let router = PaneRouter()
        router.remoteSession(session("old", on: connection), replacedBy: "new")
        #expect(router.override == nil)
        router.show(.remote(session("other", on: connection)))
        router.remoteSession(session("old", on: connection), replacedBy: "new")
        #expect(router.override == .remote(session("other", on: connection)))
        router.show(.remote(session("old", on: UUID())))
        router.remoteSession(session("old", on: connection), replacedBy: "new")
        #expect(router.override != .remote(session("new", on: connection)))
        router.toggleSettings()
        router.remoteSession(session("old", on: connection), replacedBy: "new")
        #expect(router.override == .settings)
    }

    /// An answer that names no session, which the action refuses before this is
    /// asked, would leave the pane where it is.
    @Test func anAnswerNamingNoSessionMovesNothing() {
        let router = PaneRouter()
        router.show(.remote(session("old", on: connection)))
        router.remoteSession(session("old", on: connection), replacedBy: "")
        #expect(router.override == .remote(session("old", on: connection)))
    }

    /// The row is learnt from a snapshot that arrives after the selection too: a click
    /// on a row that had no session selects the id the other Mac answered with, before
    /// any snapshot carries it.
    @Test func theRowIsLearntFromASnapshotAfterTheSelection() {
        let router = PaneRouter()
        let row = UUID()
        router.show(.remote(session("old", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old")])
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "new")])
        #expect(router.override == .remote(session("new", on: connection)))
    }

    /// A snapshot between the two sessions, with the row carrying none, does not lose
    /// the row: it is remembered from the last snapshot that had the selected session.
    @Test func aRowBetweenTwoSessionsIsFollowedOnceItHasOne() {
        let router = PaneRouter()
        let row = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old")])
        router.show(.remote(session("old", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "")])
        #expect(router.override == .remote(session("old", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "new")])
        #expect(router.override == .remote(session("new", on: connection)))
    }

    /// A second restart is followed as the first was: the row is remembered for the
    /// session the selection moved to.
    @Test func aSecondRestartIsFollowedToo() {
        let router = PaneRouter()
        let row = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "one")])
        router.show(.remote(session("one", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "two")])
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "three")])
        #expect(router.override == .remote(session("three", on: connection)))
    }

    /// A closed row has nothing to follow to. The selection stays on the session that
    /// ended, and the pane says so.
    @Test func aClosedRowIsNotFollowed() {
        let router = PaneRouter()
        let row = UUID()
        let other = RemoteRow(id: UUID(), sessionId: "other")
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old"), other])
        router.show(.remote(session("old", on: connection)))
        router.remoteRowsChanged(on: connection, to: [other])
        #expect(router.override == .remote(session("old", on: connection)))
    }

    @Test func aSnapshotThatStillHasTheSessionMovesNothing() {
        let router = PaneRouter()
        let row = UUID()
        let neighbour = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old"),
                                                      RemoteRow(id: neighbour, sessionId: "a")])
        router.show(.remote(session("old", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old"),
                                                      RemoteRow(id: neighbour, sessionId: "b")])
        #expect(router.override == .remote(session("old", on: connection)))
    }

    /// Session ids are only unique on the Mac that hands them out, and so are row ids
    /// (the same folder cloned onto two Macs): another connection's snapshot moves
    /// nothing, even with the same row carrying another session.
    @Test func anotherConnectionsSnapshotMovesNothing() {
        let router = PaneRouter()
        let row = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old")])
        router.show(.remote(session("old", on: connection)))
        router.remoteRowsChanged(on: otherConnection, to: [RemoteRow(id: row, sessionId: "new")])
        #expect(router.override == .remote(session("old", on: connection)))
    }

    /// The rows remembered for a session are those of its own connection: selecting
    /// the same session id on another connection does not inherit them.
    @Test func theSameSessionIdOnAnotherConnectionIsAnotherSelection() {
        let router = PaneRouter()
        let row = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old")])
        router.show(.remote(session("old", on: connection)))
        router.show(.remote(session("old", on: otherConnection)))
        router.remoteRowsChanged(on: otherConnection, to: [RemoteRow(id: row, sessionId: "new")])
        #expect(router.override == .remote(session("old", on: otherConnection)))
    }

    /// Only a remote session on screen is moved. With a local terminal, a log or
    /// settings in the pane there is no remote selection, and a snapshot must not put
    /// one there.
    @Test func aSnapshotNeverCoversWhatThePaneShowsInstead() {
        let router = PaneRouter()
        let row = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old")])
        router.show(.remote(session("old", on: connection)))
        router.show(.settings)
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "new")])
        #expect(router.override == .settings)
        router.localTerminalActivated()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "newer")])
        #expect(router.override == nil)
    }

    /// Selecting another session forgets the row of the one before it.
    @Test func selectingAnotherSessionFollowsThatOnesRow() {
        let router = PaneRouter()
        let first = UUID()
        let second = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: first, sessionId: "a"),
                                                      RemoteRow(id: second, sessionId: "b")])
        router.show(.remote(session("a", on: connection)))
        router.show(.remote(session("b", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: first, sessionId: "a2"),
                                                      RemoteRow(id: second, sessionId: "b")])
        #expect(router.override == .remote(session("b", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: first, sessionId: "a2"),
                                                      RemoteRow(id: second, sessionId: "b2")])
        #expect(router.override == .remote(session("b2", on: connection)))
    }

    /// A removed connection's rows are forgotten with it, so a session selected later
    /// under the same ids is not given a row from before.
    @Test func aRemovedConnectionsRowsAreForgotten() {
        let router = PaneRouter()
        let row = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old")])
        router.connectionsChanged(to: [otherConnection])
        router.show(.remote(session("old", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "new")])
        #expect(router.override == .remote(session("old", on: connection)))
    }

    /// The rows remembered for a selection go with it. A session shown again after
    /// the pane showed something else is given its row from the latest rows only, so
    /// one that no row carries any more is not followed anywhere.
    @Test func aSessionShownAgainIsNotFollowedFromRowsOfBefore() {
        let router = PaneRouter()
        let row = UUID()
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "old")])
        router.show(.remote(session("old", on: connection)))
        router.show(.settings)
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "new")])
        router.show(.remote(session("old", on: connection)))
        router.remoteRowsChanged(on: connection, to: [RemoteRow(id: row, sessionId: "newer")])
        #expect(router.override == .remote(session("old", on: connection)))
    }
}
