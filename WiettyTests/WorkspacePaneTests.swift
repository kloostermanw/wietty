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

    private func project(_ id: UUID, named name: String) -> Project {
        Project(id: id, url: URL(fileURLWithPath: "/tmp/\(name)"))
    }

    @Test func theWorkspacePageCoversTheLocalTerminal() {
        #expect(PaneSelection.resolve(local: UUID(), override: .workspaceSettings(workspace))
            == .workspaceSettings(workspace))
    }

    /// Nothing local is shown while it is up, which is what keeps the pane from
    /// trying to draw a surface behind the page.
    @Test func theWorkspacePageShowsNoLocalRow() {
        #expect(PaneSelection.workspaceSettings(workspace).localRow == nil)
    }

    /// The bar names the workspace whose page is up. Without it the bar would be
    /// empty over a page that says only "No workspace settings yet", which names
    /// neither the workspace nor what is on screen.
    @Test func theBarNamesTheWorkspaceThePageBelongsTo() {
        let line = NavBarTitle.line(for: .workspaceSettings(workspace),
                                    projects: [project(workspace, named: "wietty")],
                                    remote: { _ in nil })
        #expect(line == "wietty settings")
    }

    /// A workspace removed while its page is up can no longer be named, and a stale
    /// name would be worse than none. The same rule every other branch of the lookup
    /// follows.
    @Test func theBarSaysNothingForAWorkspaceThatIsGone() {
        #expect(NavBarTitle.line(for: .workspaceSettings(workspace), projects: [],
                                 remote: { _ in nil }) == nil)
    }

    /// Removing a workspace takes its page with it. The card and its rows went with
    /// the workspace, so the page would otherwise sit there with nothing in the
    /// sidebar left to click out of it: the same dead end a removed connection used
    /// to leave.
    @Test func removingAWorkspaceUncoversItsPage() {
        let router = PaneRouter()
        router.show(.workspaceSettings(workspace))
        router.workspacesChanged(to: [otherWorkspace])
        #expect(router.override == nil)
    }

    @Test func aWorkspaceStillPresentKeepsItsPage() {
        let router = PaneRouter()
        router.show(.workspaceSettings(workspace))
        router.workspacesChanged(to: [otherWorkspace, workspace])
        #expect(router.override == .workspaceSettings(workspace))
    }

    /// Only the page for the workspace that went. Removing a workspace while the
    /// app's settings panel is up must not close the panel under the cursor of the
    /// person using it, which is the rule the connection list already follows.
    @Test func removingAWorkspaceLeavesTheSettingsPanelUp() {
        let router = PaneRouter()
        router.show(.settings)
        router.workspacesChanged(to: [])
        #expect(router.override == .settings)
    }

    /// A log belongs to a workspace too, and it is the pane's own rule that it
    /// survives: the serving Mac says when the job is gone (the feed's `gone`), and
    /// the pane shows that rather than vanishing.
    @Test func removingAWorkspaceLeavesALogUp() {
        let log = PaneOverride.log(ProcessLogRef(section: .local, job: JobRef(workspace: workspace, kind: .process, name: "npm")))
        let router = PaneRouter()
        router.show(log)
        router.workspacesChanged(to: [])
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

    @Test func thePaneRendersTheWorkspacePage() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let connections = RemoteConnectionsStore(defaults: defaults)
        let fixture = SettingsFixture(defaults: defaults)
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
            selection: .workspaceSettings(workspace),
            onRestartRow: { _ in })
        #expect(ImageRenderer(content: pane.frame(width: 600, height: 800)).nsImage != nil)
    }
}
