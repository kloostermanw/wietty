import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What the bar above the pane says.
///
/// Split from the view so all five states can be asserted without SwiftUI: the
/// bar is a `Text` around this, and everything that can be wrong is here.
@MainActor
@Suite struct NavBarTitleTests {
    private let connection = UUID()

    /// A workspace of the local store's state, with a row per session.
    private func workspace(_ name: String, sessions: [String] = []) -> Workspace {
        Workspace(id: UUID(), name: name, terminals: sessions.map {
            TerminalRow(id: UUID(), session: $0, label: "Terminal", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: false)
        })
    }

    // MARK: - Where the pane's content comes from

    @Test func nothingSelectedHasNoOrigin() {
        #expect(NavBarTitle.origin(for: .none, local: [], remote: { _ in nil }, workspace: { _ in nil }) == nil)
    }

    @Test func aLocalTerminalNamesTheWorkspaceHoldingItsRow() {
        let workspaces = [workspace("api", sessions: ["gt:1"]), workspace("web", sessions: ["gt:2"])]
        let row = workspaces[1].terminals[0].id
        #expect(NavBarTitle.origin(for: .local(row), local: workspaces, remote: { _ in nil }, workspace: { _ in nil })
                == PaneOrigin(workspace: "web"))
    }

    /// By the row and not by its session: a row that was restarted, or one that has
    /// no session at all, is named as before.
    @Test func aLocalRowIsNamedWhateverItsSessionIs() {
        var workspaces = [workspace("api", sessions: ["gt:1"])]
        let row = workspaces[0].terminals[0].id
        workspaces[0].terminals[0].session = "gt:restarted"
        #expect(NavBarTitle.line(for: .local(row), local: workspaces, remote: { _ in nil }, workspace: { _ in nil }) == "api")
        workspaces[0].terminals[0].session = ""
        #expect(NavBarTitle.line(for: .local(row), local: workspaces, remote: { _ in nil }, workspace: { _ in nil }) == "api")
    }

    /// A row of this Mac is never asked of the lookup for another Mac's rows, also
    /// not when a row there has the same id.
    @Test func aLocalRowIsNotLookedUpOnAnotherMac() {
        let workspaces = [workspace("api", sessions: ["gt:1"])]
        let row = workspaces[0].terminals[0].id
        let origin = NavBarTitle.origin(for: .local(row), local: workspaces, remote: { _ in
            PaneOrigin(workspace: "web-app", connection: "Office Mac")
        }, workspace: { _ in nil })
        #expect(origin == PaneOrigin(workspace: "api"))
    }

    /// The name is the one the local store's state gives the workspace, which is its
    /// custom name when it has one, and not its folder's.
    @Test func aLocalRowIsNamedByTheLocalStoresStateWithItsCustomName() async {
        let row = TerminalRow(id: UUID(), session: "gt:1", label: "zsh", kind: RowKind.terminal,
                              running: true, exited: false, needsAttention: false)
        let served = ServedStore()
        await served.connect([Workspace(id: UUID(), name: "Backend API", terminals: [row])])
        defer { served.store.stop() }
        #expect(NavBarTitle.line(for: .local(row.id), local: served.store.workspaces,
                                 remote: { _ in nil }, workspace: { _ in nil }) == "Backend API")
    }

    /// A local store with no state yet, or one whose state lacks the row's workspace,
    /// names nothing: the bar is empty, as it is for a row of another Mac whose
    /// connection has no state.
    @Test func aLocalRowTheLocalStateLacksHasNoTitleAsARemoteRowWithNoStateHasNone() async {
        let row = RowAddress(source: .local, terminal: UUID())
        let remote = RowAddress(source: .connection(connection), terminal: row.terminal)
        let served = ServedStore()
        #expect(NavBarTitle.line(for: .row(row), local: served.store.workspaces,
                                 remote: { _ in nil }, workspace: { _ in nil }) == nil)
        await served.connect([workspace("api", sessions: ["gt:1"])])
        defer { served.store.stop() }
        #expect(NavBarTitle.line(for: .row(row), local: served.store.workspaces,
                                 remote: { _ in nil }, workspace: { _ in nil }) == nil)
        #expect(NavBarTitle.line(for: .row(remote), local: [], remote: { _ in nil },
                                 workspace: { _ in nil }) == nil)
    }

    /// A row no workspace has, has no workspace to name. Reachable while a row is
    /// being removed, so it must not be a crash or a wrong name.
    @Test func aLocalTerminalNoRowHoldsHasNoOrigin() {
        let workspaces = [workspace("api", sessions: ["gt:1"])]
        #expect(NavBarTitle.origin(for: .local(UUID()), local: workspaces, remote: { _ in nil }, workspace: { _ in nil }) == nil)
    }

    @Test func aProcessLogNamesItsOwnWorkspace() {
        let workspaces = [workspace("api"), workspace("web")]
        let log = ProcessLogRef(section: .local, job: JobRef(workspace: workspaces[1].id, kind: .process, name: "npm"))
        #expect(NavBarTitle.origin(for: .processLog(log), local: workspaces, remote: { _ in nil }, workspace: { _ in nil })
                == PaneOrigin(workspace: "web"))
    }

    @Test func aProcessLogOfARemovedWorkspaceHasNoOrigin() {
        let log = ProcessLogRef(section: .local, job: JobRef(workspace: UUID(), kind: .process, name: "npm"))
        #expect(NavBarTitle.origin(for: .processLog(log), local: [workspace("api")],
                                   remote: { _ in nil }, workspace: { _ in nil }) == nil)
    }

    /// A log of another Mac's job is not named from this Mac's workspaces, even when a
    /// workspace here has the same id (the same folder cloned onto both Macs).
    @Test func aLogOfAnotherMacIsNotNamedFromThisMacsWorkspaces() {
        let workspaces = [workspace("api")]
        let log = ProcessLogRef(section: .connection(connection),
                                job: JobRef(workspace: workspaces[0].id, kind: .process, name: "npm"))
        #expect(NavBarTitle.origin(for: .processLog(log), local: workspaces, remote: { _ in nil }, workspace: { _ in nil }) == nil)
    }

    /// A remote row's workspace lives on the other Mac, so it is looked up rather
    /// than derived. The lookup is a closure because the answer comes from a live
    /// state, which this has no business knowing about. It is asked by the row's
    /// address, so the answer is the same before and after a restart of the row.
    @Test func aRemoteRowIsNamedByItsLookup() {
        let row = RowAddress(source: .connection(connection), terminal: UUID())
        let origin = NavBarTitle.origin(for: .row(row), local: [], remote: { asked in
            asked == row ? PaneOrigin(workspace: "web-app", connection: "Office Mac") : nil
        }, workspace: { _ in nil })
        #expect(origin == PaneOrigin(workspace: "web-app", connection: "Office Mac"))
    }

    /// A connection that has not delivered a state yet, or a row that has left it,
    /// answers nothing. The bar is empty rather than showing a stale name.
    @Test func aRemoteRowWithNoStateHasNoOrigin() {
        let row = RowAddress(source: .connection(connection), terminal: UUID())
        #expect(NavBarTitle.origin(for: .row(row), local: [], remote: { _ in nil }, workspace: { _ in nil }) == nil)
    }

    // MARK: - How that reads

    @Test func noOriginIsNoTitle() {
        #expect(NavBarTitle.text(for: nil) == nil)
    }

    @Test func somethingOnThisMacIsJustTheWorkspace() {
        #expect(NavBarTitle.text(for: PaneOrigin(workspace: "api")) == "api")
    }

    /// The connection first, because two Macs routinely have a workspace with the
    /// same name and "web-app" alone would say nothing about which one. The sidebar
    /// already reads this way: the section header is the connection, the card under
    /// it is the workspace.
    @Test func somethingOnAnotherMacNamesTheConnectionFirst() {
        #expect(NavBarTitle.text(for: PaneOrigin(workspace: "web-app", connection: "Office Mac"))
                == "Office Mac / web-app")
    }

    // MARK: - The whole line

    /// Settings belongs to no workspace, so there is nothing for the lookup to find.
    @Test func settingsHasNoWorkspaceToName() {
        #expect(NavBarTitle.origin(for: .settings, local: [workspace("api")],
                                   remote: { _ in nil }, workspace: { _ in nil }) == nil)
    }

    /// Having no workspace must not leave the bar empty: the panel names itself. The
    /// composition lives here rather than in the view so the one line the bar can
    /// say that is not a workspace is still asserted in CI.
    @Test func settingsNamesThePanel() {
        #expect(NavBarTitle.line(for: .settings, local: [], remote: { _ in nil }, workspace: { _ in nil }) == "Settings")
    }

    @Test func aLocalTerminalsLineIsItsWorkspace() {
        let workspaces = [workspace("api", sessions: ["gt:1"])]
        #expect(NavBarTitle.line(for: .local(workspaces[0].terminals[0].id), local: workspaces,
                                 remote: { _ in nil }, workspace: { _ in nil }) == "api")
    }

    @Test func nothingSelectedIsAnEmptyLine() {
        #expect(NavBarTitle.line(for: .none, local: [], remote: { _ in nil }, workspace: { _ in nil }) == nil)
    }

    /// `line` is what the view calls, so it has to forward the remote lookup as well
    /// as the workspace list. A `line` that dropped the closure would empty the bar for
    /// every row of another Mac, and the local case above would not notice.
    @Test func aRemoteRowsLineNamesItsConnection() {
        let row = RowAddress(source: .connection(connection), terminal: UUID())
        #expect(NavBarTitle.line(for: .row(row), local: [],
                                 remote: { _ in PaneOrigin(workspace: "web-app",
                                                           connection: "Office Mac") },
                                 workspace: { _ in nil })
                == "Office Mac / web-app")
    }
}
