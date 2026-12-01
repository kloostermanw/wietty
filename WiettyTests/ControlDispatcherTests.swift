import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What a store and a stack asked a frontend to show.
@MainActor
private final class Shown {
    /// Every `StoreEvent.showTerminal`, in order.
    var events: [String] = []
    /// Every display request of the service, in order. Nil is "empty the pane".
    var requests: [String?] = []

    func listen(to store: ProjectStore) {
        store.events.subscribe { [weak self] event in
            if case let .showTerminal(sessionId) = event { self?.events.append(sessionId) }
        }
    }

    func listen(to stack: GhosttyStack) {
        stack.displayRequests.handler = { [weak self] session in self?.requests.append(session) }
    }
}

/// Holds a git check open until the test lets it go, and counts the checks that
/// have begun, which a test waits on with a bounded wait.
@MainActor
final class GitGate {
    /// How many checks have begun.
    private(set) var entries = 0
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func passThrough() async {
        entries += 1
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters = []
    }
}

/// Where a task leaves the dispatcher's answer for the test to read.
@MainActor
private final class Answer {
    var value: Result<Data, ControlError>?
}

final class GatedGitProvider: GitInfoProviding, @unchecked Sendable {
    let gate: GitGate
    init(gate: GitGate) { self.gate = gate }

    func gitSync(for folder: URL) async -> GitSync? {
        await gate.passThrough()
        return GitSync(branch: "feature/gated", behind: 0, ahead: 4, hasUpstream: true,
                       upstreamRef: nil, baseAhead: 0, baseBehind: 0, hasBase: false, baseRef: nil,
                       owner: nil, repo: nil, issueNumber: nil)
    }

    func pullRequestNumber(for folder: URL, branch: String) async -> Int? { nil }
    func ciChecks(for folder: URL, prNumber: Int) async -> ChecksSummary? { nil }
}

@MainActor
@Suite struct ControlDispatcherTests {
    /// What `lastError` holds before every call here, so "untouched" means the very
    /// value and not merely nil.
    private let sentinel = "the alert of the Mac that serves"

    private func makeFolder(named name: String = "proj") -> URL {
        let url = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore(service: TerminalService,
                           gitProvider: GitInfoProviding = FakeGitInfoProvider()) -> ProjectStore {
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: service, gitProvider: gitProvider)
        store.addProject(url: makeFolder())
        store.lastError = sentinel
        return store
    }

    /// A store with one workspace on the fake service, and its dispatcher.
    private func make() -> (dispatcher: ControlDispatcher, store: ProjectStore, fake: FakeTerminalService) {
        let fake = FakeTerminalService()
        let store = makeStore(service: fake)
        return (ControlDispatcher(store: store), store, fake)
    }

    private func params<T: Encodable>(_ value: T) throws -> Data { try ControlJSON.encode(value) }

    private func json(_ text: String) -> Data { Data(text.utf8) }

    private func value<T: Decodable>(_ type: T.Type, of result: Result<Data, ControlError>,
                                     sourceLocation: SourceLocation = #_sourceLocation) throws -> T {
        switch result {
        case let .success(data):
            return try ControlJSON.decode(type, from: data)
        case let .failure(error):
            Issue.record("answered \(error.code): \(error.message)", sourceLocation: sourceLocation)
            throw error
        }
    }

    private func error(of result: Result<Data, ControlError>,
                       sourceLocation: SourceLocation = #_sourceLocation) -> ControlError? {
        switch result {
        case .success:
            Issue.record("answered a result where an error was expected", sourceLocation: sourceLocation)
            return nil
        case let .failure(error):
            return error
        }
    }

    private func isEmptyObject(_ result: Result<Data, ControlError>) -> Bool {
        if case let .success(data) = result { return data == ControlJSON.emptyObject }
        return false
    }

    /// A row with a session, opened through the store as the window opens one.
    private func openRow(in store: ProjectStore, kind: TerminalKind = .terminal) async throws -> TerminalRef {
        try await store.openSessionThrowing(for: store.projects[0], kind: kind)
    }

    /// A row with no session: what a `wietty.json` entry is before it is first opened.
    private func idleRow(in store: ProjectStore) throws -> TerminalRef {
        #expect(store.addTerminalRow(slot: "spare", for: store.projects[0].id))
        return try #require(store.projects[0].terminals.last)
    }

    // MARK: - terminal.open

    @Test func openAnswersTheNewRowAndItsSession() async throws {
        let (dispatcher, store, fake) = make()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let result = await dispatcher.handle(
            method: ControlMethod.terminalOpen,
            params: try params(TerminalOpenParams(workspace: store.projects[0].id, kind: "terminal")))

        let opened = try value(TerminalOpenResult.self, of: result)
        let row = try #require(store.projects[0].terminals.first)
        #expect(store.projects[0].terminals.count == 1)
        #expect(opened == TerminalOpenResult(terminal: row.id, session: "sess-A"))
        #expect(row.kind == .terminal)
        #expect(row.sessionId == "sess-A")
    }

    @Test func openOfAClaudeRowTypesItsLine() async throws {
        let (dispatcher, store, fake) = make()
        let result = await dispatcher.handle(
            method: ControlMethod.terminalOpen,
            params: try params(TerminalOpenParams(workspace: store.projects[0].id, kind: "claude")))

        let opened = try value(TerminalOpenResult.self, of: result)
        #expect(store.projects[0].terminals.first?.kind == .claude)
        #expect(fake.sendCalls.map(\.text) == ["claude\n"])
        #expect(fake.sendCalls.map(\.sessionId) == [opened.session])
    }

    @Test func openOfAnUnknownKindIsInvalid() async throws {
        let (dispatcher, store, fake) = make()
        let result = await dispatcher.handle(
            method: ControlMethod.terminalOpen,
            params: try params(TerminalOpenParams(workspace: store.projects[0].id, kind: "banana")))

        #expect(error(of: result)?.code == "invalid")
        #expect(fake.openCalls.isEmpty)
        #expect(store.projects[0].terminals.isEmpty)
        #expect(store.lastError == sentinel)
    }

    @Test func openInAnUnknownWorkspaceIsNotFound() async throws {
        let (dispatcher, store, fake) = make()
        let result = await dispatcher.handle(
            method: ControlMethod.terminalOpen,
            params: try params(TerminalOpenParams(workspace: UUID(), kind: "terminal")))

        #expect(error(of: result)?.code == "not-found")
        #expect(fake.openCalls.isEmpty)
        #expect(store.lastError == sentinel)
    }

    @Test func aRefusedOpenIsFailedWithTheStoresWords() async throws {
        let (dispatcher, store, fake) = make()
        fake.openErrorToThrow = .failed("no pty left")
        let result = await dispatcher.handle(
            method: ControlMethod.terminalOpen,
            params: try params(TerminalOpenParams(workspace: store.projects[0].id, kind: "terminal")))

        #expect(error(of: result) == ControlError(code: "failed", message: "no pty left"))
        #expect(store.projects[0].terminals.isEmpty)
        #expect(store.lastError == sentinel)
    }

    /// The workspace is removed while its shell is opening: by the time the store
    /// looks again it is not there, which is the store's own `unknownProject`.
    @Test func openInAWorkspaceRemovedMeanwhileIsNotFound() async throws {
        let (dispatcher, store, fake) = make()
        let project = store.projects[0]
        fake.openGate = { store.remove(project) }
        let result = await dispatcher.handle(
            method: ControlMethod.terminalOpen,
            params: try params(TerminalOpenParams(workspace: project.id, kind: "terminal")))

        #expect(error(of: result)?.code == "not-found")
        #expect(store.lastError == sentinel)
    }

    // MARK: - Params that do not decode

    @Test(arguments: [
        ControlMethod.terminalOpen, ControlMethod.terminalActivate, ControlMethod.terminalRestart,
        ControlMethod.terminalStop, ControlMethod.terminalClose,
    ])
    func paramsThatDoNotDecodeAreInvalid(method: String) async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        let workspace = store.projects[0].id.uuidString
        let malformed = [
            "",                                                   // no JSON at all
            "not json",
            "[]",                                                 // not an object
            "null",
            "{}",                                                 // every field missing
            #"{"terminal":"not-a-uuid","workspace":"not-a-uuid","kind":"terminal"}"#,
            #"{"terminal":7,"workspace":7,"kind":"terminal"}"#,   // the wrong type
            #"{"kind":"terminal"}"#,                              // no workspace, no row
            #"{"workspace":"\#(workspace)","kind":7,"terminal":null}"#,
        ]
        for text in malformed {
            let result = await dispatcher.handle(method: method, params: json(text))
            #expect(error(of: result)?.code == "invalid", "\(method) with \(text)")
        }
        // Nothing was done on the way to refusing.
        #expect(fake.openCalls.count == 1)
        #expect(fake.closeCalls.isEmpty)
        #expect(fake.stopCalls.isEmpty)
        #expect(store.projects[0].terminals.map(\.id) == [row.id])
        #expect(store.lastError == sentinel)
    }

    /// A session id is not a row id, even when it is all a client has.
    @Test func aSessionIdWhereARowIdBelongsIsInvalid() async throws {
        let (dispatcher, store, _) = make()
        let row = try await openRow(in: store)
        let result = await dispatcher.handle(method: ControlMethod.terminalStop,
                                             params: json(#"{"terminal":"\#(row.sessionId)"}"#))
        #expect(error(of: result)?.code == "invalid")
        #expect(store.lastError == sentinel)
    }

    @Test(arguments: [
        ControlMethod.terminalActivate, ControlMethod.terminalRestart,
        ControlMethod.terminalStop, ControlMethod.terminalClose,
    ])
    func anUnknownRowIsNotFound(method: String) async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        let result = await dispatcher.handle(method: method, params: try params(TerminalParams(terminal: UUID())))

        #expect(error(of: result)?.code == "not-found")
        #expect(fake.openCalls.count == 1)
        #expect(fake.closeCalls.isEmpty)
        #expect(fake.stopCalls.isEmpty)
        #expect(store.projects[0].terminals == [row])
        #expect(store.lastError == sentinel)
    }

    @Test(arguments: ["", "terminal.rename", "Terminal.Open", "git.refresh ", "workspaces"])
    func anUnknownMethodIsRefused(method: String) async throws {
        let (dispatcher, store, fake) = make()
        let result = await dispatcher.handle(method: method, params: ControlJSON.emptyObject)

        #expect(error(of: result)?.code == "unknown-method")
        #expect(fake.openCalls.isEmpty)
        #expect(store.lastError == sentinel)
    }

    // MARK: - terminal.activate

    @Test func activateOfALiveRowAnswersItsSession() async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        let result = await dispatcher.handle(method: ControlMethod.terminalActivate,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(try value(SessionResult.self, of: result) == SessionResult(session: row.sessionId))
        #expect(fake.focusCalls == [row.sessionId])
        #expect(fake.openCalls.count == 1)
        #expect(store.projects[0].terminals == [row])
    }

    @Test func activateStartsARowWithNoSession() async throws {
        let (dispatcher, store, fake) = make()
        let row = try idleRow(in: store)
        fake.handles = [TerminalHandle(sessionId: "sess-started", windowId: "win-1")]
        let result = await dispatcher.handle(method: ControlMethod.terminalActivate,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(try value(SessionResult.self, of: result) == SessionResult(session: "sess-started"))
        #expect(fake.openCalls.count == 1)
        // Nothing to ask about and nothing to give up: the row never had a session.
        #expect(fake.focusCalls.isEmpty)
        #expect(fake.discardCalls.isEmpty)
        #expect(store.projects[0].terminals.map(\.id) == [row.id])
        #expect(store.projects[0].terminals[0].sessionId == "sess-started")
    }

    @Test func activateReopensARowWhoseSessionIsGone() async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        fake.focusResult = FocusResult(found: false, jobName: nil, jobKnown: false)
        let result = await dispatcher.handle(method: ControlMethod.terminalActivate,
                                             params: try params(TerminalParams(terminal: row.id)))

        let session = try value(SessionResult.self, of: result).session
        #expect(session != row.sessionId)
        #expect(store.projects[0].terminals[0].sessionId == session)
        #expect(fake.discardCalls == [row.sessionId])
    }

    @Test func aRefusedActivateIsFailedWithTheStoresWords() async throws {
        let (dispatcher, store, fake) = make()
        let row = try idleRow(in: store)
        fake.openErrorToThrow = .failed("the shell would not start")
        let result = await dispatcher.handle(method: ControlMethod.terminalActivate,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(error(of: result) == ControlError(code: "failed", message: "the shell would not start"))
        #expect(store.projects[0].terminals[0].sessionId.isEmpty)
        #expect(store.lastError == sentinel)
    }

    /// The store reports success and the row still has nothing to attach to, which is
    /// what a service that hands back an empty session id makes of it.
    @Test func anActivateThatLeavesNoSessionIsFailed() async throws {
        let (dispatcher, store, fake) = make()
        let row = try idleRow(in: store)
        fake.handles = [TerminalHandle(sessionId: "", windowId: "win-1")]
        let result = await dispatcher.handle(method: ControlMethod.terminalActivate,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(error(of: result)?.code == "failed")
        #expect(store.lastError == sentinel)
    }

    /// The row is removed while its shell is opening.
    @Test func activateOfARowRemovedMeanwhileIsNotFound() async throws {
        let (dispatcher, store, fake) = make()
        let row = try idleRow(in: store)
        fake.handles = [TerminalHandle(sessionId: "sess-orphan", windowId: "win-1")]
        fake.openGate = { store.removeTerminal(row, in: store.projects[0]) }
        let result = await dispatcher.handle(method: ControlMethod.terminalActivate,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(error(of: result)?.code == "not-found")
        // The shell that was opening is not left behind.
        #expect(fake.closeCalls == ["sess-orphan"])
        #expect(store.lastError == sentinel)
    }

    /// Two clients start one idle row at once. Both are answered the row's one
    /// session, and the shell the slower one opened is closed.
    @Test func twoActivatesOfOneIdleRowAnswerTheSameSession() async throws {
        let (dispatcher, store, fake) = make()
        let shown = Shown()
        shown.listen(to: store)
        let row = try params(TerminalParams(terminal: try idleRow(in: store).id))
        let second = Answer()
        fake.openGate = {
            fake.openGate = nil
            second.value = await dispatcher.handle(method: ControlMethod.terminalActivate, params: row)
        }
        let first = await dispatcher.handle(method: ControlMethod.terminalActivate, params: row)

        let session = store.projects[0].terminals[0].sessionId
        #expect(try value(SessionResult.self, of: first).session == session)
        #expect(try value(SessionResult.self, of: #require(second.value)).session == session)
        #expect(fake.openCalls.count == 2)
        #expect(fake.closeCalls.count == 1)
        #expect(fake.closeCalls != [session])
        #expect(shown.events.isEmpty)
        #expect(store.lastError == sentinel)
    }

    // MARK: - terminal.restart

    @Test func restartClosesTheSessionAndAnswersTheNewOne() async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        let result = await dispatcher.handle(method: ControlMethod.terminalRestart,
                                             params: try params(TerminalParams(terminal: row.id)))

        let session = try value(SessionResult.self, of: result).session
        #expect(session != row.sessionId)
        #expect(fake.closeCalls == [row.sessionId])
        #expect(fake.openCalls.count == 2)
        // The same row, with the new session.
        #expect(store.projects[0].terminals.map(\.id) == [row.id])
        #expect(store.projects[0].terminals[0].sessionId == session)
    }

    @Test func restartStartsARowWithNoSession() async throws {
        let (dispatcher, store, fake) = make()
        let row = try idleRow(in: store)
        fake.handles = [TerminalHandle(sessionId: "sess-started", windowId: "win-1")]
        let result = await dispatcher.handle(method: ControlMethod.terminalRestart,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(try value(SessionResult.self, of: result) == SessionResult(session: "sess-started"))
        // Nothing to close.
        #expect(fake.closeCalls.isEmpty)
        #expect(fake.openCalls.count == 1)
        #expect(store.projects[0].terminals[0].sessionId == "sess-started")
        #expect(store.lastError == sentinel)
    }

    @Test func aRestartThatCannotCloseIsFailedAndKeepsTheSession() async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        fake.closeErrorToThrow = .failed("it would not die")
        let result = await dispatcher.handle(method: ControlMethod.terminalRestart,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(error(of: result) == ControlError(code: "failed", message: "it would not die"))
        #expect(fake.openCalls.count == 1)
        #expect(store.projects[0].terminals == [row])
        #expect(store.lastError == sentinel)
    }

    @Test func aRestartThatCannotOpenIsFailed() async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        fake.openErrorToThrow = .failed("no pty left")
        let result = await dispatcher.handle(method: ControlMethod.terminalRestart,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(error(of: result) == ControlError(code: "failed", message: "no pty left"))
        #expect(store.lastError == sentinel)
    }

    /// The row is removed while its replacement is opening: the store's own
    /// `unknownSession`.
    @Test func restartOfARowRemovedMeanwhileIsNotFound() async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        fake.openGate = { store.removeTerminal(row, in: store.projects[0]) }
        let result = await dispatcher.handle(method: ControlMethod.terminalRestart,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(error(of: result)?.code == "not-found")
        #expect(store.lastError == sentinel)
    }

    // MARK: - terminal.stop

    @Test func stopEndsTheSessionAndKeepsTheRow() async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        let result = await dispatcher.handle(method: ControlMethod.terminalStop,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(isEmptyObject(result))
        #expect(fake.stopCalls == [row.sessionId])
        #expect(fake.closeCalls.isEmpty)
        #expect(store.projects[0].terminals == [row])
    }

    @Test func stopTwiceAnswersSuccessTwice() async throws {
        let (dispatcher, store, _) = make()
        let row = try await openRow(in: store)
        let stop = try params(TerminalParams(terminal: row.id))
        let first = await dispatcher.handle(method: ControlMethod.terminalStop, params: stop)
        // What the monitor tells the store once the child is gone.
        store.handle(.terminated(sessionId: row.sessionId))
        #expect(store.isSessionExited(sessionId: row.sessionId))
        let second = await dispatcher.handle(method: ControlMethod.terminalStop, params: stop)

        #expect(isEmptyObject(first))
        #expect(isEmptyObject(second))
        #expect(store.projects[0].terminals == [row])
        #expect(store.lastError == sentinel)
    }

    @Test func stopOfARowWithNoSessionAnswersSuccess() async throws {
        let (dispatcher, store, fake) = make()
        let row = try idleRow(in: store)
        let result = await dispatcher.handle(method: ControlMethod.terminalStop,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(isEmptyObject(result))
        #expect(fake.stopCalls.isEmpty)
        #expect(store.projects[0].terminals.map(\.id) == [row.id])
        #expect(store.lastError == sentinel)
    }

    // MARK: - terminal.close

    @Test func closeEndsTheSessionAndRemovesTheRow() async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        let other = try await openRow(in: store)
        let result = await dispatcher.handle(method: ControlMethod.terminalClose,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(isEmptyObject(result))
        #expect(fake.closeCalls == [row.sessionId])
        #expect(store.projects[0].terminals == [other])
    }

    @Test func closeRemovesARowWithNoSession() async throws {
        let (dispatcher, store, fake) = make()
        let row = try idleRow(in: store)
        let result = await dispatcher.handle(method: ControlMethod.terminalClose,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(isEmptyObject(result))
        #expect(fake.closeCalls.isEmpty)
        #expect(store.projects[0].terminals.isEmpty)
        #expect(store.lastError == sentinel)
    }

    @Test func aRefusedCloseIsFailedAndKeepsTheRow() async throws {
        let (dispatcher, store, fake) = make()
        let row = try await openRow(in: store)
        fake.closeErrorToThrow = .failed("it would not die")
        let result = await dispatcher.handle(method: ControlMethod.terminalClose,
                                             params: try params(TerminalParams(terminal: row.id)))

        #expect(error(of: result) == ControlError(code: "failed", message: "it would not die"))
        #expect(store.projects[0].terminals == [row])
        #expect(store.lastError == sentinel)
    }

    @Test func closeTwiceIsNotFoundTheSecondTime() async throws {
        let (dispatcher, store, _) = make()
        let row = try await openRow(in: store)
        let close = try params(TerminalParams(terminal: row.id))
        let first = await dispatcher.handle(method: ControlMethod.terminalClose, params: close)
        let second = await dispatcher.handle(method: ControlMethod.terminalClose, params: close)

        #expect(isEmptyObject(first))
        #expect(error(of: second)?.code == "not-found")
        #expect(store.lastError == sentinel)
    }

    // MARK: - git.refresh

    /// The answer does not wait for the refresh (ruling R13): it is there while the
    /// check is still held open, and the result arrives in the store, which is what
    /// the state is sent from, once the check is let go.
    @Test func gitRefreshAnswersWhileTheRefreshIsStillHeld() async throws {
        let gate = GitGate()
        defer { gate.release() }
        let store = makeStore(service: FakeTerminalService(), gitProvider: GatedGitProvider(gate: gate))
        let dispatcher = ControlDispatcher(store: store)

        let answer = await dispatcher.handle(method: ControlMethod.gitRefresh, params: ControlJSON.emptyObject)
        #expect(isEmptyObject(answer))
        #expect(dispatcher.isRefreshing)
        await controlUntil("the refresh reaching its check") { gate.entries == 1 }
        // Answered, and the check has not returned.
        #expect(store.gitInfo[store.projects[0].id] == nil)

        gate.release()
        await controlUntil("the refresh ending") { !dispatcher.isRefreshing }
        #expect(store.gitInfo[store.projects[0].id]?.ahead == 4)
        #expect(store.lastError == sentinel)
    }

    /// Requests that arrive while a pass runs start none and are answered all the
    /// same. They are not dropped: when the pass ends, exactly one more starts,
    /// however many arrived.
    @Test(arguments: [1, 2, 3])
    func requestsDuringARunningRefreshGiveExactlyOneFurtherPass(requests: Int) async throws {
        let gate = GitGate()
        defer { gate.release() }
        let store = makeStore(service: FakeTerminalService(), gitProvider: GatedGitProvider(gate: gate))
        let dispatcher = ControlDispatcher(store: store)

        #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.gitRefresh,
                                                      params: ControlJSON.emptyObject)))
        await controlUntil("the first pass reaching its check") { gate.entries == 1 }
        for _ in 0..<requests {
            #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.gitRefresh,
                                                          params: ControlJSON.emptyObject)))
        }
        // None of them started a pass beside the one that runs.
        #expect(dispatcher.refreshesStarted == 1)
        #expect(dispatcher.isRefreshing)

        gate.release()
        await controlUntil("the passes ending") { !dispatcher.isRefreshing }
        #expect(dispatcher.refreshesStarted == 2)
        #expect(gate.entries == 2)
    }

    /// With no request during a pass, none follows it, and the next request starts
    /// one again.
    @Test func aRefreshNobodyAskedForAgainIsNotFollowedByAnother() async throws {
        let gate = GitGate()
        defer { gate.release() }
        let store = makeStore(service: FakeTerminalService(), gitProvider: GatedGitProvider(gate: gate))
        let dispatcher = ControlDispatcher(store: store)

        #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.gitRefresh,
                                                      params: ControlJSON.emptyObject)))
        await controlUntil("the pass reaching its check") { gate.entries == 1 }
        gate.release()
        await controlUntil("the pass ending") { !dispatcher.isRefreshing }
        // The pass has ended, and ending is where a further one would have started.
        #expect(dispatcher.refreshesStarted == 1)
        #expect(gate.entries == 1)

        #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.gitRefresh,
                                                      params: ControlJSON.emptyObject)))
        #expect(dispatcher.refreshesStarted == 2)
        await controlUntil("the second pass ending") { !dispatcher.isRefreshing }
        #expect(gate.entries == 2)
    }

    /// It has no params, so what comes with it is not read.
    @Test func gitRefreshReadsNoParams() async throws {
        let (dispatcher, _, _) = make()
        for text in ["{}", "", "null", #"{"terminal":"x"}"#] {
            #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.gitRefresh, params: json(text))))
        }
    }

    // MARK: - Not showing

    /// What the store asks of the service, and what it raises itself.
    @Test func openActivateAndRestartAskNobodyToShow() async throws {
        let (dispatcher, store, fake) = make()
        let shown = Shown()
        shown.listen(to: store)
        let workspace = store.projects[0].id

        // Open.
        let opened = try value(TerminalOpenResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalOpen,
            params: try params(TerminalOpenParams(workspace: workspace, kind: "terminal"))))
        #expect(fake.openShows == [false])
        let row = try params(TerminalParams(terminal: opened.terminal))

        // Activate a live row: the store's own `showTerminal`.
        _ = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalActivate, params: row))
        // Activate a row whose session is gone: an open.
        fake.focusResult = FocusResult(found: false, jobName: nil, jobKnown: false)
        _ = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalActivate, params: row))
        #expect(fake.openShows == [false, false])
        // Restart: an open.
        _ = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalRestart, params: row))
        #expect(fake.openShows == [false, false, false])
        // Restart and activate of a row with no session: an open each.
        let idle = try params(TerminalParams(terminal: try idleRow(in: store).id))
        _ = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalRestart, params: idle))
        #expect(fake.openShows == [false, false, false, false])
        #expect(store.addTerminalRow(slot: "second spare", for: workspace))
        let other = try params(TerminalParams(terminal: try #require(store.projects[0].terminals.last).id))
        _ = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalActivate, params: other))
        #expect(fake.openShows == [false, false, false, false, false])

        #expect(shown.events.isEmpty)
        // The two that replace a session say which, so the service can keep the
        // pane on the row when that session is the one on screen. The others
        // replace nothing.
        #expect(fake.openReplacing == [nil, "sess-1", "sess-2", nil, nil])
        #expect(fake.keepPlaceCalls == ["sess-1", "sess-2"])
    }

    /// The same store, asked the ways that exist today, still asks.
    @Test func theStoresOwnPathsAndMCPStillAskToShow() async throws {
        let (_, store, fake) = make()
        let shown = Shown()
        shown.listen(to: store)
        let workspace = store.projects[0].id

        // The default, which the window and `RemoteServer` use.
        let row = try await openRow(in: store)
        #expect(fake.openShows == [true])
        try await store.activateThrowing(row, in: store.projects[0])
        #expect(shown.events == [row.sessionId])
        let restarted = try await store.restart(sessionId: row.sessionId)
        #expect(fake.openShows == [true, true])
        _ = await RemoteServer.activateOutcome(store: store, refId: row.id.uuidString)
        #expect(shown.events == [row.sessionId, restarted.sessionId])

        // MCP.
        let router = MCPToolRouter(store: store)
        _ = try await router.call("spawn_process", arguments: ["project_id": .string(workspace.uuidString)])
        #expect(fake.openShows == [true, true, true])
        _ = try await router.call("select_process", arguments: ["session_id": .string(restarted.sessionId)])
        #expect(shown.events == [row.sessionId, restarted.sessionId, restarted.sessionId])
        _ = try await router.call("restart_process", arguments: ["session_id": .string(restarted.sessionId)])
        #expect(fake.openShows == [true, true, true, true])

        // A revival the default way.
        fake.focusResult = FocusResult(found: false, jobName: nil, jobKnown: false)
        try await store.activateThrowing(store.projects[0].terminals[0], in: store.projects[0])
        #expect(fake.openShows == [true, true, true, true, true])
        // None of them keeps a place or names what it replaces: the open's own
        // request is what brings the pane back, as it always was.
        #expect(fake.keepPlaceCalls.isEmpty)
        #expect(fake.openReplacing.allSatisfy { $0 == nil })
    }

    /// The service as the app has it, with real terminals behind a host that draws
    /// nothing: through the dispatcher no display request reaches the stack's
    /// handler, and through MCP on the same store one does.
    @Test func noDisplayRequestReachesTheFrontendThroughTheDispatcher() async throws {
        let stack = GhosttyStack.testing(host: FakeSurfaceHost())
        defer { stack.shutDown() }
        let store = makeStore(service: stack.service)
        let dispatcher = ControlDispatcher(store: store)
        let shown = Shown()
        shown.listen(to: stack)
        shown.listen(to: store)
        let workspace = store.projects[0].id

        let opened = try value(TerminalOpenResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalOpen,
            params: try params(TerminalOpenParams(workspace: workspace, kind: "terminal"))))
        #expect(opened.session.hasPrefix(GhosttyService.sessionPrefix))
        let row = try params(TerminalParams(terminal: opened.terminal))
        // A live row.
        #expect(try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalActivate, params: row)).session == opened.session)
        // A row that is started.
        let idle = try params(TerminalParams(terminal: try idleRow(in: store).id))
        let started = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalActivate, params: idle)).session
        #expect(started.hasPrefix(GhosttyService.sessionPrefix))
        // A restart, of a terminal that is not the one on screen.
        let restarted = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalRestart, params: row)).session
        #expect(restarted != opened.session)
        // A stopped row, started again.
        #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.terminalStop, params: row)))
        let revived = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalActivate, params: row)).session
        #expect(revived != restarted)

        #expect(shown.requests.isEmpty)
        #expect(shown.events.isEmpty)
        #expect(store.lastError == sentinel)

        // The same store through MCP: the pane is asked to move.
        let router = MCPToolRouter(store: store)
        let spawned = try await router.call("spawn_process",
                                            arguments: ["project_id": .string(workspace.uuidString)])
        let session = try #require(spawned["session_id"]?.stringValue)
        #expect(shown.requests == [session])
        _ = try await router.call("select_process", arguments: ["session_id": .string(session)])
        #expect(shown.events == [session])
    }

    // MARK: - The terminal on screen

    /// A store on the real service with two terminals, A and B, opened the way the
    /// window opens them, and a frontend that does what `TerminalSelection` does:
    /// honours every request and tells the service what is on screen.
    private func makeDisplayed(second: Bool, host: FakeSurfaceHost = FakeSurfaceHost()) async throws
        -> (dispatcher: ControlDispatcher, store: ProjectStore, stack: GhosttyStack,
            service: GhosttyService, shown: Shown, a: TerminalRef, b: TerminalRef?) {
        let stack = GhosttyStack.testing(host: host)
        let service = try #require(stack.ghosttyService)
        let store = makeStore(service: stack.service)
        let a = try await openRow(in: store)
        let b = second ? try await openRow(in: store) : nil
        let shown = Shown()
        var displayed: String?
        stack.displayRequests.handler = { [weak service] session in
            shown.requests.append(session)
            service?.displayedSessionChanged(from: displayed, to: session)
            displayed = session
        }
        shown.listen(to: store)
        return (ControlDispatcher(store: store), store, stack, service, shown, a, b)
    }

    /// The serving Mac shows A. A restart of A's row asks once, for A's new session:
    /// the pane stays on its row and is not sent to B in between.
    @Test(arguments: [true, false])
    func restartOfTheDisplayedTerminalKeepsThePaneOnItsRow(second: Bool) async throws {
        let (dispatcher, store, stack, service, shown, a, _) = try await makeDisplayed(second: second)
        defer { stack.shutDown() }
        service.displayedSessionChanged(from: nil, to: a.sessionId)

        let session = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalRestart, params: try params(TerminalParams(terminal: a.id)))).session
        #expect(session != a.sessionId)
        #expect(shown.requests == [session])
        #expect(shown.events.isEmpty)
        #expect(store.lastError == sentinel)
    }

    /// The serving Mac shows A, whose program has ended. Starting it again asks
    /// once, for the new session.
    @Test(arguments: [true, false])
    func revivalOfTheDisplayedExitedTerminalKeepsThePaneOnItsRow(second: Bool) async throws {
        let (dispatcher, store, stack, service, shown, a, _) = try await makeDisplayed(second: second)
        defer { stack.shutDown() }
        service.displayedSessionChanged(from: nil, to: a.sessionId)
        let row = try params(TerminalParams(terminal: a.id))

        #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.terminalStop, params: row)))
        #expect(shown.requests.isEmpty)
        let session = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalActivate, params: row)).session
        #expect(session != a.sessionId)
        #expect(shown.requests == [session])
        #expect(shown.events.isEmpty)
        #expect(store.lastError == sentinel)
    }

    /// The serving Mac shows B. Whatever is done to A's row, nothing is asked.
    @Test func theSameOnATerminalThatIsNotDisplayedAsksNothing() async throws {
        let (dispatcher, _, stack, service, shown, a, b) = try await makeDisplayed(second: true)
        defer { stack.shutDown() }
        service.displayedSessionChanged(from: nil, to: try #require(b).sessionId)
        let row = try params(TerminalParams(terminal: a.id))

        let restarted = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalRestart, params: row)).session
        #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.terminalStop, params: row)))
        let revived = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalActivate, params: row)).session
        #expect(revived != restarted)
        #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.terminalClose, params: row)))

        #expect(shown.requests.isEmpty)
        #expect(shown.events.isEmpty)
    }

    /// Unchanged by any of this: a close of the terminal on screen makes the service
    /// ask for another, here the only other one.
    @Test func closeOfTheDisplayedTerminalStillAsksForAnother() async throws {
        let (dispatcher, _, stack, service, shown, a, b) = try await makeDisplayed(second: true)
        defer { stack.shutDown() }
        service.displayedSessionChanged(from: nil, to: a.sessionId)

        #expect(isEmptyObject(await dispatcher.handle(
            method: ControlMethod.terminalClose, params: try params(TerminalParams(terminal: a.id)))))
        #expect(shown.requests == [try #require(b).sessionId])
    }

    /// Unchanged too: the store's own restart of the terminal on screen asks for
    /// another terminal when the old session closes, and then for the new session.
    @Test func theDefaultRestartOfTheDisplayedTerminalAsksAsItDid() async throws {
        let (_, store, stack, service, shown, a, b) = try await makeDisplayed(second: true)
        defer { stack.shutDown() }
        service.displayedSessionChanged(from: nil, to: a.sessionId)

        let restarted = try await store.restart(sessionId: a.sessionId)
        #expect(shown.requests == [try #require(b).sessionId, restarted.sessionId])
    }

    /// A place that was kept is not kept for ever: once the replacement is on
    /// screen, closing it asks for another terminal like any close.
    @Test func afterAReplacementTheNextCloseAsksForAnother() async throws {
        let (dispatcher, _, stack, service, shown, a, b) = try await makeDisplayed(second: true)
        defer { stack.shutDown() }
        service.displayedSessionChanged(from: nil, to: a.sessionId)
        let row = try params(TerminalParams(terminal: a.id))

        let session = try value(SessionResult.self, of: await dispatcher.handle(
            method: ControlMethod.terminalRestart, params: row)).session
        #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.terminalClose, params: row)))
        #expect(shown.requests == [session, try #require(b).sessionId])
    }

    // MARK: - A replacement that cannot be opened

    private let noSurface = ControlError(code: "failed", message: "The terminal's surface could not be created.")

    /// The restart closed A and could not open its replacement. The pane is not left
    /// on a terminal that is gone: the request the close held back is raised, for
    /// the other terminal, or to empty the pane when there is none.
    @Test(arguments: [true, false])
    func aFailedRestartOfTheDisplayedTerminalAsksForAnother(second: Bool) async throws {
        let host = FakeSurfaceHost()
        let (dispatcher, store, stack, service, shown, a, b) = try await makeDisplayed(second: second, host: host)
        defer { stack.shutDown() }
        service.displayedSessionChanged(from: nil, to: a.sessionId)
        host.failNextCreate = true

        let result = await dispatcher.handle(method: ControlMethod.terminalRestart,
                                             params: try params(TerminalParams(terminal: a.id)))
        #expect(error(of: result) == noSurface)
        #expect(shown.requests == [b?.sessionId])
        #expect(store.lastError == sentinel)
    }

    @Test func aFailedRevivalOfTheDisplayedTerminalAsksForAnother() async throws {
        let host = FakeSurfaceHost()
        let (dispatcher, store, stack, service, shown, a, b) = try await makeDisplayed(second: true, host: host)
        defer { stack.shutDown() }
        service.displayedSessionChanged(from: nil, to: a.sessionId)
        let row = try params(TerminalParams(terminal: a.id))
        #expect(isEmptyObject(await dispatcher.handle(method: ControlMethod.terminalStop, params: row)))
        host.failNextCreate = true

        let result = await dispatcher.handle(method: ControlMethod.terminalActivate, params: row)
        #expect(error(of: result) == noSurface)
        #expect(shown.requests == [try #require(b).sessionId])
        #expect(store.lastError == sentinel)
    }

    /// Nothing of the failed replacement is left behind: the next close of the
    /// terminal on screen asks as any close does.
    @Test func afterAFailedReplacementAnOrdinaryCloseStillAsks() async throws {
        let host = FakeSurfaceHost()
        let (dispatcher, store, stack, service, shown, a, b) = try await makeDisplayed(second: true, host: host)
        defer { stack.shutDown() }
        let third = try await store.openSessionThrowing(for: store.projects[0], kind: .terminal, show: false)
        service.displayedSessionChanged(from: nil, to: a.sessionId)
        host.failNextCreate = true
        _ = await dispatcher.handle(method: ControlMethod.terminalRestart,
                                    params: try params(TerminalParams(terminal: a.id)))
        // The pane went to one of the two that are left, and the frontend said so.
        let onScreen = try #require(shown.requests.last ?? nil)
        let rows = [try #require(b), third]
        let displayed = try #require(rows.first { $0.sessionId == onScreen })
        let other = try #require(rows.first { $0.sessionId != onScreen })
        #expect(shown.requests == [onScreen])

        #expect(isEmptyObject(await dispatcher.handle(
            method: ControlMethod.terminalClose, params: try params(TerminalParams(terminal: displayed.id)))))
        #expect(shown.requests == [onScreen, other.sessionId])
    }
}
