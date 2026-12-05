import AppKit
import Foundation
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The line a section draws under its header for each state of its store.
@MainActor
@Suite struct WorkspaceSectionStatusTests {
    private func text(_ state: WorkspaceStoreState) -> String? {
        WorkspaceSectionView.statusText(state, name: "Studio")
    }

    /// A connected store draws its cards, and no line.
    @Test func aConnectedStoreHasNoLine() {
        #expect(text(.connected) == nil)
    }

    /// The three states the old store had too, in the words a section had for them.
    @Test func theStatesThatExistedKeepTheirWords() {
        #expect(text(.connecting) == "Connecting…")
        #expect(text(.unauthorized) == "Unauthorized: check the connection's token.")
        #expect(text(.unreachable) == "Unreachable. Retrying…")
    }

    /// Version 0 is a Mac from before the control channel. It has no version to
    /// name, and it is the one to update.
    @Test func aMacWithNoControlChannelIsToldToUpdate() {
        #expect(text(.incompatible(server: 0, client: 1))
                == "Incompatible: Studio has no control channel, and this Mac speaks version 1 of it. "
                + "Update Wietty on Studio.")
    }

    /// A newer server: both versions, and this Mac is the one that is behind.
    @Test func aNewerServerMeansUpdatingThisMac() {
        #expect(text(.incompatible(server: 3, client: 1))
                == "Incompatible: Studio speaks version 3 of the control channel, and this Mac version 1. "
                + "Update Wietty on this Mac.")
    }

    /// An older server that does have the channel: the other Mac is behind.
    @Test func anOlderServerMeansUpdatingTheOtherMac() {
        #expect(text(.incompatible(server: 1, client: 2))
                == "Incompatible: Studio speaks version 1 of the control channel, and this Mac version 2. "
                + "Update Wietty on Studio.")
    }

    /// Every state but `connected` has a line, so a section is never drawn empty
    /// with nothing said.
    @Test func everyOtherStateHasALine() {
        for state in [WorkspaceStoreState.connecting, .unauthorized, .unreachable,
                      .incompatible(server: 0, client: 1), .incompatible(server: 2, client: 1)] {
            #expect(text(state)?.isEmpty == false)
        }
    }
}

/// A section drawn from a real `WorkspaceStore`: what its cards' rows read, and that a
/// state which changes a title leaves the card as it is (issue #60).
@MainActor
@Suite struct WorkspaceSectionCardTests {
    private let connection = RemoteConnection(id: UUID(), name: "Studio", host: "127.0.0.1",
                                              port: 9, token: "throwaway")
    private let workspaceId = UUID()
    private let rowId = UUID()

    private func workspaces(name: String = "demo", label: String = "Claude 1",
                            collapsed: Bool = false) -> [Workspace] {
        [Workspace(id: workspaceId, name: name, terminals: [
            TerminalRow(id: rowId, session: "sess-A", label: label, kind: RowKind.claude,
                        running: false, exited: false, needsAttention: false),
        ], collapsed: collapsed)]
    }

    // MARK: The row a leaf reads

    @Test func aRowIsReadFromTheStoresCurrentState() async {
        let served = ServedStore(connection: connection)
        await served.connect(workspaces())
        let read = WorkspaceSectionView.liveRow(in: served.store, workspace: workspaceId)
        let handed = workspaces()[0].terminals[0]
        #expect(read(handed).label == "Claude 1")

        await served.send(workspaces(label: "running tests"))
        #expect(read(handed).label == "running tests")
        served.store.stop()
    }

    /// A row that has gone since the card was drawn is answered as it was handed in,
    /// and so is a row of a workspace that has gone.
    @Test func aRowThatIsGoneIsAnsweredAsItWasHandedIn() async {
        let served = ServedStore(connection: connection)
        await served.connect(workspaces())
        let handed = workspaces()[0].terminals[0]
        let read = WorkspaceSectionView.liveRow(in: served.store, workspace: workspaceId)

        await served.send([Workspace(id: workspaceId, name: "demo", terminals: [])])
        #expect(read(handed) == handed)
        await served.send([])
        #expect(read(handed) == handed)
        served.store.stop()
    }

    // MARK: The card is left alone

    /// What a row's leaf was last drawn with: which build of its card handed it the
    /// reader, and the label that reader answered.
    private final class Drawn {
        var builds = 0
        var last: (build: Int, label: String)?
    }

    /// The section as the sidebar hosts it, with a reader that says which build of
    /// the card it was made for.
    private func hosted(_ served: ServedStore, _ drawn: Drawn,
                        requests: SectionRequests = SectionRequests()) -> NSView {
        let sections = SectionCollapseState(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        var section = WorkspaceSectionView(
            store: served.store, connection: connection, sections: sections,
            actions: .requestsOnly(), busy: SectionBusy(), requests: requests, groupActions: .none,
            selectedRow: nil, onRemoveConnection: {})
        section.rowReader = { store, workspace in
            drawn.builds += 1
            let build = drawn.builds
            let read = WorkspaceSectionView.liveRow(in: store, workspace: workspace)
            return { row in
                let live = read(row)
                drawn.last = (build, live.label)
                return live
            }
        }
        let host = NSHostingView(rootView: VStack(spacing: 0) { section })
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// Lets the hosted view take a change in. Ends when `done` says the thing waited
    /// for has happened. The limit only ends a run in which it never does, and that
    /// run fails.
    private func eventually(_ host: NSView, _ done: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            host.layoutSubtreeIfNeeded()
            if done() {
                // The rest of the same pass, and anything it queued behind it.
                host.layoutSubtreeIfNeeded()
                await Task { @MainActor in }.value
                host.layoutSubtreeIfNeeded()
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Every state replaces the store's whole list, and the section's body runs
    /// again for it. A title that changed must reach the row and must not build the
    /// card again, which would close its open menu.
    ///
    /// The change of the workspace's name at the end is the control: the card does
    /// compare that, and the same probe then says the row was drawn by a new build.
    @Test func aTitleChangeReachesTheRowAndLeavesTheCardAlone() async throws {
        let served = ServedStore(connection: connection)
        await served.connect(workspaces())
        let drawn = Drawn()
        let host = hosted(served, drawn)
        #expect(await eventually(host) { drawn.last?.label == "Claude 1" })

        // One state first, as `WorkspaceCardSkipsItsBodyTests` has one redraw first:
        // the first redraw after hosting builds the card once more in this host.
        await served.send(workspaces(label: "thinking"))
        #expect(await eventually(host) { drawn.last?.label == "thinking" })

        let build = try #require(drawn.last?.build)
        let builds = drawn.builds
        await served.send(workspaces(label: "running tests"))
        #expect(await eventually(host) { drawn.last?.label == "running tests" })
        // The section was drawn again for the state, and made a reader for a card
        // it then did not use: the row was drawn by the card that was there.
        #expect(drawn.builds > builds)
        #expect(drawn.last?.build == build)

        await served.send(workspaces(name: "renamed", label: "running tests"))
        #expect(await eventually(host) { drawn.last.map { $0.build > build } ?? false })
        served.store.stop()
    }

    // MARK: The local section

    /// This Mac's own section as the sidebar hosts it: the same view on the local
    /// store, with the extras of a core that has no such workspace, which answers
    /// every question with nothing.
    private func hostedLocal(_ served: ServedStore, _ drawn: Drawn) -> NSView {
        let defaults = UserDefaults(suiteName: "test.\(UUID().uuidString)")!
        let core = ProjectStore(defaults: defaults, service: FakeTerminalService(),
                                gitProvider: FakeGitInfoProvider())
        let local = LocalSection(
            header: .resolve(hasRemoteConnections: false, storedCollapsed: false),
            extras: LocalWorkspaceExtras(store: core), selection: .none, syncEnabledAt: 0)
        var section = WorkspaceSectionView(
            store: served.store, local: local, sections: SectionCollapseState(defaults: defaults),
            actions: .everything(), busy: SectionBusy(), requests: SectionRequests(),
            groupActions: .none)
        section.rowReader = { store, workspace in
            drawn.builds += 1
            let build = drawn.builds
            let read = WorkspaceSectionView.liveRow(in: store, workspace: workspace)
            return { row in
                let live = read(row)
                drawn.last = (build, live.label)
                return live
            }
        }
        let host = NSHostingView(rootView: VStack(spacing: 0) { section })
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// Issue #60 for the local section on its store: an agent that retitles its row
    /// sends a state that replaces the whole list. The title must reach the row, and
    /// the card must not be built again, or its open context menu closes under the
    /// pointer. A local card is not collapsed until someone collapses it, so its
    /// rows are drawn from the first state.
    ///
    /// The change of the workspace's name at the end is the control, as in the test
    /// of a remote section above.
    @Test func aTitleChangeOnTheLocalStoreLeavesTheLocalCardAlone() async throws {
        let served = ServedStore()
        await served.connect(workspaces())
        let drawn = Drawn()
        let host = hostedLocal(served, drawn)
        #expect(await eventually(host) { drawn.last?.label == "Claude 1" })

        await served.send(workspaces(label: "thinking"))
        #expect(await eventually(host) { drawn.last?.label == "thinking" })

        let build = try #require(drawn.last?.build)
        let builds = drawn.builds
        await served.send(workspaces(label: "running tests"))
        #expect(await eventually(host) { drawn.last?.label == "running tests" })
        #expect(drawn.builds > builds)
        #expect(drawn.last?.build == build)

        await served.send(workspaces(name: "renamed", label: "running tests"))
        #expect(await eventually(host) { drawn.last.map { $0.build > build } ?? false })
        served.store.stop()
    }

    /// The local section is empty until its store's first state: while the store is
    /// connecting it draws no line and builds no card, so it takes no room at all.
    /// That holds for a store that is connecting again and still holds its last
    /// state, which is not current.
    @Test func theLocalSectionIsEmptyWhileItsStoreIsConnecting() async {
        let served = ServedStore()
        let drawn = Drawn()
        let host = hostedLocal(served, drawn)
        #expect(drawn.builds == 0)
        #expect(host.fittingSize.height == 0)

        await served.connect(workspaces())
        #expect(await eventually(host) { drawn.last != nil })
        #expect(host.fittingSize.height > 0)

        // A new link, with the old state still held.
        served.store.stop()
        served.store.start()
        #expect(served.store.state == .connecting)
        #expect(!served.store.workspaces.isEmpty)
        #expect(await eventually(host) { host.fittingSize.height == 0 })
        served.store.stop()
    }

    /// A local store that lost its core says so, in a line, and draws no card.
    @Test func theLocalSectionSaysThatItsStoreIsUnreachable() async {
        let served = ServedStore()
        let drawn = Drawn()
        let host = hostedLocal(served, drawn)
        await served.connect(workspaces())
        #expect(await eventually(host) { drawn.last != nil })
        let withCard = host.fittingSize.height

        // Unreachable at once: a local store has no probe. Its retry is an hour away.
        served.drop()
        await controlUntil("the store noticing") { served.store.state == .unreachable }
        #expect(!served.store.workspaces.isEmpty)
        // The line takes room, and less than the card with its row and drop zone did.
        #expect(await eventually(host) { host.fittingSize.height > 0 && host.fittingSize.height < withCard })
        served.store.stop()
    }

    /// A card draws the collapse the state carries, in a section of another Mac as in
    /// this Mac's (D1): a collapsed workspace's card is built and draws no row, and
    /// the state that expands it draws the row. No preference of this Mac is asked.
    @Test func aCardDrawsTheCollapseOfTheState() async {
        let served = ServedStore(connection: connection)
        await served.connect(workspaces(collapsed: true))
        // Only a store that manages has collapsible cards.
        await served.send(groups: GroupList(groups: []))
        let drawn = Drawn()
        let host = hosted(served, drawn)
        #expect(await eventually(host) { drawn.builds > 0 })
        #expect(drawn.last == nil)

        await served.send(workspaces(collapsed: false))
        #expect(await eventually(host) { drawn.last?.label == "Claude 1" })
        served.store.stop()
    }

    /// The same in this Mac's own section: the local card draws the collapse its
    /// store's state carries, not a value read from `ProjectStore`.
    @Test func aLocalCardDrawsTheCollapseOfTheState() async {
        let served = ServedStore()
        await served.connect(workspaces(collapsed: true))
        await served.send(groups: GroupList(groups: []))
        let drawn = Drawn()
        let host = hostedLocal(served, drawn)
        #expect(await eventually(host) { drawn.builds > 0 })
        #expect(drawn.last == nil)

        await served.send(workspaces(collapsed: false))
        #expect(await eventually(host) { drawn.last?.label == "Claude 1" })
        served.store.stop()
    }

    /// A failed request of the section shows under its header, with the server's
    /// words, until it is dismissed.
    @Test func aFailureShowsInTheSectionUntilDismissed() async {
        let served = ServedStore(connection: connection)
        await served.connect(workspaces(collapsed: true))
        let requests = SectionRequests()
        let drawn = Drawn()
        let host = hosted(served, drawn, requests: requests)
        #expect(await eventually(host) { drawn.builds > 0 })
        let without = host.fittingSize.height

        await requests.run { throw ControlError(code: "invalid", message: "That name is taken.") }.value
        #expect(await eventually(host) { host.fittingSize.height > without })
        requests.dismiss()
        #expect(await eventually(host) { host.fittingSize.height == without })
        served.store.stop()
    }

    /// A store that is not connected draws its line and builds no card, whatever it
    /// still holds. Connected, it builds them.
    @Test func cardsAreBuiltOnlyWhileTheStoreIsConnected() async {
        let served = ServedStore(connection: connection)
        let drawn = Drawn()
        // Not started: `connecting`, which draws the line and no card.
        let host = hosted(served, drawn)
        #expect(drawn.builds == 0)
        await served.connect(workspaces())
        #expect(await eventually(host) { drawn.last != nil })
        served.store.stop()
    }

    // MARK: The jobs a card is handed

    private func jobs(_ state: JobState, more: Bool = false) -> [JobWorkspace] {
        var processes = [JobRow(name: "npm", state: state, kind: "long_running")]
        if more { processes.append(JobRow(name: "queue", state: .idle)) }
        return [JobWorkspace(workspace: workspaceId, processes: processes,
                             tests: [JobRow(name: "unit", state: .idle)])]
    }

    /// What both card builders take of the jobs: the workspace's entry of the store's
    /// `jobs` part, and the actions with `jobs` only where the store has the part.
    @Test func aCardIsHandedItsEntryOfTheJobsPartAndJobsOnlyWhereThereIsOne() async {
        let served = ServedStore(connection: connection)
        await served.connect(workspaces())
        var actions = SectionActions.requestsOnly()
        actions.jobs = JobActions.noop
        var handed = WorkspaceSectionView.cardJobs(of: served.store, workspace: workspaceId, actions: actions)
        #expect(handed.jobs == nil)
        #expect(handed.actions.jobs == nil)

        await served.send(jobs: jobs(.running))
        handed = WorkspaceSectionView.cardJobs(of: served.store, workspace: workspaceId, actions: actions)
        #expect(handed.jobs == served.store.jobs(of: workspaceId))
        #expect(handed.jobs?.processes.map(\.name) == ["npm"])
        #expect(handed.actions.jobs != nil)
        #expect(WorkspaceSectionView.cardJobs(of: served.store, workspace: UUID(), actions: actions).jobs == nil)
        served.store.stop()
    }

    /// What a job's leaf was last drawn with: which build of its card made its reader,
    /// and the state the reader answered.
    private final class JobsDrawn {
        var builds = 0
        var last: (build: Int, name: String, state: JobState)?
    }

    private func jobReader(_ drawn: JobsDrawn)
        -> @MainActor (WorkspaceStore, UUID) -> (JobKind, JobRow) -> JobRow {
        { store, workspace in
            drawn.builds += 1
            let build = drawn.builds
            let read = WorkspaceSectionView.liveJob(in: store, workspace: workspace)
            return { kind, row in
                let live = read(kind, row)
                if kind == .process { drawn.last = (build, live.name, live.state) }
                return live
            }
        }
    }

    private func host(_ section: WorkspaceSectionView) -> NSView {
        let host = NSHostingView(rootView: VStack(spacing: 0) { section })
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// A section of each kind, on a store with a `jobs` part, with a reader that says
    /// which build of the card a process's leaf was drawn by.
    private func hostedWithJobs(_ served: ServedStore, _ drawn: JobsDrawn, local: Bool) -> NSView {
        let defaults = UserDefaults(suiteName: "test.\(UUID().uuidString)")!
        let sections = SectionCollapseState(defaults: defaults)
        var section: WorkspaceSectionView
        if local {
            let core = ProjectStore(defaults: defaults, service: FakeTerminalService(),
                                    gitProvider: FakeGitInfoProvider())
            let place = LocalSection(
                header: .resolve(hasRemoteConnections: false, storedCollapsed: false),
                extras: LocalWorkspaceExtras(store: core), selection: .none, syncEnabledAt: 0)
            section = WorkspaceSectionView(store: served.store, local: place, sections: sections,
                                           actions: .everything(), busy: SectionBusy(),
                                           requests: SectionRequests(), groupActions: .none)
        } else {
            section = WorkspaceSectionView(store: served.store, connection: connection, sections: sections,
                                           actions: .everything(), busy: SectionBusy(),
                                           requests: SectionRequests(), groupActions: .none,
                                           selectedRow: nil, onRemoveConnection: {})
        }
        section.jobReader = jobReader(drawn)
        return host(section)
    }

    /// Each section hands its card the store's jobs and a reader: the process is
    /// drawn (so the card got its entry), its change of state reaches its leaf from
    /// the card that was there (issue #60: the card is not built again, so its open
    /// menus stay), and a process added builds the card again, the control.
    @Test(arguments: [false, true])
    func aJobsChangeOfStateReachesItsLeafAndLeavesTheCardAlone(local: Bool) async throws {
        let served = local ? ServedStore() : ServedStore(connection: connection)
        await served.connect(workspaces())
        await served.send(jobs: jobs(.running))
        let drawn = JobsDrawn()
        let host = hostedWithJobs(served, drawn, local: local)
        #expect(await eventually(host) { drawn.last?.state == .running })

        // One state first, as the title test above has one.
        await served.send(jobs: jobs(.stopping))
        #expect(await eventually(host) { drawn.last?.state == .stopping })

        let build = try #require(drawn.last?.build)
        await served.send(jobs: jobs(.failed))
        #expect(await eventually(host) { drawn.last?.state == .failed })
        #expect(drawn.last?.build == build)

        await served.send(jobs: jobs(.failed, more: true))
        #expect(await eventually(host) { drawn.last.map { $0.build > build } ?? false })
        served.store.stop()
    }
}
