import Foundation
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// "Edit workspace…" puts a page for one workspace in the pane, the way the gear
/// puts the app's own settings there. It is a fifth thing the pane can hold, so it
/// has to answer the same three questions the other four do: what covers the local
/// terminal, what the bar says, and what takes it back off the screen.
@MainActor
@Suite struct WorkspacePaneTests {
    private let workspace = UUID()
    private let otherWorkspace = UUID()
    private let connection = UUID()

    private var page: WorkspaceAddress { WorkspaceAddress(section: .local, workspace: workspace) }

    private func project(_ id: UUID, named name: String) -> Project {
        Project(id: id, url: URL(fileURLWithPath: "/tmp/\(name)"))
    }

    @Test func theWorkspacePageCoversTheLocalTerminal() {
        #expect(PaneSelection.resolve(local: UUID(), override: .workspaceSettings(page))
            == .workspaceSettings(page))
    }

    /// A workspace id is only unique on the Mac that owns it: the same folder cloned
    /// onto two Macs gives both a workspace with one id, and their pages are two.
    @Test func twoPagesWithOneWorkspaceIdInDifferentSectionsAreDifferentSelections() {
        let remote = WorkspaceAddress(section: .connection(connection), workspace: workspace)
        #expect(PaneSelection.workspaceSettings(page) != .workspaceSettings(remote))
        #expect(PaneOverride.workspaceSettings(page) != .workspaceSettings(remote))
        #expect(PaneSelection.resolve(local: nil, override: .workspaceSettings(remote))
            == .workspaceSettings(remote))
    }

    /// Nothing local is shown while it is up, which is what keeps the pane from
    /// trying to draw a surface behind the page.
    @Test func theWorkspacePageShowsNoLocalRow() {
        #expect(PaneSelection.workspaceSettings(page).localRow == nil)
    }

    /// The bar names the workspace whose page is up. Without it the bar would be
    /// empty over a page that says only "No workspace settings yet", which names
    /// neither the workspace nor what is on screen.
    @Test func theBarNamesTheWorkspaceThePageBelongsTo() {
        let line = NavBarTitle.line(for: .workspaceSettings(page), projects: [], remote: { _ in nil },
                                    workspace: { $0 == page ? PaneOrigin(workspace: "wietty") : nil })
        #expect(line == "wietty settings")
    }

    /// A page of another Mac's workspace names the connection first, as a row does.
    @Test func theBarNamesAnotherMacsWorkspaceWithItsConnection() {
        let remote = WorkspaceAddress(section: .connection(connection), workspace: workspace)
        let line = NavBarTitle.line(for: .workspaceSettings(remote), projects: [], remote: { _ in nil },
                                    workspace: { $0 == remote ? PaneOrigin(workspace: "api", connection: "Mac B") : nil })
        #expect(line == "Mac B / api settings")
    }

    /// The name comes from the lookup of the page's section and not from this Mac's
    /// projects, which may hold a workspace of that id of their own.
    @Test func theBarDoesNotTakeAPagesNameFromThisMacsProjects() {
        let remote = WorkspaceAddress(section: .connection(connection), workspace: workspace)
        let line = NavBarTitle.line(for: .workspaceSettings(remote),
                                    projects: [project(workspace, named: "local-name")],
                                    remote: { _ in nil }, workspace: { _ in nil })
        #expect(line == nil)
    }

    /// A workspace removed while its page is up can no longer be named, and a stale
    /// name would be worse than none. The same rule every other branch of the lookup
    /// follows.
    @Test func theBarSaysNothingForAWorkspaceThatIsGone() {
        #expect(NavBarTitle.line(for: .workspaceSettings(page), projects: [],
                                 remote: { _ in nil }, workspace: { _ in nil }) == nil)
    }

    /// Removing a workspace takes its page with it. The card and its rows went with
    /// the workspace, so the page would otherwise sit there with nothing in the
    /// sidebar left to click out of it: the same dead end a removed connection used
    /// to leave.
    @Test func removingAWorkspaceUncoversItsPage() {
        let router = PaneRouter()
        router.show(.workspaceSettings(page))
        router.workspacesChanged(to: [.local: [otherWorkspace]])
        #expect(router.override == nil)
    }

    /// A section that is not listed says nothing: its store may not be connected, and
    /// that is not a removal. A connection that went takes its page through
    /// `connectionsChanged`.
    @Test func aSectionThatIsNotListedKeepsItsPage() {
        let router = PaneRouter()
        router.show(.workspaceSettings(page))
        router.workspacesChanged(to: [.connection(connection): []])
        #expect(router.override == .workspaceSettings(page))
        router.workspacesChanged(to: [:])
        #expect(router.override == .workspaceSettings(page))
    }

    /// The same id listed for another section is not this page's workspace.
    @Test func aPageOfAnotherSectionIsNotKeptByThisSectionsIds() {
        let remote = PaneOverride.workspaceSettings(WorkspaceAddress(section: .connection(connection), workspace: workspace))
        let router = PaneRouter()
        router.show(remote)
        router.workspacesChanged(to: [.local: [workspace], .connection(connection): []])
        #expect(router.override == nil)
        router.show(remote)
        router.workspacesChanged(to: [.local: [], .connection(connection): [workspace]])
        #expect(router.override == remote)
    }

    @Test func aRemotePageGoesWithItsConnectionAndALocalOneStays() {
        let remote = PaneOverride.workspaceSettings(WorkspaceAddress(section: .connection(connection), workspace: workspace))
        let router = PaneRouter()
        router.show(remote)
        router.connectionsChanged(to: [UUID()])
        #expect(router.override == nil)
        router.show(remote)
        router.connectionsChanged(to: [connection])
        #expect(router.override == remote)
        router.show(.workspaceSettings(page))
        router.connectionsChanged(to: [])
        #expect(router.override == .workspaceSettings(page))
    }

    @Test func aWorkspaceStillPresentKeepsItsPage() {
        let router = PaneRouter()
        router.show(.workspaceSettings(page))
        router.workspacesChanged(to: [.local: [otherWorkspace, workspace]])
        #expect(router.override == .workspaceSettings(page))
    }

    /// Only the page for the workspace that went. Removing a workspace while the
    /// app's settings panel is up must not close the panel under the cursor of the
    /// person using it, which is the rule the connection list already follows.
    @Test func removingAWorkspaceLeavesTheSettingsPanelUp() {
        let router = PaneRouter()
        router.show(.settings)
        router.workspacesChanged(to: [.local: []])
        #expect(router.override == .settings)
    }

    /// A log belongs to a workspace too, and it is the pane's own rule that it
    /// survives: the serving Mac says when the job is gone (the feed's `gone`), and
    /// the pane shows that rather than vanishing.
    @Test func removingAWorkspaceLeavesALogUp() {
        let log = PaneOverride.log(ProcessLogRef(section: .local, job: JobRef(workspace: workspace, kind: .process, name: "npm")))
        let router = PaneRouter()
        router.show(log)
        router.workspacesChanged(to: [.local: []])
        #expect(router.override == log)
    }

    /// A process, a test and a check can share a name within one workspace, so the
    /// job's kind is part of a log's identity: a check log and a test log with the same
    /// name are different refs, and neither is the process log. Without this, "Open
    /// log" on a check would land on the process's output. The section is part of it
    /// too: the same folder cloned onto two Macs gives both a workspace with one id.
    @Test func aCheckLogIsADistinctNamespaceFromTestAndProcess() {
        let process = ProcessLogRef(section: .local, job: JobRef(workspace: workspace, kind: .process, name: "lint"))
        let test = ProcessLogRef(section: .local, job: JobRef(workspace: workspace, kind: .test, name: "lint"))
        let check = ProcessLogRef(section: .local, job: JobRef(workspace: workspace, kind: .check, name: "lint"))
        #expect(process != check)
        #expect(test != check)
        #expect(process != ProcessLogRef(section: .connection(UUID()), job: process.job))
        #expect(PaneSelection.processLog(check).selects(processLog: check))
        #expect(!PaneSelection.processLog(check).selects(processLog: process))
    }

    /// The pane builds a section's page on the management the window hands it: the
    /// page reads that section's store, for this Mac and for another alike.
    @Test func thePaneBuildsTheWorkspacePageOnItsSectionsStore() async {
        let served = ServedStore()
        await served.connect([Workspace(id: workspace, name: "demo", terminals: [])])
        let entry = WorkspaceConfigState(workspace: workspace, sync: false)
        await served.send(config: [entry])
        let remote = WorkspaceAddress(section: .connection(connection), workspace: workspace)
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let connections = RemoteConnectionsStore(defaults: defaults)
        let fixture = SettingsFixture(defaults: defaults)
        let management = WorkspaceManagement(store: served.store, requests: SectionRequests())
        let pane = RightTerminalView(
            store: fixture.store,
            preferences: fixture.preferences,
            terminals: TerminalStack.testing(),
            remoteConnections: connections,
            remoteWorkspaces: WorkspaceStoresController(connections: connections),
            bells: BellNotifier(sink: FakeNotificationSink()),
            desktopNotifications: .fake(),
            ghosttyColors: GhosttyColorSettings(host: FakeSurfaceHost(), file: .temporary()),
            promptTemplates: PromptTemplateStore(file: .temporary()),
            selection: .workspaceSettings(remote),
            onRestartRow: { _ in },
            workspaceManagement: { $0 == .connection(connection) ? management : nil })
        #expect(pane.workspaceSettings(remote).page.content == .syncOff)
        #expect(pane.workspaceSettings(page).page.content == .removed)
        #expect(ImageRenderer(content: pane.frame(width: 600, height: 800)).nsImage != nil)
        served.store.stop()
    }
}
