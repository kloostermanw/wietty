import Testing
import Foundation
import WiettyShared
@testable import Wietty

/// What the main window's pane shows, and therefore which sidebar row is marked.
///
/// The rule is the whole of the feature: the pane is one view position and the
/// sidebar lists local terminals, remote ones, and processes, so everything about
/// "which one is on screen" is decided here. The renderers behind it, and the
/// attach itself, need a LAN peer and are verified by hand.
@Suite struct PaneSelectionTests {
    private let connection = UUID()
    private let otherConnection = UUID()
    private let project = UUID()
    private let otherProject = UUID()

    private let terminal = UUID()
    /// A row of this Mac, and another one.
    private let mine = UUID()
    private let myOther = UUID()

    /// A row of another Mac, on `connection` unless told otherwise.
    private func row(_ terminal: UUID? = nil, on id: UUID? = nil) -> RowAddress {
        RowAddress(source: .connection(id ?? connection), terminal: terminal ?? self.terminal)
    }

    private func log(_ name: String, isTest: Bool = false, in id: UUID? = nil) -> ProcessLogRef {
        ProcessLogRef(section: .local,
                      job: JobRef(workspace: id ?? project, kind: isTest ? .test : .process, name: name))
    }

    @Test func nothingSelectedIsNone() {
        #expect(PaneSelection.resolve(local: nil, override: nil) == .none)
    }

    @Test func aLocalSelectionAloneIsLocal() {
        #expect(PaneSelection.resolve(local: mine, override: nil) == .local(mine))
    }

    @Test func aRemoteOverrideAloneIsRemote() {
        #expect(PaneSelection.resolve(local: nil, override: .remote(row())) == .row(row()))
    }

    @Test func aLogOverrideAloneIsAProcessLog() {
        #expect(PaneSelection.resolve(local: nil, override: .log(log("npm")))
                == .processLog(log("npm")))
    }

    @Test func aSettingsOverrideAloneIsSettings() {
        #expect(PaneSelection.resolve(local: nil, override: .settings) == .settings)
    }

    /// The precedence, and the reason the local selection is left alone rather than
    /// cleared: the pane holds one thing, so whatever was picked covers the local
    /// terminal instead of replacing it.
    @Test func anOverrideCoversALocalSelection() {
        #expect(PaneSelection.resolve(local: mine, override: .remote(row())) == .row(row()))
        #expect(PaneSelection.resolve(local: mine, override: .log(log("npm")))
                == .processLog(log("npm")))
        #expect(PaneSelection.resolve(local: mine, override: .settings) == .settings)
    }

    /// The other half of covering: clearing the override puts the local terminal
    /// back rather than emptying the pane, which is what makes leaving a remote
    /// session, a log or the settings panel return to where the user was. Which paths
    /// do the clearing is `PaneRouterTests`.
    @Test func clearingTheOverrideUncoversTheLocalSelection() {
        #expect(PaneSelection.resolve(local: mine, override: nil) == .local(mine))
    }

    /// Three things cover the local terminal and no two of them can be on screen,
    /// which is why they are one value rather than three: picking any of them replaces
    /// whatever was there, and nothing has to remember to clear the others. Asserted
    /// against the type rather than by assigning a local variable, which would only
    /// re-test `resolve`.
    @MainActor
    @Test func onlyOneThingCoversTheLocalTerminal() {
        let router = PaneRouter()
        router.show(.remote(row()))
        router.show(.log(log("npm")))
        #expect(PaneSelection.resolve(local: mine, override: router.override)
                == .processLog(log("npm")))
        router.show(.settings)
        #expect(PaneSelection.resolve(local: mine, override: router.override) == .settings)
    }

    /// A selected row of this Mac is a row address like any other, with the local
    /// section as its source.
    @Test func aLocalSelectionIsARowAddressOfTheLocalSection() {
        #expect(PaneSelection.local(mine) == .row(RowAddress(source: .local, terminal: mine)))
        #expect(RowAddress.local(mine) == RowAddress(source: .local, terminal: mine))
    }

    /// The pane draws a row of this Mac and nothing selected through one view, so
    /// everything that covers a local row must hide it, a row of another Mac too.
    @Test func onlyALocalSelectionHasALocalRow() {
        #expect(PaneSelection.local(mine).localRow == mine)
        #expect(PaneSelection.none.localRow == nil)
        #expect(PaneSelection.row(row()).localRow == nil)
        #expect(PaneSelection.processLog(log("npm")).localRow == nil)
        #expect(PaneSelection.settings.localRow == nil)
    }

    @Test func aLocalRowIsMarkedOnlyWhenItIsTheOneOnScreen() {
        let selection = PaneSelection.local(mine)
        #expect(selection.selects(.local(mine)))
        #expect(!selection.selects(.local(myOther)))
        #expect(!PaneSelection.none.selects(.local(mine)))
    }

    /// A remote selection must leave every local row unmarked, or the sidebar would
    /// claim two things are on screen at once. Also the local row that has the same
    /// id as the remote one.
    @Test func aRemoteSelectionMarksNoLocalRow() {
        #expect(!PaneSelection.row(row()).selects(.local(mine)))
        #expect(!PaneSelection.row(row()).selects(.local(terminal)))
    }

    @Test func aRemoteRowIsMarkedOnlyWhenItIsTheOneOnScreen() {
        let selection = PaneSelection.row(row())
        #expect(selection.selects(row()))
        #expect(!selection.selects(row(UUID())))
        #expect(!PaneSelection.none.selects(row()))
    }

    /// The connection is part of the match. A row id is only unique on the Mac that
    /// owns it (the same folder cloned onto two Macs), and matching on the id alone
    /// would mark a row on every connection at once.
    @Test func aRemoteRowOnAnotherConnectionIsNotMarked() {
        #expect(!PaneSelection.row(row()).selects(row(on: otherConnection)))
    }

    /// A local selection must leave every remote row unmarked, for the same reason
    /// as the reverse.
    @Test func aLocalSelectionMarksNoRemoteRow() {
        #expect(!PaneSelection.local(terminal).selects(row()))
    }

    /// What a section marks: the selected row when it is one of that section's, and
    /// nothing for any other selection.
    @Test func aSectionIsToldTheSelectedRowOfItsOwnSourceOnly() {
        #expect(PaneSelection.row(row()).row(in: .connection(connection)) == terminal)
        #expect(PaneSelection.row(row()).row(in: .connection(otherConnection)) == nil)
        #expect(PaneSelection.row(row()).row(in: .local) == nil)
        #expect(PaneSelection.local(mine).row(in: .connection(connection)) == nil)
        #expect(PaneSelection.local(mine).row(in: .local) == mine)
        #expect(PaneSelection.settings.row(in: .connection(connection)) == nil)
        #expect(PaneSelection.settings.row(in: .local) == nil)
        #expect(PaneSelection.none.row(in: .connection(connection)) == nil)
    }

    @Test func aProcessRowIsMarkedOnlyWhenItsLogIsOnScreen() {
        let selection = PaneSelection.processLog(log("npm"))
        #expect(selection.selects(processLog: log("npm")))
        #expect(!selection.selects(processLog: log("api")))
        #expect(!PaneSelection.none.selects(processLog: log("npm")))
    }

    /// The workspace is part of the match. Two workspaces routinely declare a
    /// process under the same name, and matching on the name alone would mark a row
    /// in every one of them at once.
    @Test func aProcessRowInAnotherWorkspaceIsNotMarked() {
        let selection = PaneSelection.processLog(log("npm"))
        #expect(!selection.selects(processLog: log("npm", in: otherProject)))
    }

    /// Processes and tests are separate namespaces that may share a name, so a test
    /// called `npm` is not the process called `npm`.
    @Test func aTestIsNotTheProcessOfTheSameName() {
        let selection = PaneSelection.processLog(log("npm", isTest: true))
        #expect(selection.selects(processLog: log("npm", isTest: true)))
        #expect(!selection.selects(processLog: log("npm")))
    }

    /// A log on screen must leave every terminal row unmarked, and a terminal on
    /// screen must leave every process row unmarked.
    @Test func aLogAndATerminalNeverMarkEachOthersRows() {
        #expect(!PaneSelection.processLog(log("npm")).selects(.local(mine)))
        #expect(!PaneSelection.processLog(log("npm")).selects(row()))
        #expect(!PaneSelection.local(mine).selects(processLog: log("npm")))
    }

    /// Settings belongs to no workspace, so it must leave every row in the sidebar
    /// unmarked. Without this the sidebar would keep claiming a terminal is on
    /// screen while the panel is covering it.
    @Test func settingsMarksNoRow() {
        let selection = PaneSelection.settings
        #expect(!selection.selects(.local(mine)))
        #expect(!selection.selects(row()))
        #expect(!selection.selects(processLog: log("npm")))
    }

    /// The gear is marked while the panel is on screen, the same way a row is marked
    /// while its terminal is, and nothing else marks it.
    @Test func onlySettingsMarksTheGear() {
        #expect(PaneSelection.settings.showsSettings)
        #expect(!PaneSelection.none.showsSettings)
        #expect(!PaneSelection.local(mine).showsSettings)
        #expect(!PaneSelection.processLog(log("npm")).showsSettings)
        #expect(!PaneSelection.row(row()).showsSettings)
    }

    /// The selection names the row and nothing that changes while the row lives: not
    /// its label, which follows the foreground job on the other Mac, and not its
    /// session, which a restart replaces. A selection keyed on either would unmark
    /// the row while it is on screen.
    @Test func aRowIsTheSameSelectionWhateverItsSessionOrLabelIsNow() {
        #expect(PaneSelection.row(row()) == PaneSelection.row(row()))
        #expect(row().connection == connection)
        #expect(RowAddress(source: .local, terminal: terminal).connection == nil)
        #expect(RowAddress(source: .local, terminal: terminal) != row())
    }
}
