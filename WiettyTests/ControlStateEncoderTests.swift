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
        #expect(Set(source.parts().keys) == [ControlPart.workspaces, ControlPart.agents, ControlPart.groups])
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
            #expect(store.updateConfigRow(
                agent.id, slot: field == "slot" ? "Agent 9" : agent.slot, type: ConfigReconcile.defaultAgentType,
                prefix: field == "prefix" ? "[x]" : "", fixedNaming: field == "fixed naming", for: alpha.id))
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
}
