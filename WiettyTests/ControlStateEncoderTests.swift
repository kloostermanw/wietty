import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What a subscriber of a `ControlStateSource` heard, and a way to wait for the next
/// call without a sleep deciding anything.
@MainActor
private final class Heard {
    private(set) var count = 0
    private var awaited = 0
    private var waiter: CheckedContinuation<Bool, Never>?

    func call() {
        count += 1
        guard let waiter else { return }
        self.waiter = nil
        awaited += 1
        waiter.resume(returning: true)
    }

    /// Waits for one call that was not waited for yet. The limit only ends a run in
    /// which the call never comes: it fails the test and proves nothing by passing.
    func next(sourceLocation: SourceLocation = #_sourceLocation) async {
        if awaited < count {
            awaited += 1
            return
        }
        var giveUp: Task<Void, Never>?
        let got = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            waiter = continuation
            giveUp = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self, let waiter = self.waiter else { return }
                self.waiter = nil
                waiter.resume(returning: false)
            }
        }
        giveUp?.cancel()
        if !got { Issue.record("no change was reported", sourceLocation: sourceLocation) }
    }
}

/// One more main actor turn, for what a turn already under way has queued behind it.
@MainActor
private func oneMoreTurn() async {
    await Task { @MainActor in }.value
}

@MainActor
@Suite struct ControlStateEncoderTests {
    private let storageKey = "wietty.projects.bookmarks"

    /// The persisted shape of a workspace, matching `ProjectStore.StoredProject`.
    private struct SeededProject: Codable {
        var id: UUID
        var bookmark: Data
        var terminals: [TerminalRef]
        var terminalSeq: Int
        var claudeSeq: Int
        var windowId: String?
        var collapsed: Bool
    }

    private func makeFolder(named name: String) -> URL {
        let url = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A store holding one workspace per element, each with the given rows, and the
    /// provider its git comes from.
    private func makeStore(_ workspaces: [(name: String, terminals: [TerminalRef])])
        -> (store: ProjectStore, git: FakeGitInfoProvider) {
        let defaults = UserDefaults(suiteName: "test.controlstate.\(UUID().uuidString)")!
        let records = workspaces.map { workspace in
            try! JSONEncoder().encode(SeededProject(
                id: UUID(), bookmark: try! makeFolder(named: workspace.name).bookmarkData(),
                terminals: workspace.terminals, terminalSeq: workspace.terminals.count, claudeSeq: 0,
                windowId: nil, collapsed: false))
        }
        defaults.set(records, forKey: storageKey)
        let git = FakeGitInfoProvider()
        return (ProjectStore(defaults: defaults, service: FakeTerminalService(), gitProvider: git), git)
    }

    /// One workspace, `alpha`, with an agent row on `sess-A` and a terminal row on `sess-T`.
    private func makeSmallStore() -> (store: ProjectStore, git: FakeGitInfoProvider) {
        makeStore([("alpha", [
            TerminalRef(label: "Claude 1", sessionId: "sess-A", kind: .claude),
            TerminalRef(label: "Terminal 1", sessionId: "sess-T", kind: .terminal),
        ])])
    }

    private func decoded(_ source: ControlStateSource) throws -> [Workspace] {
        let data = try #require(source.parts()[ControlPart.workspaces])
        return try ControlJSON.decode([Workspace].self, from: data)
    }

    private func text(of source: ControlStateSource, _ part: String) throws -> String {
        let data = try #require(source.parts()[part])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: The values

    @Test func workspacesComeInSidebarOrderWithTheirRows() async {
        let (store, git) = makeStore([
            ("alpha", [
                TerminalRef(label: "Claude 1", sessionId: "sess-A", kind: .claude, prefix: "[x]"),
                TerminalRef(label: "Terminal 1", sessionId: "sess-T", kind: .terminal),
                TerminalRef(label: "Terminal 2", sessionId: "", kind: .terminal),
                TerminalRef(label: "Terminal 3", sessionId: "sess-E", kind: .terminal),
            ]),
            ("beta", []),
        ])
        git.results[store.projects[0].url.standardizedFileURL.path] =
            GitInfo(branch: "develop", behind: 1, ahead: 2, hasUpstream: true)
        await store.refreshAllGitInfo()
        store.handle(.job(sessionId: "sess-A", jobName: "zsh"))
        store.handle(.job(sessionId: "sess-T", jobName: "vim"))
        store.handle(.bell(sessionId: "sess-T"))
        store.handle(.terminated(sessionId: "sess-E"))

        let workspaces = ControlStateEncoder.workspaces(from: store)

        #expect(workspaces.map(\.name) == ["alpha", "beta"])
        #expect(workspaces.map(\.id) == store.projects.map(\.id))
        #expect(workspaces[1].terminals.isEmpty)
        #expect(workspaces[1].git == nil)
        #expect(workspaces[0].git?.branch == "develop")
        #expect(workspaces[0].git?.ahead == 2)
        #expect(workspaces[0].git?.behind == 1)

        let refs = store.projects[0].terminals
        let rows = workspaces[0].terminals
        #expect(rows.map(\.id) == refs.map(\.id))
        // An agent back at its shell: not running, and exited.
        #expect(rows[0] == TerminalRow(id: refs[0].id, session: "sess-A", label: "[x] Claude 1", kind: "claude",
                                       running: false, exited: true, needsAttention: false, jobName: "zsh"))
        // A terminal with a job, which rang.
        #expect(rows[1] == TerminalRow(id: refs[1].id, session: "sess-T", label: "Terminal 1", kind: "terminal",
                                       running: true, exited: false, needsAttention: true, jobName: "vim"))
        // A row with no session and no job known: neither running nor exited.
        #expect(rows[2] == TerminalRow(id: refs[2].id, session: "", label: "Terminal 2", kind: "terminal",
                                       running: false, exited: false, needsAttention: false, jobName: nil))
        // A terminal that ended.
        #expect(rows[3] == TerminalRow(id: refs[3].id, session: "sess-E", label: "Terminal 3", kind: "terminal",
                                       running: false, exited: true, needsAttention: false, jobName: ""))
    }

    @Test func aRowsLabelIsTheLiveTitle() {
        let (store, _) = makeSmallStore()
        store.handle(.title(sessionId: "sess-A", name: "running tests"))
        #expect(ControlStateEncoder.workspaces(from: store)[0].terminals[0].label == "running tests")
    }

    @Test func gitCarriesEveryField() {
        let info = GitInfo(branch: "feature/x", behind: 1, ahead: 2, hasUpstream: true,
                           upstreamRef: "origin/feature/x", baseAhead: 3, baseBehind: 4,
                           hasBase: true, baseRef: "origin/develop",
                           issueNumber: 42, prNumber: 7,
                           issueURL: URL(string: "https://example.com/issues/42"),
                           prURL: URL(string: "https://example.com/pull/7"),
                           checks: ChecksSummary(passing: 3, failing: 1, cancelled: 0, skipped: 5, pending: 2),
                           uncommitted: 6)
        let expected = GitState(
            branch: "feature/x", ahead: 2, behind: 1, hasUpstream: true, upstreamRef: "origin/feature/x",
            hasBase: true, baseRef: "origin/develop", baseAhead: 3, baseBehind: 4, uncommitted: 6,
            issueNumber: 42, issueURLString: "https://example.com/issues/42",
            prNumber: 7, prURLString: "https://example.com/pull/7",
            checks: GitChecks(passing: 3, failing: 1, cancelled: 0, skipped: 5, pending: 2,
                              summary: "1 failing, 3 successfull checks, 2 pending"))
        #expect(ControlStateEncoder.git(info) == expected)
    }

    /// What `WorkspaceSerializer` leaves out for being zero or false is on this wire.
    @Test func gitWithNoBaseAndACleanTreeStillCarriesThoseKeys() throws {
        var info = GitInfo(branch: "develop", behind: 0, ahead: 0, hasUpstream: false)
        // Counts left behind by a base that is gone are not sent as if there were one.
        info.baseAhead = 9
        info.baseBehind = 9
        let state = ControlStateEncoder.git(info)
        #expect(state == GitState(branch: "develop", ahead: 0, behind: 0, hasUpstream: false))

        let json = try JSONSerialization.jsonObject(with: ControlJSON.encode(state)) as? [String: Any]
        #expect(Set(try #require(json).keys) == ["branch", "ahead", "behind", "has_upstream", "has_base",
                                                 "base_ahead", "base_behind", "uncommitted"])
    }

    // MARK: Program status and agents

    @Test func aBlockedRowEncodesEveryFieldOfItsStatus() throws {
        let (store, _) = makeSmallStore()
        store.handle(.programStatus(sessionId: "sess-A", .report(.set(id: nil, ProgramStatusRecord(
            state: .blocked, kind: .permission, progress: 40, app: "claude", title: "Edit", msg: "May I?")))))
        let source = ControlStateSource(store: store)
        let rows = try decoded(source)[0].terminals
        #expect(rows[0].status == ProgramStatus(state: .blocked, kind: .permission, progress: 40,
                                                app: "claude", title: "Edit", msg: "May I?"))
        let json = try text(of: source, ControlPart.workspaces)
        #expect(json.contains(#""status""#))
        #expect(json.contains(#""kind":"permission""#))
    }

    @Test func idleIsSent() throws {
        let (store, _) = makeSmallStore()
        store.handle(.programStatus(sessionId: "sess-A", .report(.set(id: nil, ProgramStatusRecord(state: .idle)))))
        #expect(try decoded(ControlStateSource(store: store))[0].terminals[0].status == ProgramStatus(state: .idle))
    }

    @Test func aRowWithNoStatusHasNoStatusKey() throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        #expect(try decoded(source)[0].terminals[0].status == nil)
        let json = try text(of: source, ControlPart.workspaces)
        #expect(!json.contains("status"))
    }

    @Test func aStatusChangeAloneIsReportedAndEncodedDifferently() async throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()

        store.handle(.programStatus(sessionId: "sess-A", .report(.set(id: nil, ProgramStatusRecord(state: .working)))))
        await heard.next()

        #expect(source.parts()[ControlPart.workspaces] != before[ControlPart.workspaces])
        #expect(try decoded(source)[0].terminals[0].status == ProgramStatus(state: .working))
    }

    @Test func acknowledgingDoneRemovesTheStatus() throws {
        let (store, _) = makeSmallStore()
        store.handle(.programStatus(sessionId: "sess-A", .report(.set(id: nil, ProgramStatusRecord(state: .done)))))
        let source = ControlStateSource(store: store)
        #expect(try decoded(source)[0].terminals[0].status?.state == .done)
        store.clearAttention(store.projects[0].terminals[0])
        #expect(try decoded(source)[0].terminals[0].status == nil)
    }

    @Test func theAgentsPartIsTheMenuInItsOrder() throws {
        let (store, _) = makeSmallStore()
        let first = AgentDefinition(name: " Codex ", command: "codex", defaultArguments: "--full")
        let second = AgentDefinition(name: "Aider", command: "aider")
        store.agents = [first, second]
        let source = ControlStateSource(store: store)
        let agents = try ControlJSON.decode([Agent].self, from: try #require(source.parts()[ControlPart.agents]))
        #expect(agents == [
            Agent(id: first.id, name: "Codex", command: "codex", defaultArguments: "--full"),
            Agent(id: second.id, name: "Aider", command: "aider", defaultArguments: ""),
        ])
        #expect(agents == ControlStateEncoder.agents(from: store))
        let json = try text(of: source, ControlPart.agents)
        #expect(json.contains(#""default_arguments""#))
    }

    @Test func anAgentAddedInSettingsAloneIsReported() async throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()

        store.agents.append(AgentDefinition(name: "Aider", command: "aider"))
        await heard.next()

        #expect(source.parts()[ControlPart.agents] != before[ControlPart.agents])
        #expect(source.parts()[ControlPart.workspaces] == before[ControlPart.workspaces])
    }

    // MARK: Workspace details and the groups part

    @Test func aRenamedGroupedCollapsedWorkspaceSendsItsFourFields() throws {
        let (store, _) = makeSmallStore()
        let group = store.createGroup(named: "Work")
        let project = store.projects[0]
        #expect(store.renameWorkspace(id: project.id, to: "Custom"))
        #expect(store.setGroup(of: project.id, to: group.id))
        #expect(store.setCollapsed(project.id, true))

        let workspace = ControlStateEncoder.workspaces(from: store)[0]

        #expect(workspace.name == "Custom")
        #expect(workspace.customName)
        #expect(workspace.group == group.id)
        #expect(workspace.collapsed)
        #expect(workspace.path == project.url.standardizedFileURL.path)
        let json = try text(of: ControlStateSource(store: store), ControlPart.workspaces)
        #expect(json.contains(#""custom_name":true"#))
    }

    @Test func aPlainWorkspaceSendsItsPathAndNoDetails() {
        let (store, _) = makeSmallStore()
        let workspace = ControlStateEncoder.workspaces(from: store)[0]
        #expect(workspace.path == store.projects[0].url.standardizedFileURL.path)
        #expect(workspace.group == nil)
        #expect(!workspace.collapsed)
        #expect(!workspace.customName)
    }

    @Test func theGroupsPartIsTheGroupsInOrderWithTheSelectedOne() throws {
        let (store, _) = makeSmallStore()
        let first = store.createGroup(named: "Work")
        let second = store.createGroup(named: "Home")
        store.selectedGroupId = second.id
        let source = ControlStateSource(store: store)

        let list = try ControlJSON.decode(GroupList.self, from: try #require(source.parts()[ControlPart.groups]))

        #expect(list == GroupList(groups: [GroupItem(id: first.id, name: "Work"),
                                           GroupItem(id: second.id, name: "Home")], selected: second.id))
        #expect(list == ControlStateEncoder.groups(from: store))
    }

    @Test func theGroupsPartIsSentWithNoGroups() throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let list = try ControlJSON.decode(GroupList.self, from: try #require(source.parts()[ControlPart.groups]))
        #expect(list == GroupList(groups: [], selected: nil))
    }

    @Test func aCollapseAloneIsReported() async throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()

        store.toggleCollapsed(store.projects[0])
        await heard.next()

        #expect(source.parts()[ControlPart.workspaces] != before[ControlPart.workspaces])
        #expect(try decoded(source)[0].collapsed)
    }

    @Test func aSelectedGroupAloneIsReported() async throws {
        let (store, _) = makeSmallStore()
        let group = store.createGroup(named: "Work")
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()

        store.selectedGroupId = group.id
        await heard.next()

        let after = source.parts()
        #expect(after[ControlPart.groups] != before[ControlPart.groups])
        #expect(after[ControlPart.workspaces] == before[ControlPart.workspaces])
        let list = try ControlJSON.decode(GroupList.self, from: try #require(after[ControlPart.groups]))
        #expect(list.selected == group.id)
    }

    @Test func aGroupRenamedAloneIsReported() async throws {
        let (store, _) = makeSmallStore()
        let group = store.createGroup(named: "Work")
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()

        #expect(store.renameGroup(id: group.id, to: "Play"))
        await heard.next()

        let list = try ControlJSON.decode(GroupList.self, from: try #require(source.parts()[ControlPart.groups]))
        #expect(list.groups.map(\.name) == ["Play"])
        #expect(source.parts()[ControlPart.groups] != before[ControlPart.groups])
    }

    // MARK: The source

    @Test func partsAreTheEncodedWorkspaces() throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        #expect(Set(source.parts().keys) == [ControlPart.workspaces, ControlPart.agents, ControlPart.config, ControlPart.groups, ControlPart.jobs, ControlPart.notices, ControlPart.settings])
        #expect(try decoded(source) == ControlStateEncoder.workspaces(from: store))
    }

    @Test func partsAreEncodedOnceWhileNothingChanges() {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let first = source.parts()
        #expect(source.parts() == first)
        #expect(source.encodeCount == 1)
    }

    /// What a session relies on to send the state an action produced before the
    /// action's response: no turn has to pass.
    @Test func aChangeIsInThePartsInTheSameTurn() throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        _ = source.parts()

        store.handle(.title(sessionId: "sess-A", name: "one"))
        #expect(try decoded(source)[0].terminals[0].label == "one")
        store.handle(.title(sessionId: "sess-A", name: "two"))
        #expect(try decoded(source)[0].terminals[0].label == "two")
        #expect(source.encodeCount == 3)
    }

    /// Survey item 9: the old change signal watches four properties, and the live
    /// titles are not among them.
    @Test func aLiveTitleChangeAloneIsReportedAndEncodedDifferently() async throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()

        store.handle(.title(sessionId: "sess-A", name: "running tests"))
        await heard.next()

        #expect(source.parts() != before)
        #expect(try decoded(source)[0].terminals[0].label == "running tests")
    }

    /// Every field of the part, changed alone through the store, is seen. A field
    /// whose source were not observable would report nothing here.
    @Test(arguments: [
        "name", "order", "row removed", "row added", "session", "label", "prefix", "fixed naming", "slot",
        "live label", "running and job name", "exited", "needs attention", "attention cleared", "git",
        "git gone",
    ])
    func aChangeToOneFieldIsReported(field: String) async throws {
        let (store, git) = makeStore([
            ("alpha", [
                TerminalRef(label: "Claude 1", sessionId: "sess-A", kind: .claude),
                TerminalRef(label: "Terminal 1", sessionId: "sess-T", kind: .terminal),
            ]),
            ("beta", []),
        ])
        let path = store.projects[0].url.standardizedFileURL.path
        if field == "attention cleared" { store.handle(.bell(sessionId: "sess-T")) }
        // With a live title, so that fixed naming has something to stop showing.
        if field == "fixed naming" { store.handle(.title(sessionId: "sess-A", name: "running tests")) }
        if field == "git gone" {
            git.results[path] = GitInfo(branch: "develop", behind: 0, ahead: 0, hasUpstream: true)
            await store.refreshAllGitInfo()
        }
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = try decoded(source)
        let alpha = store.projects[0]

        switch field {
        case "name": store.renameWorkspace(alpha, to: "gamma")
        case "order": store.moveToEnd(id: alpha.id)
        case "row removed": store.removeTerminal(alpha.terminals[1], in: alpha)
        case "row added": try await store.openSessionThrowing(for: alpha, kind: .terminal)
        case "session": try await store.restart(sessionId: "sess-T")
        case "prefix", "fixed naming", "slot":
            let agent = alpha.terminals[0]
            store.syncForTest(alpha.id)
            try store.updateConfigRow(
                agent.id, slot: field == "slot" ? "Agent 9" : agent.slot, type: ConfigReconcile.defaultAgentType,
                prefix: field == "prefix" ? "[x]" : "", fixedNaming: field == "fixed naming", for: alpha.id)
        case "label": store.rename(alpha.terminals[1], in: alpha, to: "Build")
        case "live label": store.handle(.title(sessionId: "sess-A", name: "running tests"))
        case "running and job name": store.handle(.job(sessionId: "sess-T", jobName: "vim"))
        case "exited": store.handle(.terminated(sessionId: "sess-T"))
        case "needs attention": store.handle(.bell(sessionId: "sess-T"))
        case "attention cleared": store.clearAttention(alpha.terminals[1])
        case "git":
            git.results[path] = GitInfo(branch: "develop", behind: 0, ahead: 0, hasUpstream: true)
            await store.refreshAllGitInfo()
        case "git gone":
            git.results[path] = nil
            await store.refreshAllGitInfo()
        default: Issue.record("no change written for \(field)")
        }
        await heard.next()

        let after = try decoded(source)
        #expect(after != before)
        #expect(after == ControlStateEncoder.workspaces(from: store))
        // That the field meant is the one that changed, where another could have.
        switch field {
        case "session":
            #expect(after[0].terminals.map(\.id) == before[0].terminals.map(\.id))
            #expect(after[0].terminals[1].session != "sess-T")
            #expect(!after[0].terminals[1].session.isEmpty)
        case "prefix": #expect(after[0].terminals[0].label == "[x] Claude 1")
        case "fixed naming":
            #expect(before[0].terminals[0].label == "running tests")
            #expect(after[0].terminals[0].label == "Claude 1")
        case "slot": #expect(after[0].terminals[0].label == "Agent 9")
        default: break
        }
    }

    /// Two subscribers that each remove the other on being told: whichever is told
    /// first, the other is not told in that notification, nor later.
    @Test func aSubscriberRemovedByAnotherDuringANotificationIsNotCalled() async {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let marker = Heard()
        var ids: [UUID] = []
        var calls = [0, 0]
        ids.append(source.subscribe { calls[0] += 1; source.unsubscribe(ids[1]) })
        ids.append(source.subscribe { calls[1] += 1; source.unsubscribe(ids[0]) })
        _ = source.subscribe { marker.call() }

        store.handle(.title(sessionId: "sess-A", name: "one"))
        await marker.next()
        #expect(calls.sorted() == [0, 1])

        store.handle(.title(sessionId: "sess-A", name: "two"))
        await marker.next()
        #expect(calls.sorted() == [0, 2])
    }

    @Test func aSubscriberAddedInsideACallbackIsFirstCalledOnTheNextChange() async {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let outer = Heard()
        let inner = Heard()
        var added = false
        _ = source.subscribe {
            if !added {
                added = true
                _ = source.subscribe { inner.call() }
            }
            outer.call()
        }

        store.handle(.title(sessionId: "sess-A", name: "one"))
        await outer.next()
        // A second report of this change would have been queued before the next one's.
        store.handle(.title(sessionId: "sess-A", name: "two"))
        await outer.next()
        await inner.next()

        #expect(outer.count == 2)
        #expect(inner.count == 1)
    }

    @Test func tenChangesInOneTurnAreReportedOnce() async {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }

        for index in 0 ..< 10 {
            store.handle(.title(sessionId: "sess-A", name: "title \(index)"))
            // Half of them with an encode in between, which makes a new registration
            // that the next change fires.
            if index.isMultiple(of: 2) { _ = source.parts() }
        }
        store.handle(.job(sessionId: "sess-T", jobName: "vim"))
        store.handle(.bell(sessionId: "sess-T"))
        await heard.next()
        #expect(heard.count == 1)

        // A second report of the first turn would have been queued before this one's.
        store.handle(.title(sessionId: "sess-A", name: "later"))
        await heard.next()
        #expect(heard.count == 2)
    }

    /// A subscriber is told again after it was told once, whether or not it asked for
    /// the parts in between: the source rearms by itself.
    @Test func aSubscriberThatNeverAsksForThePartsKeepsHearing() async {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }

        for index in 1 ... 3 {
            store.handle(.title(sessionId: "sess-A", name: "title \(index)"))
            await heard.next()
            #expect(heard.count == index)
        }
    }

    @Test func anUnsubscribedListenerHearsNothing() async {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let gone = Heard()
        let stays = Heard()
        let id = source.subscribe { gone.call() }
        _ = source.subscribe { stays.call() }

        source.unsubscribe(id)
        store.handle(.title(sessionId: "sess-A", name: "running tests"))
        await stays.next()

        #expect(stays.count == 1)
        #expect(gone.count == 0)
    }

    /// Unsubscribing between the change and the turn that reports it is in time.
    @Test func aListenerUnsubscribedAfterTheChangeHearsNothing() async {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let gone = Heard()
        let stays = Heard()
        let id = source.subscribe { gone.call() }
        _ = source.subscribe { stays.call() }

        store.handle(.title(sessionId: "sess-A", name: "running tests"))
        source.unsubscribe(id)
        await stays.next()

        #expect(gone.count == 0)
    }

    /// The decision this suite pins: a subscriber is told that something read has
    /// changed, also when the bytes of a part come out the same. An agent added changes
    /// `agents` and no byte of the `workspaces` part, which the encode still read.
    @Test func aChangeThatGivesTheSameBytesIsStillReported() async {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()

        store.agents.append(AgentDefinition(name: "Aider", command: "aider"))
        await heard.next()

        #expect(heard.count == 1)
        #expect(source.parts()[ControlPart.workspaces] == before[ControlPart.workspaces])
    }

    /// Two sources on one store hear of the same change in the same turn. The one
    /// with a subscriber says when that turn has run.
    @Test func aSourceNobodyListensToDoesNotEncodeOnAChange() async throws {
        let (store, _) = makeSmallStore()
        let quiet = ControlStateSource(store: store)
        let listened = ControlStateSource(store: store)
        let heard = Heard()
        _ = listened.subscribe { heard.call() }
        _ = quiet.parts()

        for index in 1 ... 3 {
            store.handle(.title(sessionId: "sess-A", name: "title \(index)"))
            await heard.next()
            await oneMoreTurn()
        }
        #expect(listened.encodeCount == 4)
        #expect(quiet.encodeCount == 1)

        // And it is not left with what it had: the next one to ask gets the present.
        #expect(try decoded(quiet)[0].terminals[0].label == "title 3")
        #expect(quiet.encodeCount == 2)
    }

    /// After its last subscriber left, a source goes quiet again.
    @Test func aSourceStopsEncodingWhenItsLastSubscriberLeaves() async {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let marker = ControlStateSource(store: store)
        let heard = Heard()
        _ = marker.subscribe { heard.call() }
        let id = source.subscribe {}
        source.unsubscribe(id)
        let encoded = source.encodeCount

        store.handle(.title(sessionId: "sess-A", name: "running tests"))
        await heard.next()
        await oneMoreTurn()

        #expect(source.encodeCount == encoded)
    }

    @Test func aSubscriberOfASourceThatWasQuietHearsTheNextChange() async {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        _ = source.parts()
        // Changed with nobody listening: the registration is spent.
        store.handle(.title(sessionId: "sess-A", name: "one"))
        await oneMoreTurn()

        let heard = Heard()
        _ = source.subscribe { heard.call() }
        store.handle(.title(sessionId: "sess-A", name: "two"))
        await heard.next()
        #expect(heard.count == 1)
    }

    // MARK: A part too large

    private func message(_ part: Data) -> ControlMessage {
        .state(part: ControlPart.workspaces, value: part)
    }

    /// The limit is on the message the codec writes, so the part may have that less
    /// what the codec puts around it.
    @Test func aPartIsOfferedWhenItsMessageFits() throws {
        let (store, _) = makeSmallStore()
        let part = try #require(ControlStateSource(store: store).parts()[ControlPart.workspaces])
        let messageSize = ControlCodec.text(for: message(part)).utf8.count
        #expect(ControlStateSource.largestPart(named: ControlPart.workspaces, inMessageOf: messageSize)
            == part.count)

        let exact = ControlStateSource(store: store, maxMessageSize: messageSize)
        #expect(exact.parts()[ControlPart.workspaces] == part)

        // A limit the part alone is under, and its message is not.
        let tooSmall = ControlStateSource(store: store, maxMessageSize: messageSize - 1)
        #expect(part.count < messageSize - 1)
        #expect(tooSmall.parts()[ControlPart.workspaces] == nil)
    }

    /// At the protocol's own size: the largest part whose message is exactly
    /// `maxMessageSize` is offered and the socket's framing takes it, and one byte
    /// more is not offered, which the framing would have refused.
    @Test func theBoundaryIsTheProtocolsMessageSize() throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        store.handle(.title(sessionId: "sess-A", name: "x"))
        let withOne = try #require(source.parts()[ControlPart.workspaces]).count
        let limit = ControlStateSource.largestPart(named: ControlPart.workspaces,
                                                   inMessageOf: ControlProtocol.maxMessageSize)
        let title = String(repeating: "x", count: limit - withOne + 1)

        store.handle(.title(sessionId: "sess-A", name: title))
        let largest = try #require(source.parts()[ControlPart.workspaces])
        #expect(largest.count == limit)
        #expect(ControlCodec.text(for: message(largest)).utf8.count == ControlProtocol.maxMessageSize)
        #expect(throws: Never.self) { try ControlCodec.socketFrame(for: message(largest)) }

        store.handle(.title(sessionId: "sess-A", name: title + "x"))
        #expect(source.parts()[ControlPart.workspaces] == nil)
        let oneMore = try ControlJSON.encode(ControlStateEncoder.workspaces(from: store))
        #expect(oneMore.count == limit + 1)
        #expect(throws: ControlFrameError.self) { try ControlCodec.socketFrame(for: message(oneMore)) }
    }

    @Test func aPartThatFitsAgainIsOfferedAgain() throws {
        let (store, _) = makeSmallStore()
        let part = try #require(ControlStateSource(store: store).parts()[ControlPart.workspaces])
        let source = ControlStateSource(store: store,
                                        maxMessageSize: ControlCodec.text(for: message(part)).utf8.count)

        store.handle(.title(sessionId: "sess-A", name: String(repeating: "x", count: 200)))
        #expect(source.parts()[ControlPart.workspaces] == nil)

        store.handle(.title(sessionId: "sess-A", name: "Claude 1"))
        #expect(source.parts()[ControlPart.workspaces] == part)
    }

    // MARK: The jobs part

    /// A store whose supervisors run on a fake launcher, with the given workspaces.
    private func makeJobStore(_ names: [String] = ["alpha"])
        -> (store: ProjectStore, launcher: FakeProcessLauncher) {
        let launcher = FakeProcessLauncher()
        let defaults = UserDefaults(suiteName: "test.controlstate.jobs.\(UUID().uuidString)")!
        let records = names.map { name in
            try! JSONEncoder().encode(SeededProject(
                id: UUID(), bookmark: try! makeFolder(named: name).bookmarkData(),
                terminals: [], terminalSeq: 0, claudeSeq: 0, windowId: nil, collapsed: false))
        }
        defaults.set(records, forKey: storageKey)
        let store = ProjectStore(defaults: defaults, service: FakeTerminalService(),
                                 gitProvider: FakeGitInfoProvider(),
                                 processSupervisor: ProcessSupervisor(launcher: launcher),
                                 testSupervisor: TestSupervisor(launcher: launcher),
                                 checkSupervisor: CheckSupervisor(launcher: launcher))
        return (store, launcher)
    }

    private func applyJobs(_ store: ProjectStore, project: Int = 0,
                           processes: [String: ProcessConfig] = [:],
                           tests: [String: TestConfig] = [:],
                           checks: [String: CheckConfig] = [:]) {
        let id = store.projects[project].id
        let dir = store.projects[project].url
        let config = WorkspaceConfig(name: nil, agents: [], terminals: [], processes: processes,
                                     tests: tests, checks: checks)
        store.processes.apply(config, projectId: id, directory: dir)
        store.testSupervisor.apply(config, projectId: id, directory: dir)
        store.checkSupervisor.apply(config, projectId: id, directory: dir)
    }

    private func jobs(_ source: ControlStateSource) throws -> [JobWorkspace] {
        try ControlJSON.decode([JobWorkspace].self, from: try #require(source.parts()[ControlPart.jobs]))
    }

    @Test func theRowsOfAnIdleARunningAFailedAFinishedAndAnOrphanedProcess() throws {
        let (store, launcher) = makeJobStore()
        let id = store.projects[0].id
        applyJobs(store, processes: [
            "idle": ProcessConfig(command: "i", kind: .daemon),
            "run": ProcessConfig(command: "r", kind: .longRunning),
            "bad": ProcessConfig(command: "b", kind: .shortRunning),
            "done": ProcessConfig(command: "d", kind: .shortRunning),
            "gone": ProcessConfig(command: "g", kind: .longRunning),
        ])
        for name in ["run", "bad", "done", "gone"] {
            #expect(store.processes.process(projectId: id, name: name)?.start() == true)
        }
        let launch = { (command: String) in launcher.launches.first { $0.command == command }! }
        launch("r").onOutput("one\ntwo\n")
        launch("b").onExit(3)
        launch("d").onExit(0)
        // Dropping the definition of a live process leaves it orphaned.
        applyJobs(store, processes: [
            "idle": ProcessConfig(command: "i", kind: .daemon),
            "run": ProcessConfig(command: "r", kind: .longRunning),
            "bad": ProcessConfig(command: "b", kind: .shortRunning),
            "done": ProcessConfig(command: "d", kind: .shortRunning),
        ])

        let rows = ControlStateEncoder.jobs(from: store)[0].processes
        #expect(rows.map(\.name) == ["bad", "done", "gone", "idle", "run"])
        #expect(rows[0] == JobRow(name: "bad", state: .failed, exitCode: 3, kind: "short_running", logEnd: rows[0].logEnd))
        #expect(rows[1] == JobRow(name: "done", state: .finished, kind: "short_running", logEnd: rows[1].logEnd))
        #expect(rows[2].state == .orphaned)
        #expect(rows[2].exitCode == nil)
        #expect(rows[2].kind == "long_running")
        #expect(rows[3] == JobRow(name: "idle", state: .idle, kind: "daemon", logEnd: 0))
        #expect(rows[4].state == .running)
        #expect(rows[4].exitCode == nil)
        #expect(rows[4].kind == "long_running")
        #expect(rows[4].logEnd == store.processes.process(projectId: id, name: "run")?.log.end)
        #expect(rows[4].logEnd >= 2)
        #expect(rows[4].actionNeeded == nil && rows[4].message == nil && rows[4].detail == nil)
    }

    @Test func everyProcessStateMapsToItsJobState() {
        #expect(ControlStateEncoder.jobState(.idle) == (.idle, nil))
        #expect(ControlStateEncoder.jobState(.starting) == (.starting, nil))
        #expect(ControlStateEncoder.jobState(.running) == (.running, nil))
        #expect(ControlStateEncoder.jobState(.stopping) == (.stopping, nil))
        #expect(ControlStateEncoder.jobState(.finished) == (.finished, nil))
        #expect(ControlStateEncoder.jobState(.failed(3)) == (.failed, 3))
        #expect(ControlStateEncoder.jobState(.failed(-1)) == (.failed, -1))
        #expect(ControlStateEncoder.jobState(.orphaned) == (.orphaned, nil))
    }

    @Test func aTestHasNoKindAndAFinishedOneGoesStaleToIdle() throws {
        let (store, launcher) = makeJobStore()
        let id = store.projects[0].id
        applyJobs(store, tests: ["unit": TestConfig(command: "phpunit")])
        #expect(store.testSupervisor.run(projectId: id, name: "unit"))
        launcher.last.onExit(0)
        var row = ControlStateEncoder.jobs(from: store)[0].tests[0]
        #expect(row == JobRow(name: "unit", state: .finished, kind: nil, logEnd: row.logEnd))

        store.testSupervisor.tests(for: id).forEach { $0.resetToIdleIfFinished() }
        row = ControlStateEncoder.jobs(from: store)[0].tests[0]
        #expect(row.state == .idle)
        #expect(row.kind == nil)
    }

    @Test func aCheckBeforeAndAfterARun() throws {
        let (store, launcher) = makeJobStore()
        let id = store.projects[0].id
        applyJobs(store, checks: ["lint": CheckConfig(command: "lint", message: "Fix lint")])
        var row = ControlStateEncoder.jobs(from: store)[0].checks[0]
        #expect(row == JobRow(name: "lint", state: .idle, logEnd: 0))

        #expect(store.checkSupervisor.run(projectId: id, name: "lint"))
        launcher.last.onOutput("3 problems\n")
        launcher.last.onExit(1)
        // The result is recorded when the watch over the run resumes; the row's
        // state is already read from the process.
        let failing = FreshnessResult(name: "lint", actionNeeded: true, message: "Fix lint", detail: "3 problems")
        row = ControlStateEncoder.jobRow(store.checkSupervisor.checks(for: id)[0], kind: .check, result: failing)
        #expect(row.state == .failed)
        #expect(row.exitCode == 1)
        #expect(row.kind == nil)
        #expect(row.actionNeeded == true)
        #expect(row.message == "Fix lint")
        #expect(row.detail == "3 problems")
        #expect(row.logEnd >= 1)

        let passing = FreshnessResult(name: "lint", actionNeeded: false, message: "lint")
        row = ControlStateEncoder.jobRow(store.checkSupervisor.checks(for: id)[0], kind: .check, result: passing)
        #expect(row.actionNeeded == false)
        #expect(row.message == "lint")
        // A passing check with no output sends no `detail` at all.
        #expect(row.detail == nil)
        let encoded = try #require(String(data: try JSONEncoder().encode(row), encoding: .utf8))
        #expect(!encoded.contains("detail"))
    }

    @Test func workspacesComeInTheOrderOfTheStoreAndOneWithoutConfigIsEmpty() {
        let (store, _) = makeJobStore(["alpha", "beta", "gamma"])
        applyJobs(store, project: 1, processes: ["p": ProcessConfig(command: "p")],
                  tests: ["t": TestConfig(command: "t")], checks: ["c": CheckConfig(command: "c")])
        let all = ControlStateEncoder.jobs(from: store)
        #expect(all.map(\.workspace) == store.projects.map(\.id))
        #expect(all[0].processes.isEmpty && all[0].tests.isEmpty && all[0].checks.isEmpty)
        #expect(all[1].processes.map(\.name) == ["p"])
        #expect(all[1].tests.map(\.name) == ["t"])
        #expect(all[1].checks.map(\.name) == ["c"])
        #expect(all[2].processes.isEmpty && all[2].tests.isEmpty && all[2].checks.isEmpty)
    }

    @Test func aStateChangeOfOneProcessAloneIsReported() async throws {
        let (store, launcher) = makeJobStore()
        let id = store.projects[0].id
        applyJobs(store, processes: ["web": ProcessConfig(command: "serve")])
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()

        _ = store.processes.process(projectId: id, name: "web")?.start()
        await heard.next()
        #expect(try jobs(source)[0].processes[0].state == .running)
        #expect(source.parts()[ControlPart.jobs] != before[ControlPart.jobs])
        #expect(source.parts()[ControlPart.workspaces] == before[ControlPart.workspaces])
        _ = launcher
    }

    @Test func anAppendedLogLineAloneIsReported() async throws {
        let (store, launcher) = makeJobStore()
        let id = store.projects[0].id
        applyJobs(store, processes: ["web": ProcessConfig(command: "serve")])
        _ = store.processes.process(projectId: id, name: "web")?.start()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = try jobs(source)[0].processes[0].logEnd

        launcher.last.onOutput("hello\n")
        await heard.next()

        #expect(try jobs(source)[0].processes[0].logEnd > before)
    }

    /// What a logging process costs: a log line changes what the `jobs` part reads
    /// and nothing the other three read, so only `jobs` is encoded again.
    @Test func anAppendedLogLineEncodesTheJobsPartAlone() async throws {
        let (store, launcher) = makeJobStore()
        let id = store.projects[0].id
        applyJobs(store, processes: ["web": ProcessConfig(command: "serve")])
        _ = store.processes.process(projectId: id, name: "web")?.start()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()
        let counts = source.partEncodeCounts

        launcher.last.onOutput("hello\n")
        await heard.next()
        let after = source.parts()

        #expect(after[ControlPart.jobs] != before[ControlPart.jobs])
        #expect(source.partEncodeCounts[ControlPart.jobs] == (counts[ControlPart.jobs] ?? 0) + 1)
        for part in [ControlPart.workspaces, ControlPart.agents, ControlPart.groups] {
            #expect(source.partEncodeCounts[part] == counts[part], "\(part) was encoded again")
            #expect(after[part] == before[part])
        }
    }

    /// The same for another part: an agent added encodes `agents` alone.
    @Test func anAgentAddedEncodesTheAgentsPartAlone() async throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        _ = source.parts()
        let counts = source.partEncodeCounts

        store.agents.append(AgentDefinition(name: "Aider", command: "aider"))
        await heard.next()
        let agents = try ControlJSON.decode([Agent].self, from: try #require(source.parts()[ControlPart.agents]))

        #expect(agents.map(\.name).contains("Aider"))
        #expect(source.partEncodeCounts[ControlPart.agents] == (counts[ControlPart.agents] ?? 0) + 1)
        for part in [ControlPart.workspaces, ControlPart.groups, ControlPart.jobs] {
            #expect(source.partEncodeCounts[part] == counts[part], "\(part) was encoded again")
        }
    }

    /// A change read by two parts encodes both: a workspace removed is in the
    /// `workspaces` part and in the `jobs` part.
    @Test func aChangeReadByTwoPartsEncodesBoth() async throws {
        let (store, _) = makeJobStore(["alpha", "beta"])
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        _ = source.parts()

        store.remove(store.projects[1])
        await heard.next()

        #expect(try decoded(source).map(\.name) == ["alpha"])
        #expect(try jobs(source).map(\.workspace) == [store.projects[0].id])
    }

    /// The `jobs` part is encoded one workspace at a time, and a log line changes what
    /// one entry reads: only that workspace's entry is encoded again, and the part is
    /// still the encoding of the whole list, byte for byte.
    @Test func aLogLineEncodesOnlyItsWorkspacesEntryOfTheJobsPart() async throws {
        let (store, launcher) = makeJobStore(["alpha", "beta", "gamma"])
        applyJobs(store, project: 0, processes: ["web": ProcessConfig(command: "serve")])
        applyJobs(store, project: 1, processes: ["db": ProcessConfig(command: "db")],
                  tests: ["unit": TestConfig(command: "unit")])
        _ = store.processes.process(projectId: store.projects[0].id, name: "web")?.start()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        _ = source.parts()
        let entries = source.jobEntryEncodeCount

        launcher.last.onOutput("hello\n")
        await heard.next()
        let part = try #require(source.parts()[ControlPart.jobs])

        #expect(source.jobEntryEncodeCount == entries + 1)
        #expect(part == (try ControlJSON.encode(ControlStateEncoder.jobs(from: store))))
    }

    /// The order of the workspaces is read, and watched, only when it may have changed.
    /// Observation keeps a registration until one of its properties changes, so a read
    /// of `projects` on every log line would leave one live registration per line until
    /// the list next changed.
    @Test func aLogLineDoesNotReadTheOrderOfTheWorkspacesAgain() async throws {
        let (store, launcher) = makeJobStore(["alpha", "beta"])
        applyJobs(store, processes: ["web": ProcessConfig(command: "serve")])
        _ = store.processes.process(projectId: store.projects[0].id, name: "web")?.start()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        _ = source.parts()
        let reads = source.jobOrderReadCount
        let entries = source.jobEntryEncodeCount

        for line in 0..<100 {
            launcher.last.onOutput("line \(line)\n")
            await heard.next()
        }
        #expect(source.jobEntryEncodeCount == entries + 100)
        #expect(source.jobOrderReadCount == reads)

        let jobsEncodes = source.partEncodeCounts[ControlPart.jobs]
        let entriesBefore = source.jobEntryEncodeCount
        store.toggleCollapsed(store.projects[1])
        await heard.next()
        _ = source.parts()
        #expect(source.jobOrderReadCount == reads + 1)
        // Put together again from the entries it has: no entry, so no encode, counted.
        #expect(source.jobEntryEncodeCount == entriesBefore)
        #expect(source.partEncodeCounts[ControlPart.jobs] == jobsEncodes)
        #expect(source.parts()[ControlPart.jobs] == (try ControlJSON.encode(ControlStateEncoder.jobs(from: store))))
    }

    /// The limit is measured on the part as it is put together: a `jobs` part over it is
    /// not offered, and once it fits again the part offered is the whole list's encoding.
    @Test func aJobsPartThatFitsAgainIsOfferedAgain() async throws {
        let (store, _) = makeJobStore(["alpha", "beta"])
        applyJobs(store, project: 1, processes: ["web": ProcessConfig(command: "serve")])
        let part = try #require(ControlStateSource(store: store).parts()[ControlPart.jobs])
        let size = ControlCodec.text(for: .state(part: ControlPart.jobs, value: part)).utf8.count
        let source = ControlStateSource(store: store, maxMessageSize: size)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        #expect(source.parts()[ControlPart.jobs] == part)

        applyJobs(store, project: 0,
                  processes: [String(repeating: "x", count: 200): ProcessConfig(command: "p")])
        await heard.next()
        #expect(source.parts()[ControlPart.jobs] == nil)

        applyJobs(store, project: 0)
        await heard.next()
        #expect(source.parts()[ControlPart.jobs] == part)
    }

    /// `jobsShapeVersion` is what lets a session hold a `jobs` part: it must stay for a
    /// change of `log_end` alone and for a change that leaves the part as it is, and move
    /// for every other change of the part, or a real change is held behind a log line.
    @Test func theShapeVersionMovesForEveryChangeButTheLogEnd() async throws {
        let (store, launcher) = makeJobStore(["alpha", "beta"])
        let alpha = store.projects[0].id
        let beta = store.projects[1].id
        let web = ProcessConfig(command: "serve", kind: .longRunning)
        let once = ProcessConfig(command: "once", kind: .shortRunning)
        let lint = CheckConfig(command: "lint", message: "Fix lint")
        applyJobs(store, project: 0, processes: ["web": web, "once": once])
        applyJobs(store, project: 1, checks: ["lint": lint])
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        func version() -> Int {
            _ = source.parts()
            return source.jobsShapeVersion
        }
        func launch(_ command: String) -> FakeLaunch { launcher.launches.last { $0.command == command }! }
        let process = { (name: String) in store.processes.process(projectId: alpha, name: name)! }
        #expect(process("web").start())
        var last = version()
        func expectStays(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) {
            let now = version()
            #expect(now == last, "it moved for \(step)", sourceLocation: sourceLocation)
            last = now
        }
        func expectMoves(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) {
            let now = version()
            #expect(now != last, "it stayed for \(step)", sourceLocation: sourceLocation)
            last = now
        }

        launch("serve").onOutput("one\ntwo\n")
        expectStays("a log line")
        process("web").clearLog()
        expectStays("a clear")
        store.toggleCollapsed(store.projects[1])
        expectStays("a collapse")

        #expect(process("once").start())
        expectMoves("a state")
        launch("once").onExit(3)
        expectMoves("a failed exit")
        #expect(process("once").start())
        launch("once").onExit(4)
        expectMoves("an exit code alone")

        applyJobs(store, project: 0, processes: ["web": web, "once": once, "extra": web])
        expectMoves("a row added")
        applyJobs(store, project: 0, processes: ["web": web, "once": once])
        expectMoves("a row removed")

        #expect(store.checkSupervisor.run(projectId: beta, name: "lint"))
        launch("lint").onOutput("3 problems\n")
        launch("lint").onExit(1)
        _ = version()
        last = version()
        while try jobs(source)[1].checks[0].actionNeeded == nil { await heard.next() }
        expectMoves("a check's first verdict")
        #expect(store.checkSupervisor.run(projectId: beta, name: "lint"))
        launch("lint").onExit(0)
        last = version()
        while try jobs(source)[1].checks[0].actionNeeded != false { await heard.next() }
        expectMoves("a check's changed verdict")

        applyJobs(store, project: 0, processes: ["once": once])
        #expect(process("web").state == .orphaned)
        expectMoves("an orphan")

        _ = try store.addProject(url: makeFolder(named: "gamma"))
        expectMoves("a workspace added")
        store.moveToEnd(id: alpha)
        expectMoves("a workspace moved")
        store.remove(store.projects.first { $0.id == beta }!)
        expectMoves("a workspace removed")
    }

    /// With no workspaces the part is an empty list, as the whole list encodes.
    @Test func theJobsPartOfAStoreWithNoWorkspacesIsAnEmptyList() throws {
        let (store, _) = makeJobStore([])
        let part = try #require(ControlStateSource(store: store).parts()[ControlPart.jobs])
        #expect(part == (try ControlJSON.encode(ControlStateEncoder.jobs(from: store))))
        #expect(String(decoding: part, as: UTF8.self) == "[]")
    }

    /// Names and a check's text with what JSON has to escape, a slash, and text that is
    /// not ASCII are joined as the whole list writes them.
    @Test func theJobsPartWithSpecialCharactersIsTheWholeListsEncoding() async throws {
        let (store, launcher) = makeJobStore(["alpha", "beta"])
        let id = store.projects[1].id
        let odd = #"say "hi" \ to/ Zoë ünïcödé 日本 🚀"#
        applyJobs(store, project: 0, processes: [odd: ProcessConfig(command: "serve")])
        applyJobs(store, project: 1, tests: ["t\u{00E9}st \"1\"": TestConfig(command: "t")],
                  checks: ["l\\int 🚀": CheckConfig(command: "lint", message: "Fix \"it\" / now ✓")])
        #expect(store.checkSupervisor.run(projectId: id, name: "l\\int 🚀"))
        launcher.last.onOutput("bad \"quote\" \\ back/slash\nnew line é 🚀\n")
        launcher.last.onExit(1)
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        while try jobs(source)[1].checks[0].actionNeeded == nil {
            await heard.next()
        }
        let part = try #require(source.parts()[ControlPart.jobs])
        #expect(part == (try ControlJSON.encode(ControlStateEncoder.jobs(from: store))))
        #expect(try jobs(source)[0].processes[0].name == odd)
    }

    /// The part is the encoding of the whole list after every kind of change to the
    /// list itself: a workspace added, moved, given jobs, and removed.
    @Test func theJobsPartIsTheWholeListsEncodingAfterTheListChanges() async throws {
        let (store, _) = makeJobStore(["alpha", "beta"])
        applyJobs(store, project: 1, processes: ["db": ProcessConfig(command: "db")])
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        func expectWhole(_ step: String) throws {
            let part = try #require(source.parts()[ControlPart.jobs])
            #expect(part == (try ControlJSON.encode(ControlStateEncoder.jobs(from: store))), "after \(step)")
        }
        try expectWhole("the start")

        _ = try store.addProject(url: makeFolder(named: "gamma"))
        await heard.next()
        try expectWhole("a workspace added")

        store.moveToEnd(id: store.projects[0].id)
        await heard.next()
        try expectWhole("a workspace moved")

        applyJobs(store, project: 2, checks: ["lint": CheckConfig(command: "lint")])
        await heard.next()
        try expectWhole("jobs given")

        store.remove(store.projects[1])
        await heard.next()
        try expectWhole("a workspace removed")
        #expect(try jobs(source).map(\.workspace) == store.projects.map(\.id))
    }

    @Test func aNewCheckResultAloneIsReported() async throws {
        let (store, launcher) = makeJobStore()
        let id = store.projects[0].id
        applyJobs(store, checks: ["lint": CheckConfig(command: "lint", message: "Fix lint")])
        #expect(store.checkSupervisor.run(projectId: id, name: "lint"))
        launcher.last.onOutput("bad\n")
        launcher.last.onExit(1)
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        // The run's exit changed the state already; wait until the result is in.
        while try jobs(source)[0].checks[0].actionNeeded == nil {
            await heard.next()
        }
        let row = try jobs(source)[0].checks[0]
        #expect(row.actionNeeded == true)
        #expect(row.message == "Fix lint")
        #expect(row.detail == "bad")
    }

    @Test func thePartDecodesWithThePackagesType() throws {
        let (store, _) = makeJobStore()
        applyJobs(store, processes: ["web": ProcessConfig(command: "serve", kind: .daemon)],
                  tests: ["unit": TestConfig(command: "t")])
        let source = ControlStateSource(store: store)
        let decoded = try jobs(source)
        #expect(decoded == ControlStateEncoder.jobs(from: store))
        #expect(decoded[0].processes[0].kind == "daemon")
        let json = try text(of: source, ControlPart.jobs)
        #expect(json.contains(#""log_end""#))
    }

    // MARK: The config part

    /// A store whose workspaces have the given `wietty.json` (nil for none), each file read and
    /// approved, on fake launchers.
    private func makeConfigStore(_ configs: [WorkspaceConfig?], approve: Bool = true,
                                 service: FakeTerminalService = FakeTerminalService())
        throws -> (store: ProjectStore, launcher: FakeProcessLauncher, folders: [URL]) {
        let launcher = FakeProcessLauncher()
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.controlstate.config.\(UUID().uuidString)")!,
                                 service: service, gitProvider: FakeGitInfoProvider(),
                                 processSupervisor: ProcessSupervisor(launcher: launcher),
                                 testSupervisor: TestSupervisor(launcher: launcher),
                                 checkSupervisor: CheckSupervisor(launcher: launcher))
        var folders: [URL] = []
        for (index, config) in configs.enumerated() {
            let folder = makeFolder(named: "config-\(index)")
            if let config { _ = try ConfigFile.write(config, in: folder) }
            try store.addProject(url: folder)
            folders.append(folder)
        }
        if approve { try store.approveAllPending() }
        return (store, launcher, folders)
    }

    private func configEntries(_ source: ControlStateSource) throws -> [WorkspaceConfigState] {
        try ControlJSON.decode([WorkspaceConfigState].self, from: try #require(source.parts()[ControlPart.config]))
    }

    private var fullConfig: WorkspaceConfig {
        WorkspaceConfig(
            name: nil,
            agents: [WorkspaceConfig.Agent(slot: "agent", type: "claude"),
                     WorkspaceConfig.Agent(slot: "coder", type: "aider", fixedNaming: true, prefix: "AI")],
            terminals: ["shell", "logs"],
            processes: ["web": ProcessConfig(command: "serve", kind: .daemon, stop: "stop", status: "status",
                                             autoStart: false, autoRestart: true,
                                             restartWhenChanged: ["a.txt"], env: ["PORT": "80"],
                                             allowEmptyVars: true, shellInit: ["nvm use"]),
                        "api": ProcessConfig(command: "api"), "db": ProcessConfig(command: "db")],
            tests: ["unit": TestConfig(command: "t", env: ["K": "v"], allowEmptyVars: true, shellInit: ["x"]),
                    "all": TestConfig(command: "a"), "feature": TestConfig(command: "f")],
            checks: ["lint": CheckConfig(command: "l", message: "Fix lint", watch: "l.lock"),
                     "bin": CheckConfig(command: "b", message: ""), "fmt": CheckConfig(command: "f", message: "")],
            shellInit: ["export A=1"])
    }

    @Test func theEntryOfAWorkspaceWithNoFileIsEmptyAndNotInSync() throws {
        let (store, _, _) = try makeConfigStore([nil])
        let source = ControlStateSource(store: store)
        let id = store.projects[0].id
        #expect(try configEntries(source) == [WorkspaceConfigState(workspace: id)])
    }

    @Test func theEntryOfAnApprovedFileCarriesEveryFieldAndSortsByName() throws {
        let (store, _, _) = try makeConfigStore([fullConfig])
        let source = ControlStateSource(store: store)
        let entry = try #require(try configEntries(source).first)
        let project = store.projects[0]

        #expect(entry.workspace == project.id)
        #expect(entry.sync && !entry.changed && entry.pending.isEmpty && entry.error == nil)
        #expect(entry.shellInit == ["export A=1"])
        #expect(entry.processes.map(\.name) == ["api", "db", "web"])
        #expect(entry.processes[2].value == ProcessValue(
            command: "serve", kind: "daemon", stop: "stop", status: "status", autoStart: false, autoRestart: true,
            restartWhenChanged: ["a.txt"], env: ["PORT": "80"], allowEmptyVars: true, shellInit: ["nvm use"]))
        #expect(entry.processes[0].value == ProcessValue(command: "api"))
        #expect(entry.tests.map(\.name) == ["all", "feature", "unit"])
        #expect(entry.tests[2].value == TestValue(command: "t", env: ["K": "v"], allowEmptyVars: true, shellInit: ["x"]))
        #expect(entry.checks.map(\.name) == ["bin", "fmt", "lint"])
        #expect(entry.checks[2].value == CheckValue(command: "l", message: "Fix lint", watch: "l.lock"))
        let agents = project.terminals.filter { $0.kind == .claude }
        #expect(entry.agents == [
            AgentRowDefinition(row: agents[0].id, slot: "agent", type: "claude"),
            AgentRowDefinition(row: agents[1].id, slot: "coder", type: "aider", prefix: "AI", fixedNaming: true)])
        let terminals = project.terminals.filter { $0.kind == .terminal }
        #expect(entry.terminals == [TerminalRowDefinition(row: terminals[0].id, slot: "shell"),
                                    TerminalRowDefinition(row: terminals[1].id, slot: "logs")])
    }

    @Test func theEntryOfAFileThatWaitsHasItsLinesAndNoDefinitions() throws {
        let (store, _, _) = try makeConfigStore([fullConfig], approve: false)
        let source = ControlStateSource(store: store)
        let id = store.projects[0].id
        let entry = try #require(try configEntries(source).first)

        #expect(!entry.pending.isEmpty)
        #expect(entry.pending == store.pendingConfigApprovals[id])
        #expect(entry.processes.isEmpty && entry.tests.isEmpty && entry.checks.isEmpty)
    }

    @Test func theEntryOfAnUnreadableFileHasItsErrorAndIsInSync() throws {
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.controlstate.config.\(UUID().uuidString)")!,
                                 service: FakeTerminalService())
        let folder = makeFolder(named: "broken")
        try Data("{ not json".utf8).write(to: ConfigFile.url(in: folder))
        try store.addProject(url: folder)
        let source = ControlStateSource(store: store)
        let entry = try #require(try configEntries(source).first)

        #expect(entry.error == store.configReadErrors[store.projects[0].id])
        #expect(entry.error?.isEmpty == false)
        #expect(entry.sync)
    }

    @Test func theEntryOfAChangeOnDiskIsChanged() throws {
        let (store, _, folders) = try makeConfigStore([fullConfig])
        let id = store.projects[0].id
        var changed = fullConfig
        changed.shellInit = ["export B=2"]
        _ = try ConfigFile.write(changed, in: folders[0])
        store.configFileDidChange(id)
        let source = ControlStateSource(store: store)
        let entry = try #require(try configEntries(source).first)

        #expect(entry.changed)
        #expect(entry.shellInit == ["export A=1"], "what is applied, never what the file says")
    }

    @Test func thePartIsTheWholeListsEncodingAlsoAfterAnEditAndWithNoWorkspaces() async throws {
        let (store, _, _) = try makeConfigStore([fullConfig, nil])
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        #expect(try #require(source.parts()[ControlPart.config])
            == (try ControlJSON.encode(ControlStateEncoder.config(from: store))))

        try store.addProcess(name: "worker", config: ProcessConfig(command: "w"), for: store.projects[0].id)
        await heard.next()
        let part = try #require(source.parts()[ControlPart.config])
        #expect(part == (try ControlJSON.encode(ControlStateEncoder.config(from: store))))
        #expect(try configEntries(source)[0].processes.map(\.name) == ["api", "db", "web", "worker"])

        let (empty, _, _) = try makeConfigStore([])
        #expect(try text(of: ControlStateSource(store: empty), ControlPart.config) == "[]")
    }

    @Test func anEditEncodesOnlyItsWorkspacesEntry() async throws {
        let (store, _, _) = try makeConfigStore([fullConfig, fullConfig, fullConfig])
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        _ = source.parts()
        let entries = source.configEntryEncodeCount
        let encodes = source.partEncodeCounts[ControlPart.config]

        try store.addProcess(name: "worker", config: ProcessConfig(command: "w"), for: store.projects[0].id)
        await heard.next()
        _ = source.parts()

        #expect(source.configEntryEncodeCount == entries + 1)
        #expect(source.partEncodeCounts[ControlPart.config] == (encodes ?? 0) + 1)
    }

    @Test func anInputThatChangesNoEntryReadsTheStoreOnceAndEncodesNothing() async throws {
        let (store, _, _) = try makeConfigStore([fullConfig, fullConfig])
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = try #require(source.parts()[ControlPart.config])
        let reads = source.configReadCount
        let entries = source.configEntryEncodeCount
        let encodes = source.partEncodeCounts[ControlPart.config]

        store.toggleCollapsed(store.projects[1])
        await heard.next()

        #expect(try #require(source.parts()[ControlPart.config]) == before)
        #expect(source.configReadCount == reads + 1)
        #expect(source.configEntryEncodeCount == entries)
        #expect(source.partEncodeCounts[ControlPart.config] == encodes)
    }

    /// What a logging process costs: nothing of the `config` part. Reading it again would
    /// leave one more registration per line.
    @Test func aLoggingProcessAndALiveTitleDoNotReadOrEncodeTheConfigPart() async throws {
        let service = FakeTerminalService()
        service.handles = [TerminalHandle(sessionId: "sess-live", windowId: "w1")]
        let (store, launcher, _) = try makeConfigStore([fullConfig, fullConfig], service: service)
        let opened = try await store.openSessionThrowing(for: store.projects[0], kind: .claude)
        #expect(opened.sessionId == "sess-live")
        _ = store.processes.process(projectId: store.projects[0].id, name: "web")?.start()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        _ = source.parts()
        let reads = source.configReadCount
        let entries = source.configEntryEncodeCount
        let encodes = source.partEncodeCounts[ControlPart.config]

        for line in 0..<100 {
            launcher.last.onOutput("line \(line)\n")
            await heard.next()
        }
        let labels = store.liveLabels
        store.handle(.title(sessionId: "sess-live", name: "running tests"))
        #expect(store.liveLabels != labels, "the title reached the store")
        await oneMoreTurn()
        _ = source.parts()

        #expect(source.configReadCount == reads)
        #expect(source.configEntryEncodeCount == entries)
        #expect(source.partEncodeCounts[ControlPart.config] == encodes)
    }

    @Test func eachInputOfTheConfigPartAloneIsReported() async throws {
        // An edit.
        do {
            let (store, _, _) = try makeConfigStore([fullConfig])
            let source = ControlStateSource(store: store)
            let heard = Heard()
            _ = source.subscribe { heard.call() }
            let before = try #require(source.parts()[ControlPart.config])
            try store.addProcess(name: "worker", config: ProcessConfig(command: "w"), for: store.projects[0].id)
            await heard.next()
            #expect(source.parts()[ControlPart.config] != before, "an edit")
        }
        // A file that waits.
        do {
            let (store, _, folders) = try makeConfigStore([fullConfig])
            let id = store.projects[0].id
            var changed = fullConfig
            changed.processes?["new"] = ProcessConfig(command: "brand-new-command")
            _ = try ConfigFile.write(changed, in: folders[0])
            let source = ControlStateSource(store: store)
            let heard = Heard()
            _ = source.subscribe { heard.call() }
            let before = try #require(source.parts()[ControlPart.config])
            try store.applyConfigChanges(for: id)
            await heard.next()
            #expect(try configEntries(source)[0].pending.isEmpty == false, "a pending approval")
            #expect(source.parts()[ControlPart.config] != before)
        }
        // A change on disk.
        do {
            let (store, _, folders) = try makeConfigStore([fullConfig])
            var changed = fullConfig
            changed.shellInit = ["other"]
            _ = try ConfigFile.write(changed, in: folders[0])
            let source = ControlStateSource(store: store)
            let heard = Heard()
            _ = source.subscribe { heard.call() }
            let before = try #require(source.parts()[ControlPart.config])
            store.configFileDidChange(store.projects[0].id)
            await heard.next()
            #expect(try configEntries(source)[0].changed, "a change on disk")
            #expect(source.parts()[ControlPart.config] != before)
        }
        // A read error.
        do {
            let (store, _, folders) = try makeConfigStore([fullConfig])
            let source = ControlStateSource(store: store)
            let heard = Heard()
            _ = source.subscribe { heard.call() }
            let before = try #require(source.parts()[ControlPart.config])
            try Data("{ not json".utf8).write(to: ConfigFile.url(in: folders[0]))
            try store.applyConfigChanges(for: store.projects[0].id)
            await heard.next()
            #expect(try configEntries(source)[0].error != nil, "a read error")
            #expect(source.parts()[ControlPart.config] != before)
        }
        // Sync turned on.
        do {
            let (store, _, _) = try makeConfigStore([nil])
            let source = ControlStateSource(store: store)
            let heard = Heard()
            _ = source.subscribe { heard.call() }
            let before = try #require(source.parts()[ControlPart.config])
            try store.enableConfigSync(for: store.projects[0].id)
            await heard.next()
            #expect(try configEntries(source)[0].sync, "sync on")
            #expect(source.parts()[ControlPart.config] != before)
        }
    }

    @Test func aWorkspaceRemovedLeavesThePartAndItsCache() async throws {
        let (store, _, _) = try makeConfigStore([fullConfig, fullConfig])
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        _ = source.parts()
        let removed = store.projects[1]

        store.remove(removed)
        await heard.next()
        #expect(try configEntries(source).map(\.workspace) == [store.projects[0].id])

        let entries = source.configEntryEncodeCount
        let folder = makeFolder(named: "again")
        _ = try ConfigFile.write(fullConfig, in: folder)
        try store.addProject(url: folder)
        try store.approveAllPending()
        await heard.next()
        #expect(try configEntries(source).count == 2)
        #expect(source.configEntryEncodeCount == entries + 1, "the new workspace's entry is encoded, the first one's is held")
    }

    @Test func aRunningRowDroppedFromTheFileIsLocalOnlyInTheWorkspacesPart() async throws {
        let service = FakeTerminalService()
        service.handles = [TerminalHandle(sessionId: "s1", windowId: "w1"), TerminalHandle(sessionId: "s2", windowId: "w1")]
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.controlstate.config.\(UUID().uuidString)")!,
                                 service: service)
        let folder = makeFolder(named: "local")
        try store.addProject(url: folder)
        try store.enableConfigSync(for: store.projects[0].id)
        await store.openClaude(for: store.projects[0])
        await store.openClaude(for: store.projects[0])
        _ = try ConfigFile.write(
            WorkspaceConfig(name: nil, agents: [WorkspaceConfig.Agent(slot: "Claude 1", type: "claude")], terminals: []),
            in: folder)
        let dropped = store.projects[0].terminals[1].id
        store.reconcileWithFile(store.projects[0].id)
        let source = ControlStateSource(store: store)

        let rows = try decoded(source)[0].terminals
        #expect(rows.map(\.localOnly) == [false, true])
        #expect(rows[1].id == dropped)
        let json = try text(of: source, ControlPart.workspaces)
        #expect(json.components(separatedBy: #""local_only":true"#).count == 2)
        #expect(json.components(separatedBy: "local_only").count == 2, "no other row has the key")
    }

    /// The `config` part of the load check's 12 workspaces, and of one workspace with 50
    /// processes of 4 KiB of environment each, against a quarter of the message limit.
    @Test func theConfigPartStaysWellUnderTheMessageLimit() throws {
        let limit = ControlProtocol.maxMessageSize / 4
        let sandbox = try makeConfigStore((0..<12).map {
            JobsLoadSandbox.config(index: $0, writers: [("writer-a", "yes"), ("writer-b", "yes"), ("writer-c", "yes")])
        })
        let twelve = try #require(ControlStateSource(store: sandbox.store).parts()[ControlPart.config])
        print("CONFIGSIZE 12 workspaces \(twelve.count) of \(ControlProtocol.maxMessageSize)")
        #expect(twelve.count <= limit)

        let env = Dictionary(uniqueKeysWithValues: (0..<64).map {
            (String(format: "KEY_%012d", $0), String(repeating: "v", count: 48))
        })
        #expect(env.keys.allSatisfy { $0.count == 16 })
        let heavy = WorkspaceConfig(
            name: nil, agents: [], terminals: [],
            processes: Dictionary(uniqueKeysWithValues: (0..<50).map {
                (String(format: "process-%02d", $0), ProcessConfig(command: "serve", env: env))
            }))
        let one = try makeConfigStore([heavy])
        let source = ControlStateSource(store: one.store)
        let part = try #require(source.parts()[ControlPart.config])
        print("CONFIGSIZE 50 processes of 4 KiB env \(part.count) of \(ControlProtocol.maxMessageSize)")
        #expect(try configEntries(source)[0].processes.count == 50)
        #expect(part.count <= limit)
    }

    // MARK: The settings part

    private func settingsStore() -> ProjectStore {
        let (store, _) = makeSmallStore()
        store.scrollbackLines = 5000
        store.checkIntervals = CheckIntervals(fast: 7, normal: 40, slow: 300)
        store.remoteEnabled = true
        store.remotePort = 4100
        store.mcpPort = 4200
        return store
    }

    /// The part's literal bytes: the keys are `ControlJSON`'s, sorted, and a nil is left out.
    private func settingsText(_ store: ProjectStore) throws -> String {
        String(decoding: try ControlJSON.encode(ControlStateEncoder.settings(from: store)), as: UTF8.self)
    }

    private let settingsHead = #"{"check_intervals":{"fast":7,"normal":40,"slow":300},"#
    private let settingsTail = #""notification_source":"osc-9-777","remote":{"enabled":true,"port":4100},"scrollback_lines":5000}"#

    @Test func theSettingsPartOfAStoppedMCPServerHasNoStatusPortAndNoMessage() throws {
        let store = settingsStore()
        store.mcpStatus = .stopped
        #expect(try settingsText(store) == settingsHead + #""mcp":{"port":4200,"status":"stopped"},"# + settingsTail)
    }

    @Test func theSettingsPartOfAStartingMCPServerSpeaksOfItsPort() throws {
        let store = settingsStore()
        store.mcpPort = 4300
        store.mcpStatus = .starting(port: 4200)
        #expect(try settingsText(store)
                == settingsHead + #""mcp":{"port":4300,"status":"starting","status_port":4200},"# + settingsTail)
    }

    @Test func theSettingsPartOfARunningMCPServerSpeaksOfItsPort() throws {
        let store = settingsStore()
        store.mcpStatus = .running(port: 4200)
        #expect(try settingsText(store)
                == settingsHead + #""mcp":{"port":4200,"status":"running","status_port":4200},"# + settingsTail)
    }

    @Test func theSettingsPartOfAFailedMCPServerCarriesItsReason() throws {
        let store = settingsStore()
        store.mcpStatus = .failed(port: 4200, message: "Address in use")
        #expect(try settingsText(store)
                == settingsHead + #""mcp":{"message":"Address in use","port":4200,"status":"failed","status_port":4200},"#
                + settingsTail)
    }

    @Test(arguments: [(NotificationSource.desktopNotifications, "osc-9-777"),
                      (NotificationSource.programStatus, "osc-7501")])
    func theSettingsPartCarriesTheNotificationSourceAsTheWireNamesIt(source: NotificationSource,
                                                                     expected: String) throws {
        let store = settingsStore()
        store.notificationSource = source
        #expect(try settingsText(store).contains(#""notification_source":"\#(expected)""#))
        #expect(ControlStateEncoder.settings(from: store).notificationSource == expected)
    }

    @Test func theSettingsPartCarriesTheRemoteStartupErrorOnlyWhileThereIsOne() throws {
        let store = settingsStore()
        store.remoteStartupError = "Port 4100 is in use"
        #expect(try settingsText(store).contains(#""remote":{"enabled":true,"error":"Port 4100 is in use","port":4100}"#))
        store.remoteStartupError = nil
        #expect(try settingsText(store).contains(#""remote":{"enabled":true,"port":4100}"#))
    }

    @Test func theSettingsPartHoldsNothingOfTheToken() throws {
        let store = settingsStore()
        let token = store.remoteToken.value
        #expect(token.count >= 8)
        store.mcpStatus = .failed(port: 4200, message: "Address in use")
        store.remoteStartupError = "Port 4100 is in use"
        let source = ControlStateSource(store: store)
        let part = String(decoding: try #require(source.parts()[ControlPart.settings]), as: UTF8.self)
        // A Bool, so a failure prints no token.
        let leaked = part.contains(token)
        #expect(!leaked)
        #expect(part == (try settingsText(store)))
    }

    @Test func theSettingsPartCarriesTheServer() throws {
        let store = settingsStore()
        let info = ServerInfo(build: "A+B", setupError: "x")
        let source = ControlStateSource(store: store, serverInfo: info)
        let value = try ControlJSON.decode(ServerSettings.self, from: try #require(source.parts()[ControlPart.settings]))
        #expect(value.server == info)
        #expect(value == ControlStateEncoder.settings(from: store, server: info))
    }

    @Test func theServerIsOnTheWireUnderItsSnakeCaseKeys() throws {
        let source = ControlStateSource(store: settingsStore(), serverInfo: ServerInfo(build: "A+B", setupError: "x"))
        let data = try #require(source.parts()[ControlPart.settings])
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let server = try #require(object["server"] as? [String: Any])
        #expect(server["build"] as? String == "A+B")
        #expect(server["setup_error"] as? String == "x")
    }

    @Test func aServerWithNoSetupErrorLeavesTheKeyOut() throws {
        let source = ControlStateSource(store: settingsStore(), serverInfo: ServerInfo(build: "A+B", setupError: nil))
        let data = try #require(source.parts()[ControlPart.settings])
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let server = try #require(object["server"] as? [String: Any])
        #expect(server["setup_error"] == nil)
        #expect(Array(server.keys) == ["build"])
    }

    @Test func noServerInfoIsNotEncoded() throws {
        let store = settingsStore()
        let source = ControlStateSource(store: store)
        let data = try #require(source.parts()[ControlPart.settings])
        #expect(!String(decoding: data, as: UTF8.self).contains("\"server\""))
        #expect(try ControlJSON.decode(ServerSettings.self, from: data).server == nil)
    }

    @Test func theSourceOffersTheSettingsPartLikeAnyOther() throws {
        let store = settingsStore()
        let source = ControlStateSource(store: store)
        let value = try ControlJSON.decode(ServerSettings.self, from: try #require(source.parts()[ControlPart.settings]))
        #expect(value == ControlStateEncoder.settings(from: store))
    }

    /// Each field the part encodes, set to a value that differs from `settingsStore()`'s.
    private enum SettingsField: String, CaseIterable, CustomTestStringConvertible {
        case scrollbackLines, fast, normal, slow, notificationSource, remoteEnabled, remotePort
        case remoteStartupError, mcpPort, mcpStatus
        var testDescription: String { rawValue }

        @MainActor func change(_ store: ProjectStore) {
            switch self {
            case .scrollbackLines: store.scrollbackLines = 6000
            case .fast: store.checkIntervals.fast = 9
            case .normal: store.checkIntervals.normal = 50
            case .slow: store.checkIntervals.slow = 400
            case .notificationSource: store.notificationSource = .programStatus
            case .remoteEnabled: store.remoteEnabled = false
            case .remotePort: store.remotePort = 4101
            case .remoteStartupError: store.remoteStartupError = "Port in use"
            case .mcpPort: store.mcpPort = 4201
            case .mcpStatus: store.mcpStatus = .running(port: 4200)
            }
        }
    }

    @Test(arguments: SettingsField.allCases)
    private func aSettingChangeAloneIsReportedAndEncodesTheSettingsPartAlone(field: SettingsField) async throws {
        let store = settingsStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()
        let counts = source.partEncodeCounts

        field.change(store)
        await heard.next()
        let after = source.parts()

        #expect(after[ControlPart.settings] != before[ControlPart.settings])
        #expect(source.partEncodeCounts[ControlPart.settings] == (counts[ControlPart.settings] ?? 0) + 1)
        for part in [ControlPart.workspaces, ControlPart.agents, ControlPart.groups, ControlPart.config,
                     ControlPart.jobs] {
            #expect(source.partEncodeCounts[part] == counts[part], "\(part) was encoded again")
        }
    }

    @Test func aMCPStatusChangeIsReported() async throws {
        let store = settingsStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()[ControlPart.settings]

        store.mcpStatus = .running(port: 4200)
        await heard.next()

        #expect(source.parts()[ControlPart.settings] != before)
    }

    @Test func aJobsLogLineAndARowAddedDoNotEncodeTheSettingsPart() async throws {
        let (store, launcher) = makeJobStore()
        applyJobs(store, processes: ["web": ProcessConfig(command: "serve")])
        _ = store.processes.process(projectId: store.projects[0].id, name: "web")?.start()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        _ = source.parts()
        let encodes = source.partEncodeCounts[ControlPart.settings]
        #expect(encodes != nil)

        launcher.last.onOutput("hello\n")
        await heard.next()
        _ = source.parts()
        #expect(store.declareTerminalRow(slot: UUID().uuidString, for: store.projects[0].id))
        await heard.next()
        _ = source.parts()

        #expect(source.partEncodeCounts[ControlPart.settings] == encodes)
    }

    // MARK: The notices part

    private func noticesText(_ store: ProjectStore) throws -> String {
        String(decoding: try ControlJSON.encode(ControlStateEncoder.notices(from: store)), as: UTF8.self)
    }

    @Test func theNoticesPartOfAStoreWithNoneIsAnEmptyList() throws {
        let (store, _) = makeSmallStore()
        #expect(ControlStateEncoder.notices(from: store).isEmpty)
        #expect(try noticesText(store) == "[]")
    }

    @Test func theNoticesPartOfOneNoticeCarriesItsIdAndSentence() throws {
        let (store, _) = makeSmallStore()
        let sentence = "Could not save settings: the disk is full."
        let id = try #require(store.notices.raise(sentence))
        #expect(ControlStateEncoder.notices(from: store) == [ServerNotice(id: id, message: sentence)])
        #expect(try noticesText(store) == #"[{"id":"\#(id.uuidString)","message":"\#(sentence)"}]"#)
    }

    @Test func theNoticesPartOfTwoNoticesIsInTheOrderTheyWereRaised() throws {
        let (store, _) = makeSmallStore()
        let first = try #require(store.notices.raise("first"))
        let second = try #require(store.notices.raise("second"))
        #expect(ControlStateEncoder.notices(from: store).map(\.id) == [first, second])
        #expect(try noticesText(store) == #"[{"id":"\#(first.uuidString)","message":"first"},"#
                + #"{"id":"\#(second.uuidString)","message":"second"}]"#)
    }

    @Test func theSourceOffersTheNoticesPartLikeAnyOther() throws {
        let (store, _) = makeSmallStore()
        store.notices.raise("one")
        let source = ControlStateSource(store: store)
        let value = try ControlJSON.decode([ServerNotice].self, from: try #require(source.parts()[ControlPart.notices]))
        #expect(value == ControlStateEncoder.notices(from: store))
    }

    @Test func aNoticeRaisedAndOneDismissedAreReportedAndEncodeTheNoticesPartAlone() async throws {
        let (store, _) = makeSmallStore()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        let before = source.parts()
        let counts = source.partEncodeCounts

        let id = try #require(store.notices.raise("one"))
        await heard.next()
        let raised = source.parts()
        store.notices.dismiss(id: id)
        await heard.next()
        let dismissed = source.parts()

        #expect(raised[ControlPart.notices] != before[ControlPart.notices])
        #expect(dismissed[ControlPart.notices] == before[ControlPart.notices])
        #expect(source.partEncodeCounts[ControlPart.notices] == (counts[ControlPart.notices] ?? 0) + 2)
        for part in [ControlPart.workspaces, ControlPart.agents, ControlPart.groups, ControlPart.config,
                     ControlPart.jobs, ControlPart.settings] {
            #expect(source.partEncodeCounts[part] == counts[part], "\(part) was encoded again")
        }
    }

    @Test func aJobsLogLineAndARowAddedDoNotEncodeTheNoticesPart() async throws {
        let (store, launcher) = makeJobStore()
        applyJobs(store, processes: ["web": ProcessConfig(command: "serve")])
        _ = store.processes.process(projectId: store.projects[0].id, name: "web")?.start()
        let source = ControlStateSource(store: store)
        let heard = Heard()
        _ = source.subscribe { heard.call() }
        _ = source.parts()
        let encodes = source.partEncodeCounts[ControlPart.notices]
        #expect(encodes != nil)

        launcher.last.onOutput("hello\n")
        await heard.next()
        _ = source.parts()
        #expect(store.declareTerminalRow(slot: UUID().uuidString, for: store.projects[0].id))
        await heard.next()
        _ = source.parts()

        #expect(source.partEncodeCounts[ControlPart.notices] == encodes)
    }

    // MARK: job_name on the wire

    /// The three meanings of `job_name`, as the bytes carry them: the empty string for a row
    /// whose terminal ended, no key for a row no job is known for, and a name for an agent back
    /// at its shell, which is `exited` too. So an empty `job_name` is not the same as `exited`.
    @Test func jobNameIsEmptyForAnEndedTerminalAbsentWhenUnknownAndANameForAnAgentAtItsShell() throws {
        let (store, _) = makeStore([("alpha", [
            TerminalRef(label: "Claude 1", sessionId: "sess-A", kind: .claude),
            TerminalRef(label: "Terminal 1", sessionId: "", kind: .terminal),
            TerminalRef(label: "Terminal 2", sessionId: "sess-E", kind: .terminal),
        ])])
        store.handle(.job(sessionId: "sess-A", jobName: "zsh"))
        store.handle(.terminated(sessionId: "sess-E"))
        let refs = store.projects[0].terminals

        func text(_ index: Int) throws -> String {
            String(decoding: try ControlJSON.encode(ControlStateEncoder.row(refs[index], in: store)), as: UTF8.self)
        }

        let agent = try text(0)
        #expect(agent.contains(#""job_name":"zsh""#))
        #expect(agent.contains(#""exited":true"#))
        let unknown = try text(1)
        #expect(!unknown.contains("job_name"))
        #expect(unknown.contains(#""exited":false"#))
        let ended = try text(2)
        #expect(ended.contains(#""job_name":"""#))
        #expect(ended.contains(#""exited":true"#))
        let rows = ControlStateEncoder.workspaces(from: store)[0].terminals
        #expect(rows.map(\.ended) == [false, false, true])
        #expect(rows.map(\.exited) == [true, false, true])
    }
}
