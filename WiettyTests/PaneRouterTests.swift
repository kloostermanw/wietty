import Testing
import Foundation
import WiettyShared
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
        ProcessLogRef(section: .local, job: JobRef(workspace: project, kind: .process, name: name))
    }

    private let terminal = UUID()

    private func remote(on id: UUID) -> RowAddress {
        RowAddress(source: .connection(id), terminal: terminal)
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

    @Test func activatingATerminalAlsoLeavesALogAndARemoteRow() {
        let router = PaneRouter()
        router.show(.log(log("npm")))
        router.localTerminalActivated()
        #expect(router.override == nil)
        router.show(.remote(remote(on: connection)))
        router.localTerminalActivated()
        #expect(router.override == nil)
    }

    // MARK: - Putting a row in the pane

    private func localStore(with rows: [UUID]) -> TerminalSelection {
        let selection = TerminalSelection()
        let terminals = rows.map {
            TerminalRow(id: $0, session: "sess-\($0.uuidString.prefix(4))", label: "Terminal",
                        kind: RowKind.terminal, running: true, exited: false, needsAttention: false)
        }
        selection.saw([Workspace(id: project, name: "demo", terminals: terminals)], connected: true)
        return selection
    }

    /// A row of another Mac covers the local terminal, and the local selection
    /// underneath is left as it is.
    @Test func aRowOfAnotherMacIsShownAsAnOverride() {
        let router = PaneRouter()
        let mine = UUID()
        let local = localStore(with: [mine])
        local.select(row: mine)
        router.show(remote(on: connection), local: local)
        #expect(router.override == .remote(remote(on: connection)))
        #expect(local.row == mine)
    }

    /// A row of this Mac is never an override: it becomes the local selection. The
    /// selection's own callback is what takes the cover away
    /// (`TerminalSelectionWiring`), wired here as the app wires it.
    @Test func aRowOfThisMacBecomesTheLocalSelectionAndIsNeverAnOverride() {
        let router = PaneRouter()
        let mine = UUID()
        let local = localStore(with: [mine])
        local.onSelected = { router.localTerminalActivated() }
        router.show(.settings)
        router.show(.local(mine), local: local)
        #expect(router.override == nil)
        #expect(local.row == mine)
        #expect(PaneSelection.resolve(local: local.row, override: router.override) == .local(mine))
    }

    /// A row of this Mac that the local section's state lacks is not selected, and
    /// what covers the terminal stays.
    @Test func aRowOfThisMacThatIsNotThereChangesNothing() {
        let router = PaneRouter()
        let mine = UUID()
        let local = localStore(with: [mine])
        local.onSelected = { router.localTerminalActivated() }
        local.select(row: mine)
        router.show(.settings)
        router.show(.local(UUID()), local: local)
        #expect(router.override == .settings)
        #expect(local.row == mine)
    }

    /// A row that left its section moves an override only. A row of this Mac is
    /// never one, so the router has nothing to do for it.
    @Test func aLocalRowThatLeftIsNotTheRoutersToReplace() {
        let router = PaneRouter()
        router.show(.settings)
        router.rowGone(.local(terminal), replacement: UUID())
        #expect(router.override == .settings)
        router.clear()
        router.rowGone(.local(terminal), replacement: UUID())
        #expect(router.override == nil)
    }

    /// A connection removed while one of its rows is on screen takes the row with it,
    /// because the rows went with the connection and the pane would otherwise sit on a
    /// placeholder with nothing left to click out of it.
    @Test func removingAConnectionUncoversItsRow() {
        let router = PaneRouter()
        router.show(.remote(remote(on: connection)))
        router.connectionsChanged(to: [otherConnection])
        #expect(router.override == nil)
    }

    @Test func aConnectionStillPresentKeepsItsRow() {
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

    /// A log of another Mac goes with its connection, as its rows do: the pane would
    /// otherwise wait for a feed no store will ever serve. A log of another
    /// connection stays.
    @Test func removingAConnectionTakesItsLogs() {
        let router = PaneRouter()
        let theirs = ProcessLogRef(section: .connection(connection), job: log("npm").job)
        router.show(.log(theirs))
        router.connectionsChanged(to: [otherConnection, connection])
        #expect(router.override == .log(theirs))
        router.connectionsChanged(to: [otherConnection])
        #expect(router.override == nil)
    }

    /// Each Open log is counted, also of the log already shown, so the pane can try a
    /// dead feed again (`LogPaneModel.show`). Nothing else counts.
    @Test func everyOpenOfALogIsCounted() {
        let router = PaneRouter()
        router.show(.log(log("npm")))
        router.show(.log(log("npm")))
        #expect(router.override == .log(log("npm")))
        #expect(router.logOpens == 2)
        router.show(.settings)
        router.clear()
        #expect(router.logOpens == 2)
    }

    // MARK: - The selected row left its section

    private func row(_ terminal: UUID, on connection: UUID) -> RowAddress {
        RowAddress(source: .connection(connection), terminal: terminal)
    }

    /// The row the pane shows was closed, and a neighbour takes its place: the
    /// selection moves to that row, on the same connection.
    @Test func aRowThatLeftHandsThePaneToItsReplacement() {
        let router = PaneRouter()
        let neighbour = UUID()
        router.show(.remote(row(terminal, on: connection)))
        router.rowGone(row(terminal, on: connection), replacement: neighbour)
        #expect(router.override == .remote(row(neighbour, on: connection)))
    }

    /// No row takes its place: nothing of the connection is selected, which puts the
    /// local terminal back.
    @Test func aRowThatLeftWithNoReplacementUncoversTheLocalTerminal() {
        let router = PaneRouter()
        router.show(.remote(row(terminal, on: connection)))
        router.rowGone(row(terminal, on: connection), replacement: nil)
        #expect(router.override == nil)
    }

    /// Only the row the pane shows. The user has put something else there since, or
    /// the row that left was never shown, and that stays: not settings, not a log,
    /// not another row, not the row with the same id on another connection.
    @Test func aRowThatLeftMovesNothingItIsNotShownIn() {
        let router = PaneRouter()
        let neighbour = UUID()
        router.rowGone(row(terminal, on: connection), replacement: neighbour)
        #expect(router.override == nil)
        router.show(.settings)
        router.rowGone(row(terminal, on: connection), replacement: neighbour)
        #expect(router.override == .settings)
        router.show(.log(log("npm")))
        router.rowGone(row(terminal, on: connection), replacement: nil)
        #expect(router.override == .log(log("npm")))
        let other = UUID()
        router.show(.remote(row(other, on: connection)))
        router.rowGone(row(terminal, on: connection), replacement: neighbour)
        #expect(router.override == .remote(row(other, on: connection)))
        router.show(.remote(row(terminal, on: otherConnection)))
        router.rowGone(row(terminal, on: connection), replacement: nil)
        #expect(router.override == .remote(row(terminal, on: otherConnection)))
    }
}
