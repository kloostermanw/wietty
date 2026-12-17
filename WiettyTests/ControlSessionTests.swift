import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

private struct ControlTestFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// What a session did to its transport, in order.
private enum Did: Equatable {
    case wrote(ControlMessage)
    case closed
}

/// The transport of a session under test: it records, and never says `writable()`
/// by itself.
@MainActor
private final class Transport {
    /// Everything, in order, the `agents` part included.
    private(set) var everything: [Did] = []
    /// What the tests of the `workspaces` part read: `everything` less the `agents`,
    /// `config`, `groups`, `jobs`, `notices` and `settings` parts, which a session writes first (parts go in sorted name order)
    /// and which have tests of their own.
    var did: [Did] {
        everything.filter {
            if case .wrote(.state(ControlPart.agents, _)) = $0 { return false }
            if case .wrote(.state(ControlPart.config, _)) = $0 { return false }
            if case .wrote(.state(ControlPart.groups, _)) = $0 { return false }
            if case .wrote(.state(ControlPart.jobs, _)) = $0 { return false }
            if case .wrote(.state(ControlPart.notices, _)) = $0 { return false }
            if case .wrote(.state(ControlPart.settings, _)) = $0 { return false }
            return true
        }
    }
    /// Called inside `write`, after the message is recorded.
    var onWrite: (() -> Void)?

    func write(_ message: ControlMessage) {
        everything.append(.wrote(message))
        onWrite?()
    }

    func close() { everything.append(.closed) }

    var closes: Int { did.filter { $0 == .closed }.count }

    var responses: [ControlMessage] {
        did.compactMap {
            if case let .wrote(message) = $0, case .response = message { return message }
            return nil
        }
    }
}

/// A clock and a timer the test moves by hand, for the hold of a `jobs` part that
/// only moved its `log_end`.
@MainActor
private final class ManualTime {
    private(set) var now = ContinuousClock.now
    private var pending: [(due: ContinuousClock.Instant, work: @MainActor () -> Void)] = []

    var scheduled: Int { pending.count }

    func schedule(_ delay: Duration, _ work: @escaping @MainActor () -> Void) {
        pending.append((now + delay, work))
    }

    /// Moves the clock on and runs, in order, what has come due.
    func advance(_ step: Duration) {
        now = now + step
        let due = pending.filter { $0.due <= now }.sorted { $0.due < $1.due }
        pending.removeAll { $0.due <= now }
        due.forEach { $0.work() }
    }
}

/// Holds whatever passes through it until the test lets go.
@MainActor
private final class Gate {
    private(set) var entered = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func passThrough() async {
        entered += 1
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// Counts the changes a source reports, so a test can wait for the turn in which
/// the sessions were told too.
@MainActor
private final class Heard {
    var count = 0
}

/// Gives the main actor away until the condition holds. The limit only ends a run
/// in which it never does: it fails the test and proves nothing by passing.
@MainActor
private func until(_ what: String, sourceLocation: SourceLocation = #_sourceLocation,
                   _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("never came: \(what)", sourceLocation: sourceLocation)
            return
        }
        await Task.yield()
    }
}

/// Main actor turns for a handler that has been let go to return in. What it proves
/// absent is also absent by construction (an ended session has dropped `write`), so
/// this only gives a fault the room to show.
@MainActor
private func settle() async {
    for _ in 0..<500 { await Task.yield() }
}

@MainActor
@Suite struct ControlSessionTests {
    private let version = ControlProtocol.version

    private func makeFolder() -> URL {
        let url = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("proj")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A store with one workspace on the fake service.
    private func makeStore() throws -> (store: ProjectStore, fake: FakeTerminalService) {
        let fake = FakeTerminalService()
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: fake, gitProvider: FakeGitInfoProvider())
        try store.addProject(url: makeFolder())
        return (store, fake)
    }

    /// A session that holds no `jobs` part for its `log_end`, so the tests of the order
    /// rules see every change of the part as it comes. The hold has tests of its own,
    /// on a clock they drive (`makeTimedSession`).
    private func makeSession(_ store: ProjectStore, _ source: ControlStateSource)
        -> (session: ControlSession, transport: Transport) {
        let transport = Transport()
        let session = ControlSession(dispatcher: ControlDispatcher(store: store), source: source,
                                     logEndInterval: .zero,
                                     write: { transport.write($0) }, close: { transport.close() })
        return (session, transport)
    }

    /// A session that also takes the store's events from `hub`.
    private func makeSession(_ store: ProjectStore, _ source: ControlStateSource, _ hub: ControlEventHub,
                             local: Bool = false) -> (session: ControlSession, transport: Transport) {
        let transport = Transport()
        let session = ControlSession(dispatcher: ControlDispatcher(store: store), source: source,
                                     events: hub, local: local, logEndInterval: .zero,
                                     write: { transport.write($0) }, close: { transport.close() })
        return (session, transport)
    }

    private func hello(_ version: Int = ControlProtocol.version) -> ControlMessage {
        .hello(protocolVersion: version)
    }

    private func state(_ source: ControlStateSource,
                       sourceLocation: SourceLocation = #_sourceLocation) throws -> ControlMessage {
        .state(part: ControlPart.workspaces,
               value: try #require(source.parts()[ControlPart.workspaces], sourceLocation: sourceLocation))
    }

    private func openRequest(id: Int, in store: ProjectStore) throws -> ControlMessage {
        .request(id: id, method: ControlMethod.terminalOpen,
                 params: try ControlJSON.encode(TerminalOpenParams(workspace: store.projects[0].id,
                                                                   kind: "terminal")))
    }

    /// A request that changes nothing and is answered `not-found`.
    private func stopOfNothing(id: Int) throws -> ControlMessage {
        .request(id: id, method: ControlMethod.terminalStop,
                 params: try ControlJSON.encode(TerminalParams(terminal: UUID())))
    }

    /// A change to the `workspaces` part, and the turn in which the source tells of it.
    private func change(_ store: ProjectStore, _ source: ControlStateSource, _ heard: Heard) async {
        let before = heard.count
        #expect(store.declareTerminalRow(slot: UUID().uuidString, for: store.projects[0].id))
        await until("the source telling of a change") { heard.count > before }
    }

    /// A listener of its own on the source. Whatever order the source tells its
    /// subscribers in, a test that waits for this one resumes after the turn in which
    /// all of them were told.
    private func listen(to source: ControlStateSource) -> Heard {
        let heard = Heard()
        _ = source.subscribe { heard.count += 1 }
        return heard
    }

    /// Hands the session a message without waiting for the call to return. The count
    /// goes to one when it has. Nothing here awaits `receive` itself: a session that
    /// keeps a caller waiting then fails an expectation and does not park the run.
    private func ask(_ session: ControlSession, _ message: ControlMessage) -> Heard {
        let returned = Heard()
        Task { await session.receive(message); returned.count += 1 }
        return returned
    }

    /// Hands the session a message and waits, within the limit, for the call to return.
    private func send(_ session: ControlSession, _ message: ControlMessage,
                      sourceLocation: SourceLocation = #_sourceLocation) async {
        let returned = ask(session, message)
        await until("receive returning", sourceLocation: sourceLocation) { returned.count == 1 }
    }

    private func written(_ transport: Transport) -> [ControlMessage] {
        transport.did.compactMap {
            if case let .wrote(message) = $0 { return message }
            return nil
        }
    }

    private func isState(_ did: Did?) -> Bool {
        if case .wrote(.state)? = did { return true }
        return false
    }

    private func isResponse(_ did: Did?) -> Bool {
        if case .wrote(.response)? = did { return true }
        return false
    }

    private func ids(_ responses: [ControlMessage]) -> [Int] {
        responses.compactMap {
            if case let .response(id, _) = $0 { return id }
            return nil
        }
    }

    private func code(_ message: ControlMessage?) -> String? {
        if case let .response(_, .failure(error)) = message { return error.code }
        return nil
    }

    // MARK: - Handshake

    @Test func helloIsAnsweredAndEveryPartFollows() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)

        await send(session, hello())

        #expect(transport.did == [.wrote(hello()), .wrote(try state(source))])
    }

    @Test func theAgentsConfigGroupsAndJobsPartsComeBeforeTheWorkspacesPart() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)

        await send(session, hello())

        let agents = ControlMessage.state(part: ControlPart.agents,
                                          value: try #require(source.parts()[ControlPart.agents]))
        let config = ControlMessage.state(part: ControlPart.config,
                                          value: try #require(source.parts()[ControlPart.config]))
        let groups = ControlMessage.state(part: ControlPart.groups,
                                          value: try #require(source.parts()[ControlPart.groups]))
        let jobs = ControlMessage.state(part: ControlPart.jobs,
                                        value: try #require(source.parts()[ControlPart.jobs]))
        #expect(transport.everything == [.wrote(hello()), .wrote(agents), .wrote(config), .wrote(groups),
                                         .wrote(jobs), .wrote(try state(source))])
    }

    // MARK: The settings part, for a local session only

    private func settingsMessages(_ transport: Transport) -> [ControlMessage] {
        transport.everything.compactMap {
            if case let .wrote(message) = $0, case .state(ControlPart.settings, _) = message { return message }
            return nil
        }
    }

    private func localSession(_ store: ProjectStore, _ source: ControlStateSource, local: Bool)
        -> (session: ControlSession, transport: Transport) {
        let transport = Transport()
        let session = ControlSession(dispatcher: ControlDispatcher(store: store), source: source, local: local,
                                     logEndInterval: .zero,
                                     write: { transport.write($0) }, close: { transport.close() })
        return (session, transport)
    }

    @Test func aLocalSessionsFirstRoundHoldsTheSettingsPartAndANonLocalOneDoesNot() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (local, localTransport) = localSession(store, source, local: true)
        let (remote, remoteTransport) = localSession(store, source, local: false)

        await send(local, hello())
        await send(remote, hello())

        let settings = ControlMessage.state(part: ControlPart.settings,
                                            value: try #require(source.parts()[ControlPart.settings]))
        #expect(settingsMessages(localTransport) == [settings])
        #expect(settingsMessages(remoteTransport).isEmpty)
        // Parts go in sorted name order, so `notices` and `settings` come after `jobs` and before
        // `workspaces`. The `notices` part, the other local only one, has tests of its own below.
        let notices = ControlMessage.state(part: ControlPart.notices,
                                           value: try #require(source.parts()[ControlPart.notices]))
        #expect(localTransport.everything.count == remoteTransport.everything.count + 2)
        #expect(localTransport.everything.filter { $0 != .wrote(settings) && $0 != .wrote(notices) }
                == remoteTransport.everything)
        let names = localTransport.everything.compactMap { did -> String? in
            if case let .wrote(.state(part, _)) = did { return part }
            return nil
        }
        #expect(names == [ControlPart.agents, ControlPart.config, ControlPart.groups, ControlPart.jobs,
                          ControlPart.notices, ControlPart.settings, ControlPart.workspaces])
    }

    @Test func aSettingChangeIsWrittenToALocalSessionOnceAndToANonLocalOneNever() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (local, localTransport) = localSession(store, source, local: true)
        let (remote, remoteTransport) = localSession(store, source, local: false)
        await send(local, hello())
        await send(remote, hello())
        local.writable()
        remote.writable()
        let localBefore = localTransport.everything.count
        let remoteBefore = remoteTransport.everything.count
        let heard = listen(to: source)
        let told = heard.count

        store.mcpPort = store.mcpPort == 4999 ? 4998 : 4999
        await until("the source telling of the change") { heard.count > told }

        let wrote = Array(localTransport.everything.dropFirst(localBefore))
        #expect(wrote == [.wrote(.state(part: ControlPart.settings,
                                        value: try #require(source.parts()[ControlPart.settings])))])
        #expect(remoteTransport.everything.count == remoteBefore)
        // Nothing is due for the non local session: a request is answered at once, not held
        // behind state it will never write.
        await send(remote, try stopOfNothing(id: 7))
        #expect(code(remoteTransport.responses.last) == "not-found")
        #expect(!remote.holdsResponse)
        #expect(settingsMessages(remoteTransport).isEmpty)
    }

    // MARK: The notices part, for a local session only

    private func noticesMessages(_ transport: Transport) -> [ControlMessage] {
        transport.everything.compactMap {
            if case let .wrote(message) = $0, case .state(ControlPart.notices, _) = message { return message }
            return nil
        }
    }

    private func noticesState(_ source: ControlStateSource,
                              sourceLocation: SourceLocation = #_sourceLocation) throws -> ControlMessage {
        .state(part: ControlPart.notices,
               value: try #require(source.parts()[ControlPart.notices], sourceLocation: sourceLocation))
    }

    private func dismissal(id: Int, _ notice: UUID) throws -> ControlMessage {
        .request(id: id, method: ControlMethod.noticeDismiss, params: try ControlJSON.encode(NoticeParams(notice: notice)))
    }

    /// Two sessions past their first round, each told it may write.
    private func connectedPair(_ store: ProjectStore, _ source: ControlStateSource) async
        -> (local: ControlSession, localTransport: Transport, remote: ControlSession, remoteTransport: Transport) {
        let (local, localTransport) = localSession(store, source, local: true)
        let (remote, remoteTransport) = localSession(store, source, local: false)
        await send(local, hello())
        await send(remote, hello())
        local.writable()
        remote.writable()
        return (local, localTransport, remote, remoteTransport)
    }

    @Test func aLocalSessionsFirstRoundHoldsTheNoticesPartAndANonLocalOneDoesNot() async throws {
        let (store, _) = try makeStore()
        store.notices.raise("Could not save settings.")
        let source = ControlStateSource(store: store)
        let (local, localTransport) = localSession(store, source, local: true)
        let (remote, remoteTransport) = localSession(store, source, local: false)

        await send(local, hello())
        await send(remote, hello())

        let notices = try noticesState(source)
        #expect(noticesMessages(localTransport) == [notices])
        let held = try ControlJSON.decode([ServerNotice].self, from: try #require(source.parts()[ControlPart.notices]))
        #expect(held.map(\.message) == ["Could not save settings."])
        // Nothing of the part, in anything the WebSocket's session wrote.
        let remoteParts = remoteTransport.everything.compactMap { did -> String? in
            if case let .wrote(.state(part, _)) = did { return part }
            return nil
        }
        #expect(!remoteParts.contains(ControlPart.notices))
        #expect(noticesMessages(remoteTransport).isEmpty)
    }

    @Test func aNoticeRaisedIsWrittenToALocalSessionOnceAndToANonLocalOneNever() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (local, localTransport, remote, remoteTransport) = await connectedPair(store, source)
        let localBefore = localTransport.everything.count
        let remoteBefore = remoteTransport.everything.count
        let heard = listen(to: source)
        let told = heard.count

        store.notices.raise("The settings could not be saved.")
        await until("the source telling of the notice") { heard.count > told }

        let wrote = Array(localTransport.everything.dropFirst(localBefore))
        #expect(wrote == [.wrote(try noticesState(source))])
        #expect(remoteTransport.everything.count == remoteBefore)
        // Nothing is due for the non local session: a request is answered at once.
        await send(remote, try stopOfNothing(id: 7))
        #expect(code(remoteTransport.responses.last) == "not-found")
        #expect(!remote.holdsResponse)
        #expect(noticesMessages(remoteTransport).isEmpty)
        withExtendedLifetime(local) {}
    }

    /// A notice raised and dismissed in one turn leaves a list equal to the one last written:
    /// the source tells of a change, and neither session writes anything.
    @Test func anEqualListOfNoticesIsWrittenToNobody() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (local, localTransport, remote, remoteTransport) = await connectedPair(store, source)
        let localBefore = localTransport.everything
        let remoteBefore = remoteTransport.everything
        let heard = listen(to: source)
        let told = heard.count

        let id = try #require(store.notices.raise("gone at once"))
        store.notices.dismiss(id: id)
        await until("the source telling of the change") { heard.count > told }

        #expect(localTransport.everything == localBefore)
        #expect(remoteTransport.everything == remoteBefore)

        // The control: a list that differs is written to the same local session.
        let toldAgain = heard.count
        store.notices.raise("stays")
        await until("the source telling of the second notice") { heard.count > toldAgain }
        #expect(Array(localTransport.everything.dropFirst(localBefore.count)) == [.wrote(try noticesState(source))])
        #expect(remoteTransport.everything == remoteBefore)
        withExtendedLifetime((local, remote)) {}
    }

    @Test func aDismissalOnALocalSessionWritesThePartBeforeItsAnswerAndAgainAnswersEmpty() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (local, localTransport, remote, _) = await connectedPair(store, source)
        let heard = listen(to: source)
        let told = heard.count
        let id = try #require(store.notices.raise("one"))
        await until("the source telling of the notice") { heard.count > told }
        local.writable()
        let before = localTransport.everything.count

        await send(local, try dismissal(id: 7, id))

        #expect(store.notices.notices.isEmpty)
        let after = Array(localTransport.everything.dropFirst(before))
        #expect(after == [.wrote(try noticesState(source)),
                          .wrote(.response(id: 7, outcome: .success(ControlJSON.emptyObject)))])
        guard case let .wrote(.state(_, value))? = after.first else { return }
        #expect(try ControlJSON.decode([ServerNotice].self, from: value).isEmpty)

        // Twice: the notice is gone, which is what was asked, and nothing more is written.
        local.writable()
        let again = localTransport.everything.count
        await send(local, try dismissal(id: 8, id))
        #expect(Array(localTransport.everything.dropFirst(again))
                == [.wrote(.response(id: 8, outcome: .success(ControlJSON.emptyObject)))])
        withExtendedLifetime(remote) {}
    }

    @Test func aDismissalOnANonLocalSessionIsAnUnknownMethodAndChangesNothing() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (local, localTransport, remote, remoteTransport) = await connectedPair(store, source)
        let heard = listen(to: source)
        let told = heard.count
        let id = try #require(store.notices.raise("stays"))
        await until("the source telling of the notice") { heard.count > told }
        let open = store.notices.notices
        let localBefore = localTransport.everything.count
        let remoteBefore = remoteTransport.everything.count

        await send(remote, try dismissal(id: 9, id))

        #expect(store.notices.notices == open)
        #expect(Array(remoteTransport.everything.dropFirst(remoteBefore))
                == [.wrote(.response(id: 9, outcome: .failure(ControlError(code: "unknown-method",
                                                                           message: "Unknown method."))))])
        #expect(localTransport.everything.count == localBefore)
        #expect(noticesMessages(remoteTransport).isEmpty)
        withExtendedLifetime(local) {}
    }

    /// A client that connects late gets the full state: the lines that wait for approval too.
    @Test func aClientThatConnectsLateIsSentTheLinesThatWaitForApproval() async throws {
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService())
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("waiting")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try ConfigFile.write(WorkspaceConfig(name: nil, agents: [], terminals: [],
                                                 processes: ["web": ProcessConfig(command: "echo waiting")]), in: folder)
        try store.addProject(url: folder)
        let id = store.projects[0].id
        let lines = try #require(store.pendingConfigApprovals[id])
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)

        await send(session, hello())

        let sent = transport.everything.compactMap { did -> [WorkspaceConfigState]? in
            guard case let .wrote(.state(ControlPart.config, value)) = did else { return nil }
            return try? ControlJSON.decode([WorkspaceConfigState].self, from: value)
        }
        #expect(sent.count == 1)
        #expect(sent.first?.first?.workspace == id)
        #expect(sent.first?.first?.pending == lines)
        #expect(lines.isEmpty == false)
    }

    @Test func anotherVersionIsAnsweredAndThenClosed() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        let heard = listen(to: source)

        await send(session, hello(version + 1))
        #expect(transport.did == [.wrote(hello()), .closed])

        // And it takes nothing more: no request, no state, no second close.
        await send(session, try openRequest(id: 1, in: store))
        session.receiveUnparsed(requestId: 2)
        await change(store, source, heard)
        session.writable()
        session.end()
        #expect(transport.did == [.wrote(hello()), .closed])
        #expect(store.projects[0].terminals.count == 1)
    }

    @Test func aFirstMessageThatIsNotHelloClosesWithNoAnswer() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let firsts: [ControlMessage] = [
            try openRequest(id: 1, in: store),
            .response(id: 1, outcome: .success(ControlJSON.emptyObject)),
            try state(source),
        ]
        for first in firsts {
            let (session, transport) = makeSession(store, source)
            await send(session, first)
            #expect(transport.did == [.closed])

            // A hello after that is too late.
            await send(session, hello())
            #expect(transport.did == [.closed])
        }
        #expect(store.projects[0].terminals.isEmpty)
    }

    @Test(arguments: [7, nil])
    func aFirstMessageThatCannotBeReadClosesWithNoAnswer(id: Int?) throws {
        let (store, _) = try makeStore()
        let (session, transport) = makeSession(store, ControlStateSource(store: store))

        session.receiveUnparsed(requestId: id)

        #expect(transport.did == [.closed])
    }

    @Test func aSecondHelloAndAServersMessagesAreIgnored() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        let after = transport.did

        await send(session, hello())
        await send(session, hello(version + 1))
        await send(session, .response(id: 1, outcome: .success(ControlJSON.emptyObject)))
        await send(session, try state(source))
        #expect(transport.did == after)

        // Still live.
        await send(session, try stopOfNothing(id: 3))
        #expect(ids(transport.responses) == [3])
    }

    // MARK: - State

    @Test func aChangeIsSentAndTheSameBytesAreNot() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        let heard = listen(to: source)
        await send(session, hello())
        let first = try state(source)
        session.writable()

        await change(store, source, heard)
        let second = try state(source)
        #expect(second != first)
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(second)])
        session.writable()

        // Something the encoder read changed, and the bytes did not.
        let told = heard.count
        store.agents.append(AgentDefinition(name: "Aider", command: "aider"))
        await until("the source telling of a change") { heard.count > told }
        session.writable()
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(second)])
    }

    @Test func twoSessionsAreEachSentOnlyWhatIsNewToThem() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let (early, earlyTransport) = makeSession(store, source)
        await send(early, hello())
        let first = try state(source)
        early.writable()
        await change(store, source, heard)
        let second = try state(source)
        early.writable()

        // The late one gets what there is now, once, and the early one nothing for it.
        let (late, lateTransport) = makeSession(store, source)
        await send(late, hello())
        late.writable()
        #expect(lateTransport.did == [.wrote(hello()), .wrote(second)])
        #expect(earlyTransport.did == [.wrote(hello()), .wrote(first), .wrote(second)])

        // The early one stops taking state, and the late one is not kept waiting by that.
        await change(store, source, heard)
        let third = try state(source)
        await change(store, source, heard)
        let fourth = try state(source)
        #expect(lateTransport.did == [.wrote(hello()), .wrote(second), .wrote(third)])
        #expect(earlyTransport.did == [.wrote(hello()), .wrote(first), .wrote(second), .wrote(third)])

        late.writable()
        #expect(lateTransport.did == [.wrote(hello()), .wrote(second), .wrote(third), .wrote(fourth)])
        #expect(earlyTransport.did == [.wrote(hello()), .wrote(first), .wrote(second), .wrote(third)])
    }

    @Test func aNewerValueReplacesTheOneThatWaitsAndWritableSendsIt() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        let heard = listen(to: source)
        await send(session, hello())
        let first = try state(source)

        // The first state is in flight: nothing more goes out, however much changes.
        await change(store, source, heard)
        let skipped = try state(source)
        await change(store, source, heard)
        await change(store, source, heard)
        let last = try state(source)
        #expect(transport.did == [.wrote(hello()), .wrote(first)])

        session.writable()
        #expect(last != skipped)
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(last)])

        // Nothing waits any more.
        session.writable()
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(last)])
    }

    @Test func aValueThatWentBackToWhatWasSentIsNotSentAgain() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        let heard = listen(to: source)
        await send(session, hello())
        let first = try state(source)

        await change(store, source, heard)
        let told = heard.count
        let row = try #require(store.projects[0].terminals.last)
        store.removeTerminal(row, in: store.projects[0])
        await until("the source telling of a change") { heard.count > told }
        #expect(try state(source) == first)

        session.writable()
        #expect(transport.did == [.wrote(hello()), .wrote(first)])
    }

    @Test func aPartTheSourceDoesNotOfferIsNotSentAndTheLastSentStays() async throws {
        let (store, _) = try makeStore()
        let ref = try await store.openSessionThrowing(for: store.projects[0], kind: .claude)
        store.handle(.title(sessionId: ref.sessionId, name: "short"))
        let part = try #require(ControlStateSource(store: store).parts()[ControlPart.workspaces])
        let fitting = ControlCodec.text(for: .state(part: ControlPart.workspaces, value: part)).utf8.count
        let source = ControlStateSource(store: store, maxMessageSize: fitting)
        let (session, transport) = makeSession(store, source)
        let heard = listen(to: source)
        await send(session, hello())
        let first = ControlMessage.state(part: ControlPart.workspaces, value: part)
        #expect(transport.did == [.wrote(hello()), .wrote(first)])
        session.writable()

        // Too large: not offered, so nothing is sent.
        var told = heard.count
        store.handle(.title(sessionId: ref.sessionId, name: String(repeating: "x", count: 200)))
        await until("the source telling of a change") { heard.count > told }
        #expect(source.parts()[ControlPart.workspaces] == nil)
        session.writable()
        #expect(transport.did == [.wrote(hello()), .wrote(first)])

        // Back to what the client has: still nothing, the baseline was kept.
        told = heard.count
        store.handle(.title(sessionId: ref.sessionId, name: "short"))
        await until("the source telling of a change") { heard.count > told }
        session.writable()
        #expect(transport.did == [.wrote(hello()), .wrote(first)])

        // And a value that fits and is new goes out.
        told = heard.count
        store.handle(.title(sessionId: ref.sessionId, name: "new"))
        await until("the source telling of a change") { heard.count > told }
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(try state(source))])
    }

    @Test func aSessionWithNoPartToSendStillAnswers() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store, maxMessageSize: 8)
        let (session, transport) = makeSession(store, source)

        await send(session, hello())
        await send(session, try stopOfNothing(id: 4))

        #expect(transport.did.count == 2)
        #expect(transport.did.first == .wrote(hello()))
        #expect(ids(transport.responses) == [4])
    }

    // MARK: - Order

    @Test func theStateAnActionProducedIsWrittenBeforeItsResponse() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        session.writable()
        let before = transport.did

        await send(session, try openRequest(id: 7, in: store))

        let after = Array(transport.did.dropFirst(before.count))
        #expect(after.count == 2)
        #expect(after.first == .wrote(try state(source)))
        guard case let .wrote(.response(7, .success(data)))? = after.last else {
            Issue.record("the response was not written last: \(after)")
            return
        }
        // The state that went first has the row the response names.
        let opened = try ControlJSON.decode(TerminalOpenResult.self, from: data)
        guard case let .wrote(.state(_, value))? = after.first else { return }
        let workspaces = try ControlJSON.decode([Workspace].self, from: value)
        #expect(workspaces.first?.terminals.map(\.id) == [opened.terminal])
    }

    @Test func aResponseWaitsForItsStateWhileStateIsInFlight() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        let first = try state(source)

        // No `writable()` since the first state: it is in flight.
        let request = try openRequest(id: 7, in: store)
        let asked = ask(session, request)
        await until("the response being held") { session.holdsResponse }
        #expect(store.projects[0].terminals.count == 1)
        #expect(transport.did == [.wrote(hello()), .wrote(first)])

        session.writable()
        await until("the caller being let go") { asked.count == 1 }

        try #require(transport.did.count == 4)
        #expect(transport.did[2] == .wrote(try state(source)))
        guard case .wrote(.response(7, .success)) = transport.did[3] else {
            Issue.record("the response was not written last: \(transport.did[3])")
            return
        }
        #expect(!session.holdsResponse)
    }

    /// With state in flight, an answer whose action changed nothing has nothing to
    /// wait for.
    @Test func aResponseWithNoStateOfItsOwnIsWrittenWhileStateIsInFlight() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())

        await send(session, try stopOfNothing(id: 2))

        #expect(ids(transport.responses) == [2])
        #expect(code(transport.responses.first) == "not-found")
    }

    /// A transport with room may say so from inside `write`.
    @Test func aTransportThatSaysWritableInsideWriteIsServed() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        let heard = listen(to: source)
        transport.onWrite = { session.writable() }

        await send(session, hello())
        let first = try state(source)
        await change(store, source, heard)
        let second = try state(source)
        await send(session, try openRequest(id: 1, in: store))

        #expect(transport.did.count == 5)
        #expect(Array(transport.did.prefix(4))
            == [.wrote(hello()), .wrote(first), .wrote(second), .wrote(try state(source))])
        #expect(ids(transport.responses) == [1])
        transport.onWrite = nil
    }

    // MARK: - What a transport may do

    /// The contract is that `writable()` says every message so far has left the
    /// queue. This pins what one that comes early costs: the flag is cleared, so one
    /// more round of state is written behind the one still queued. Order is kept, and
    /// the round after that waits again.
    @Test func anEarlyWritableAdmitsOneMoreRoundOfStateAndKeepsOrder() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        let heard = listen(to: source)
        await send(session, hello())
        let first = try state(source)

        // Early: by this test's account nothing has been drained.
        session.writable()
        await change(store, source, heard)
        let second = try state(source)
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(second)])

        // One round and no more.
        await change(store, source, heard)
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(second)])

        // And a response still follows its state.
        let asked = ask(session, try openRequest(id: 1, in: store))
        await until("the response being held") { session.holdsResponse }
        session.writable()
        await until("the caller being let go") { asked.count == 1 }
        try #require(transport.did.count == 5)
        #expect(transport.did[3] == .wrote(try state(source)))
        #expect(isResponse(transport.did[4]))
    }

    @Test func endFromInsideTheWriteOfTheFirstStateStopsThere() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        transport.onWrite = { if self.isState(transport.did.last) { session.end() } }

        await send(session, hello())
        #expect(transport.did == [.wrote(hello()), .wrote(try state(source))])

        // It did not subscribe after its end: nobody listens, so nothing is encoded.
        let encoded = source.encodeCount
        #expect(store.declareTerminalRow(slot: "spare", for: store.projects[0].id))
        await settle()
        #expect(source.encodeCount == encoded)
        await send(session, try stopOfNothing(id: 1))
        #expect(transport.did.count == 2)
        transport.onWrite = nil
    }

    @Test func endFromInsideTheWriteOfAResponseLetsTheCallerGo() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        session.writable()
        transport.onWrite = { if self.isResponse(transport.did.last) { session.end() } }

        await send(session, try openRequest(id: 1, in: store))
        try #require(transport.did.count == 4)
        #expect(transport.did[2] == .wrote(try state(source)))
        #expect(isResponse(transport.did[3]))

        session.writable()
        await send(session, try stopOfNothing(id: 2))
        #expect(transport.did.count == 4)
        transport.onWrite = nil
    }

    /// The first state write is the `config` part's: an end from inside it writes neither the
    /// `workspaces` part nor the held response.
    @Test func endFromInsideTheConfigWriteOfWritableStopsThere() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        let asked = ask(session, try openRequest(id: 1, in: store))
        await until("the response being held") { session.holdsResponse }
        let before = transport.everything.count
        transport.onWrite = {
            if case .wrote(.state(ControlPart.config, _))? = transport.everything.last { session.end() }
        }
        session.writable()
        await until("the caller being let go") { asked.count == 1 }
        let after = Array(transport.everything[before...])
        #expect(after.count == 1)
        #expect(after.first.map { if case .wrote(.state(ControlPart.config, _)) = $0 { return true }; return false } == true)
        #expect(transport.responses.isEmpty)
        #expect(!session.holdsResponse)
        transport.onWrite = nil
    }

    /// `writable()` writes the state and then the held response. An end from inside
    /// either write is the end: after the first the response is not written.
    @Test func endFromInsideAWriteOfWritableStopsThere() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)

        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        var asked = ask(session, try openRequest(id: 1, in: store))
        await until("the response being held") { session.holdsResponse }
        // The `config` part is written before the `workspaces` part, so the end is made by that one.
        transport.onWrite = {
            if case .wrote(.state(ControlPart.workspaces, _))? = transport.everything.last { session.end() }
        }
        session.writable()
        await until("the caller being let go") { asked.count == 1 }
        #expect(transport.did.count == 3)
        #expect(transport.did.last == .wrote(try state(source)))
        #expect(!session.holdsResponse)
        transport.onWrite = nil

        let (other, otherTransport) = makeSession(store, source)
        await send(other, hello())
        asked = ask(other, try openRequest(id: 2, in: store))
        await until("the response being held") { other.holdsResponse }
        otherTransport.onWrite = { if self.isResponse(otherTransport.did.last) { other.end() } }
        other.writable()
        await until("the caller being let go") { asked.count == 1 }
        try #require(otherTransport.did.count == 4)
        #expect(otherTransport.did[2] == .wrote(try state(source)))
        #expect(isResponse(otherTransport.did[3]))
        other.writable()
        await settle()
        #expect(otherTransport.did.count == 4)
        otherTransport.onWrite = nil
    }

    /// A change from elsewhere goes out while a handler runs, and that puts state in
    /// flight under the handler's own answer.
    @Test func aChangeWhileAHandlerRunsIsSentAndTheResponseThenWaits() async throws {
        let (store, fake) = try makeStore()
        let gate = Gate()
        fake.openGate = { await gate.passThrough() }
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        let heard = listen(to: source)
        await send(session, hello())
        let first = try state(source)
        session.writable()

        let asked = ask(session, try openRequest(id: 1, in: store))
        await until("the handler at the gate") { gate.entered == 1 }
        await change(store, source, heard)
        let second = try state(source)
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(second)])

        gate.release()
        await until("the response being held") { session.holdsResponse }
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(second)])

        session.writable()
        await until("the caller being let go") { asked.count == 1 }
        try #require(transport.did.count == 5)
        #expect(transport.did[3] == .wrote(try state(source)))
        #expect(transport.did[3] != .wrote(second))
        #expect(isResponse(transport.did[4]))
    }

    @Test func aHeldResponseWithAFullQueueBehindItIsAnsweredFirstAndTheRestInOrder() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())

        var calls = [ask(session, try openRequest(id: 0, in: store))]
        await until("the response being held") { session.holdsResponse }
        for id in 1...ControlSession.maxWaitingRequests {
            calls.append(ask(session, try stopOfNothing(id: id)))
        }
        await until("the queue being full") { session.waitingRequests == ControlSession.maxWaitingRequests }
        #expect(transport.did.count == 2)

        session.writable()
        await until("every caller being let go") { calls.allSatisfy { $0.count == 1 } }

        #expect(transport.closes == 0)
        #expect(transport.did.count == 4 + ControlSession.maxWaitingRequests)
        #expect(transport.did[2] == .wrote(try state(source)))
        #expect(ids(transport.responses) == Array(0...ControlSession.maxWaitingRequests))
        #expect(ids(Array(written(transport).dropFirst(3))) == Array(0...ControlSession.maxWaitingRequests))
    }

    /// The bound is on what is queued. On an idle session nothing is being handled
    /// yet within the turn, so the 65th of a burst closes.
    @Test func aBurstOnAnIdleSessionClosesAtOneMoreThanMayBeQueued() async throws {
        let (store, _) = try makeStore()
        let (session, transport) = makeSession(store, ControlStateSource(store: store))
        await send(session, hello())
        let afterHandshake = transport.did

        for id in 1...ControlSession.maxWaitingRequests { session.receiveUnparsed(requestId: id) }
        #expect(session.waitingRequests == ControlSession.maxWaitingRequests)
        #expect(transport.did == afterHandshake)

        session.receiveUnparsed(requestId: 1000)
        #expect(transport.did == afterHandshake + [.closed])
        await settle()
        #expect(transport.did == afterHandshake + [.closed])
    }

    // MARK: - Requests

    @Test func requestsAreHandledOneAtATimeInArrivalOrder() async throws {
        let (store, fake) = try makeStore()
        let gate = Gate()
        fake.openGate = { await gate.passThrough() }
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        session.writable()

        let first = try openRequest(id: 1, in: store)
        let second = try openRequest(id: 2, in: store)
        let third = try stopOfNothing(id: 3)
        let calls = [first, second, third].map { ask(session, $0) }
        await until("the first handler at the gate") { gate.entered == 1 }
        await until("the other two waiting") { session.waitingRequests == 2 }
        session.receiveUnparsed(requestId: 4)

        // The second open has not begun, and the third, which would be answered at
        // once, has not been answered.
        #expect(fake.openCalls.count == 1)
        #expect(transport.responses.isEmpty)

        transport.onWrite = { session.writable() }
        gate.release()
        await until("every caller being let go") { calls.allSatisfy { $0.count == 1 } }
        await until("the answer to the unparsed one") { transport.responses.count == 4 }

        try #require(transport.responses.count == 4)
        #expect(ids(transport.responses) == [1, 2, 3, 4])
        #expect(code(transport.responses[2]) == "not-found")
        #expect(code(transport.responses[3]) == "invalid")
        #expect(fake.openCalls.count == 2)
        #expect(transport.closes == 0)
        transport.onWrite = nil
    }

    @Test func oneRequestMoreThanMayWaitClosesTheConnection() async throws {
        let (store, fake) = try makeStore()
        let gate = Gate()
        fake.openGate = { await gate.passThrough() }
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        let afterHandshake = transport.did

        // Counted and not awaited, so a session that keeps a caller waiting fails
        // this test and does not hang it.
        let returned = Heard()
        let open = try openRequest(id: 0, in: store)
        Task { await session.receive(open); returned.count += 1 }
        await until("the first handler at the gate") { gate.entered == 1 }
        for id in 1...ControlSession.maxWaitingRequests {
            let request = try stopOfNothing(id: id)
            Task { await session.receive(request); returned.count += 1 }
        }
        await until("the queue being full") { session.waitingRequests == ControlSession.maxWaitingRequests }
        #expect(transport.did == afterHandshake)
        #expect(returned.count == 0)

        let oneMore = try stopOfNothing(id: 1000)
        Task { await session.receive(oneMore); returned.count += 1 }
        await until("the close") { transport.closes == 1 }
        #expect(transport.did == afterHandshake + [.closed])

        // Everyone who waited is let go by the close, with the handler still at the
        // gate, and nothing is answered, not after the handler returns either.
        await until("every caller being let go") { returned.count == ControlSession.maxWaitingRequests + 2 }
        gate.release()
        await until("the handler returning") { store.projects[0].terminals.count == 1 }
        await settle()
        session.receiveUnparsed(requestId: 1001)
        session.writable()
        session.end()
        #expect(transport.did == afterHandshake + [.closed])
    }

    @Test func anUnparsedMessageWithAnIdIsAnsweredInvalid() async throws {
        let (store, _) = try makeStore()
        let (session, transport) = makeSession(store, ControlStateSource(store: store))
        await send(session, hello())

        session.receiveUnparsed(requestId: 12)
        await until("the answer") { !transport.responses.isEmpty }

        #expect(ids(transport.responses) == [12])
        #expect(code(transport.responses.first) == "invalid")
        #expect(transport.closes == 0)
    }

    @Test func anUnparsedMessageWithNoIdIsIgnored() async throws {
        let (store, _) = try makeStore()
        let (session, transport) = makeSession(store, ControlStateSource(store: store))
        await send(session, hello())
        let after = transport.did

        session.receiveUnparsed(requestId: nil)
        // Behind it in the queue of the same session: had the first been answered,
        // its answer would be there before this one's.
        await send(session, try stopOfNothing(id: 5))

        #expect(Array(transport.did.dropFirst(after.count)).count == 1)
        #expect(ids(transport.responses) == [5])
    }

    // MARK: - The end

    @Test func nothingIsWrittenAfterEnd() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        let heard = listen(to: source)
        await send(session, hello())
        session.writable()
        let after = transport.did

        session.end()
        session.end()
        await change(store, source, heard)
        await send(session, try stopOfNothing(id: 1))
        await send(session, hello())
        session.receiveUnparsed(requestId: 2)
        session.writable()

        #expect(transport.did == after)
        #expect(transport.closes == 0)
    }

    @Test func aHandlerStillRunningAtTheEndIsNotAnswered() async throws {
        let (store, fake) = try makeStore()
        let gate = Gate()
        fake.openGate = { await gate.passThrough() }
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        session.writable()
        let after = transport.did

        let request = try openRequest(id: 1, in: store)
        let asked = ask(session, request)
        await until("the handler at the gate") { gate.entered == 1 }
        session.end()
        // The caller is let go at the end, not when the handler returns.
        await until("the caller being let go") { asked.count == 1 }

        gate.release()
        await until("the handler returning") { store.projects[0].terminals.count == 1 }
        session.writable()
        await settle()
        #expect(transport.did == after)
    }

    @Test func aHeldResponseIsNotWrittenAfterEnd() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        let after = transport.did

        let request = try openRequest(id: 1, in: store)
        let asked = ask(session, request)
        await until("the response being held") { session.holdsResponse }
        session.end()
        session.writable()
        await until("the caller being let go") { asked.count == 1 }

        #expect(transport.did == after)
        #expect(!session.holdsResponse)
    }

    @Test func endUnsubscribesFromTheSource() async throws {
        let (store, _) = try makeStore()
        let source = ControlStateSource(store: store)
        let (session, _) = makeSession(store, source)
        await send(session, hello())
        session.end()
        let encoded = source.encodeCount

        // With its last subscriber gone the source encodes nothing on a change.
        #expect(store.declareTerminalRow(slot: "spare", for: store.projects[0].id))
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value
        #expect(source.encodeCount == encoded)
    }

    @Test func aSessionThatEndedIsReleased() async throws {
        let (store, fake) = try makeStore()
        let gate = Gate()
        fake.openGate = { await gate.passThrough() }
        let source = ControlStateSource(store: store)
        let transport = Transport()
        weak var released: ControlSession?
        do {
            // The cycle a transport has: its connection holds the session, and the
            // session's closures hold the connection.
            let connection = Transport()
            let session = ControlSession(dispatcher: ControlDispatcher(store: store), source: source,
                                         write: { connection.write($0); transport.write($0) },
                                         close: { connection.close() })
            released = session
            connection.onWrite = { _ = session }
            await send(session, hello())
            let request = try openRequest(id: 1, in: store)
            let asked = ask(session, request)
            await until("the handler at the gate") { gate.entered == 1 }
            session.end()
            await until("the caller being let go") { asked.count == 1 }
        }
        // With its handler still at the gate.
        await until("the session being released") { released == nil }
        let after = transport.did

        gate.release()
        await until("the handler returning") { store.projects[0].terminals.count == 1 }
        await settle()
        #expect(transport.did == after)
    }


    // MARK: - Events

    /// A store with one workspace and one row with a session, its source and its hub.
    private func makeEventWorld() async throws
        -> (store: ProjectStore, row: TerminalRef, source: ControlStateSource, hub: ControlEventHub) {
        let (store, _) = try makeStore()
        let row = try await store.openSessionThrowing(for: store.projects[0], kind: .terminal, show: false)
        return (store, row, ControlStateSource(store: store), ControlEventHub(store: store))
    }

    private func message(_ event: ControlEvent) throws -> ControlMessage { try event.message() }

    /// A notification whose body tells it from the others.
    private func numbered(_ number: Int, _ store: ProjectStore, _ row: TerminalRef) {
        store.events.emit(.notification(project: store.projects[0], ref: row, title: "n", body: "\(number)"))
    }

    private func wroteNumbered(_ number: Int, _ row: TerminalRef) throws -> Did {
        .wrote(try message(.notification(terminal: row.id, title: "n", body: "\(number)")))
    }

    /// The bell and the state that shows its flag are written in one turn, the state
    /// first: a client that reads the bell already has `needs_attention`.
    @Test func aBellIsWrittenAfterTheStateThatShowsItsFlag() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        let (session, transport) = makeSession(store, source, hub)
        await send(session, hello())
        session.writable()
        let before = transport.did.count

        store.handle(.bell(sessionId: row.sessionId))

        let after = Array(transport.did.dropFirst(before))
        try #require(after.count == 2)
        guard case let .wrote(.state(ControlPart.workspaces, value)) = after[0] else {
            Issue.record("the state was not written first: \(after)")
            return
        }
        let workspaces = try ControlJSON.decode([Workspace].self, from: value)
        #expect(workspaces[0].terminals.first { $0.id == row.id }?.needsAttention == true)
        #expect(after[1] == .wrote(try message(.bell(terminal: row.id))))
    }

    /// A restart clears the bell from inside its own mutation, and the session that is
    /// handed the event writes the state as it is then. The first `workspaces` part
    /// after the restart must already be the restarted row: running, with its new
    /// session and no status of the program that was there.
    @Test func theFirstStateAfterARestartThatClearsABellShowsTheRestartedRow() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        // A row whose program has ended with a result nobody has seen, and a bell.
        store.handle(.programStatus(sessionId: row.sessionId, .report(.set(id: nil, ProgramStatusRecord(state: .done)))))
        store.handle(.bell(sessionId: row.sessionId))
        store.handle(.terminated(sessionId: row.sessionId))
        let (session, transport) = makeSession(store, source, hub)
        await send(session, hello())
        session.writable()
        let stale = try workspacesPart(transport.did.last, id: row.id)
        #expect(stale.needsAttention)
        #expect(stale.exited)
        #expect(stale.status?.state == .done)
        let before = transport.did.count

        let restarted = try await store.restart(sessionId: row.sessionId, show: false)

        let after = Array(transport.did.dropFirst(before))
        let firstPart = try #require(after.first { if case .wrote(.state(ControlPart.workspaces, _)) = $0 { return true }; return false })
        let first = try workspacesPart(firstPart, id: row.id)
        #expect(first.session == restarted.sessionId)
        #expect(first.session != row.sessionId)
        #expect(first.running)
        #expect(!first.exited)
        #expect(!first.needsAttention)
        #expect(first.status == nil)
        // And the event follows that state.
        #expect(after.contains(.wrote(try message(.attentionCleared(terminal: row.id)))))
    }

    private func workspacesPart(_ did: Did?, id: UUID) throws -> TerminalRow {
        guard case let .wrote(.state(ControlPart.workspaces, value))? = did else {
            throw ControlTestFailure("no workspaces part: \(String(describing: did))")
        }
        let workspaces = try ControlJSON.decode([Workspace].self, from: value)
        return try #require(workspaces.lazy.flatMap(\.terminals).first { $0.id == id })
    }

    @Test func anEventWhileStateIsInFlightWaitsAndFollowsTheParts() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        let (session, transport) = makeSession(store, source, hub)
        await send(session, hello())
        let first = try state(source)

        // No `writable()` since the first state: the flag's state may not go yet,
        // and the bell may not pass it.
        store.handle(.bell(sessionId: row.sessionId))
        #expect(transport.did == [.wrote(hello()), .wrote(first)])
        #expect(session.waitingEvents == 1)

        session.writable()
        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(try state(source)),
                                  .wrote(try message(.bell(terminal: row.id)))])
        #expect(session.waitingEvents == 0)
    }

    /// An event that changed nothing this connection has not been sent goes at once,
    /// state in flight or not, as such a response does.
    @Test func anEventWithNoStateOfItsOwnIsWrittenWhileStateIsInFlight() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        let (session, transport) = makeSession(store, source, hub)
        await send(session, hello())
        let first = try state(source)

        store.events.emit(.bell(project: store.projects[0], ref: row))

        #expect(transport.did == [.wrote(hello()), .wrote(first), .wrote(try message(.bell(terminal: row.id)))])
    }

    @Test func aHeldResponseAndALaterEventKeepTheirOrder() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        let (session, transport) = makeSession(store, source, hub)
        await send(session, hello())
        let first = try state(source)

        let asked = ask(session, try openRequest(id: 7, in: store))
        await until("the response being held") { session.holdsResponse }
        store.events.emit(.bell(project: store.projects[0], ref: row))
        #expect(transport.did == [.wrote(hello()), .wrote(first)])

        session.writable()
        await until("the caller being let go") { asked.count == 1 }
        try #require(transport.did.count == 5)
        #expect(transport.did[2] == .wrote(try state(source)))
        guard case .wrote(.response(7, .success)) = transport.did[3] else {
            Issue.record("the response was not written before the event: \(transport.did)")
            return
        }
        #expect(transport.did[4] == .wrote(try message(.bell(terminal: row.id))))
    }

    /// A response whose action changed nothing would be written at once, but an
    /// event that arrived before it waits, so it waits behind that event.
    @Test func aWaitingEventAndALaterResponseKeepTheirOrder() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        let (session, transport) = makeSession(store, source, hub)
        await send(session, hello())
        let first = try state(source)

        store.handle(.bell(sessionId: row.sessionId))
        let asked = ask(session, try stopOfNothing(id: 2))
        await until("the response being held") { session.holdsResponse }
        #expect(transport.did == [.wrote(hello()), .wrote(first)])

        session.writable()
        await until("the caller being let go") { asked.count == 1 }
        try #require(transport.did.count == 5)
        #expect(transport.did[2] == .wrote(try state(source)))
        #expect(transport.did[3] == .wrote(try message(.bell(terminal: row.id))))
        #expect(code(transport.responses.first) == "not-found")
        #expect(isResponse(transport.did[4]))
        #expect(!session.holdsResponse)
    }

    /// 300 events behind a state that may not go: the oldest 44 are dropped, never
    /// coalesced, and the 256 newest follow the state in their order.
    @Test func atMost256EventsWaitAndTheOldestAreDropped() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        let (session, transport) = makeSession(store, source, hub)
        await send(session, hello())
        let first = try state(source)
        #expect(store.declareTerminalRow(slot: "spare", for: store.projects[0].id))

        for number in 0..<300 { numbered(number, store, row) }
        #expect(transport.did == [.wrote(hello()), .wrote(first)])
        #expect(session.waitingEvents == ControlSession.maxWaitingEvents)
        #expect(ControlSession.maxWaitingEvents == 256)

        session.writable()
        let expected = [.wrote(hello()), .wrote(first), .wrote(try state(source))]
            + (try (44..<300).map { try wroteNumbered($0, row) })
        #expect(transport.did == expected)
        #expect(session.waitingEvents == 0)
    }

    /// Events handed to the transport count until it drains: 256 go, the rest wait
    /// for `writable()`, and none is lost.
    @Test func eventsTheTransportHasNotDrainedCountTowardsTheBound() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        let (session, transport) = makeSession(store, source, hub)
        await send(session, hello())
        session.writable()
        let before = transport.did

        for number in 0..<300 { numbered(number, store, row) }
        #expect(transport.did == before + (try (0..<256).map { try wroteNumbered($0, row) }))
        #expect(session.waitingEvents == 44)

        session.writable()
        #expect(transport.did == before + (try (0..<300).map { try wroteNumbered($0, row) }))
        #expect(session.waitingEvents == 0)
    }

    @Test func showTerminalReachesOnlyASessionMadeForIt() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        let (local, localTransport) = makeSession(store, source, hub, local: true)
        let (remote, remoteTransport) = makeSession(store, source, hub)
        await send(local, hello())
        await send(remote, hello())
        local.writable()
        remote.writable()
        let localBefore = localTransport.did
        let remoteBefore = remoteTransport.did

        store.events.emit(.showTerminal(sessionId: row.sessionId))

        #expect(localTransport.did == localBefore + [.wrote(try message(.showTerminal(terminal: row.id)))])
        #expect(remoteTransport.did == remoteBefore)
    }

    @Test func noEventBeforeHelloOrAfterEnd() async throws {
        let (store, row, source, hub) = try await makeEventWorld()
        let (session, transport) = makeSession(store, source, hub, local: true)

        store.events.emit(.bell(project: store.projects[0], ref: row))
        #expect(transport.did.isEmpty)
        #expect(hub.subscriberCount == 0)

        await send(session, hello())
        #expect(hub.subscriberCount == 1)
        // One waits behind the first state, and goes nowhere either.
        #expect(store.declareTerminalRow(slot: "spare", for: store.projects[0].id))
        store.events.emit(.bell(project: store.projects[0], ref: row))
        #expect(session.waitingEvents == 1)
        let after = transport.did

        session.end()
        #expect(hub.subscriberCount == 0)
        #expect(session.waitingEvents == 0)
        store.events.emit(.bell(project: store.projects[0], ref: row))
        store.events.emit(.showTerminal(sessionId: row.sessionId))
        session.writable()
        #expect(transport.did == after)
    }

    // MARK: - Logs

    /// A store with one workspace whose `wietty.json` has a process `web`, on a fake launcher.
    private func makeJobStore() throws -> (store: ProjectStore, launcher: FakeProcessLauncher, web: JobRef) {
        let launcher = FakeProcessLauncher()
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService(), gitProvider: FakeGitInfoProvider(),
                                 processSupervisor: ProcessSupervisor(launcher: launcher),
                                 testSupervisor: TestSupervisor(launcher: launcher),
                                 checkSupervisor: CheckSupervisor(launcher: launcher))
        let folder = makeFolder()
        let project = try store.addProject(url: folder)
        let config = WorkspaceConfig(name: nil, agents: [], terminals: [],
                                     processes: ["web": ProcessConfig(command: "serve", kind: .longRunning)],
                                     tests: [:], checks: [:])
        store.processes.apply(config, projectId: project.id, directory: folder)
        return (store, launcher, JobRef(workspace: project.id, kind: .process, name: "web"))
    }

    /// A change to the `groups` part only, and the turn in which the source tells of it.
    /// Unlike `change`, it leaves `wietty.json` and so the jobs alone.
    private func groupCreated(_ store: ProjectStore, _ heard: Heard) async {
        let before = heard.count
        _ = store.createGroup(named: "Group \(UUID().uuidString)")
        await until("the source telling of the group") { heard.count > before }
    }

    private func subscribe(id: Int, to job: JobRef) throws -> ControlMessage {
        .request(id: id, method: ControlMethod.logSubscribe, params: try ControlJSON.encode(job))
    }

    private func unsubscribe(id: Int, from subscription: Int) throws -> ControlMessage {
        .request(id: id, method: ControlMethod.logUnsubscribe,
                 params: try ControlJSON.encode(LogUnsubscribeParams(subscription: subscription)))
    }

    private func subscribed(id: Int, _ subscription: Int) throws -> Did {
        .wrote(.response(id: id, outcome: .success(try ControlJSON.encode(LogSubscribeResult(subscription: subscription)))))
    }

    private func logs(_ transport: Transport) -> [LogChunk] {
        transport.everything.compactMap {
            if case let .wrote(.log(chunk)) = $0 { return chunk }
            return nil
        }
    }

    private func isLog(_ did: Did) -> Bool {
        if case .wrote(.log) = did { return true }
        return false
    }

    /// A session past its handshake with nothing in flight, the process started and
    /// two lines in its log.
    private func makeLogWorld() async throws
        -> (store: ProjectStore, launcher: FakeProcessLauncher, web: JobRef, source: ControlStateSource,
            session: ControlSession, transport: Transport, heard: Heard) {
        let (store, launcher, web) = try makeJobStore()
        let process = try #require(ControlDispatcher(store: store).job(web))
        #expect(process.start())
        launcher.last.onOutput("one\ntwo\n")
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        session.writable()
        return (store, launcher, web, source, session, transport, heard)
    }

    @Test func theResponseToSubscribeIsWrittenBeforeTheHistory() async throws {
        let world = try await makeLogWorld()
        let before = world.transport.everything.count

        await send(world.session, try subscribe(id: 1, to: world.web))

        #expect(Array(world.transport.everything.dropFirst(before)) == [
            try subscribed(id: 1, 1),
            .wrote(.log(LogChunk(subscription: 1, first: 0, from: 0, lines: ["one", "two"]))),
        ])
        #expect(world.session.logSubscriptions == 1)
    }

    @Test func subscribeAndUnsubscribeAnswerTheirErrors() async throws {
        let world = try await makeLogWorld()
        let otherWorkspace = JobRef(workspace: UUID(), kind: .process, name: "web")
        let otherName = JobRef(workspace: world.web.workspace, kind: .process, name: "nope")
        await send(world.session, try subscribe(id: 1, to: otherWorkspace))
        await send(world.session, try subscribe(id: 2, to: otherName))
        await send(world.session, .request(id: 3, method: ControlMethod.logSubscribe,
                                           params: Data(#"{"workspace":7}"#.utf8)))
        await send(world.session, try unsubscribe(id: 4, from: 1))
        await send(world.session, .request(id: 5, method: ControlMethod.logUnsubscribe, params: Data("{}".utf8)))

        let errors = world.transport.responses.compactMap { message -> ControlError? in
            if case let .response(_, .failure(error)) = message { return error }
            return nil
        }
        #expect(errors.map(\.code) == ["not-found", "not-found", "invalid", "not-found", "invalid"])
        #expect(errors.map(\.message) == ["No such workspace.", "No such process.",
                                          "The parameters are missing or malformed.",
                                          "No log subscription has that id.",
                                          "The parameters are missing or malformed."])
        #expect(logs(world.transport).isEmpty)
        #expect(world.session.logSubscriptions == 0)
    }

    @Test func unsubscribeAnswersEmptyAndNothingMoreIsSent() async throws {
        let world = try await makeLogWorld()
        await send(world.session, try subscribe(id: 1, to: world.web))
        world.session.writable()
        await send(world.session, try unsubscribe(id: 2, from: 1))
        #expect(world.transport.everything.last == .wrote(.response(id: 2, outcome: .success(ControlJSON.emptyObject))))
        #expect(world.session.logSubscriptions == 0)

        world.launcher.last.onOutput("three\n")
        let before = world.heard.count
        await until("the source telling of the output") { world.heard.count > before }
        world.session.writable()
        #expect(logs(world.transport).count == 1)
    }

    @Test func noSecondRoundBeforeWritableAndOneAfterIt() async throws {
        let world = try await makeLogWorld()
        await send(world.session, try subscribe(id: 1, to: world.web))
        #expect(logs(world.transport).count == 1)

        // The output changes the `jobs` part too (its `log_end`), so the turn in which
        // the source tells is the turn the session's logs were told in as well.
        world.launcher.last.onOutput("three\n")
        let before = world.heard.count
        await until("the source telling of the output") { world.heard.count > before }
        #expect(logs(world.transport).count == 1)

        world.session.writable()
        #expect(logs(world.transport) == [
            LogChunk(subscription: 1, first: 0, from: 0, lines: ["one", "two"]),
            LogChunk(subscription: 1, first: 0, from: 2, lines: ["three"]),
        ])
    }

    @Test func aChangeWithNothingInFlightIsSentOnTheNextTurn() async throws {
        let world = try await makeLogWorld()
        await send(world.session, try subscribe(id: 1, to: world.web))
        world.session.writable()

        world.launcher.last.onOutput("three\n")
        #expect(logs(world.transport).count == 1)
        await until("the output being sent") { logs(world.transport).count == 2 }
        #expect(logs(world.transport).last == LogChunk(subscription: 1, first: 0, from: 2, lines: ["three"]))
    }

    @Test func stateIsWrittenBeforeLogsInWritable() async throws {
        let world = try await makeLogWorld()
        await send(world.session, try subscribe(id: 1, to: world.web))
        // State goes in flight with a change of its own.
        await change(world.store, world.source, world.heard)
        world.launcher.last.onOutput("three\n")
        let before = world.heard.count
        await until("the source telling of the output") { world.heard.count > before }
        let mark = world.transport.everything.count

        world.session.writable()
        let after = Array(world.transport.everything.dropFirst(mark))
        let firstLog = try #require(after.firstIndex(where: isLog))
        #expect(firstLog > 0)
        #expect(after[..<firstLog].allSatisfy(isState))
        #expect(after[firstLog...].allSatisfy(isLog))
        #expect(after.contains { if case .wrote(.state(ControlPart.jobs, _)) = $0 { return true }; return false })
    }

    @Test func aLongHistoryGoesOutInOneMessagePerWritable() async throws {
        let world = try await makeLogWorld()
        let line = String(repeating: "x", count: 8192)
        for _ in 0..<500 { world.launcher.last.onOutput(line + "\n") }
        await send(world.session, try subscribe(id: 1, to: world.web))
        #expect(logs(world.transport).count == 1)

        var client = LogLines()
        client.apply(try #require(logs(world.transport).first))
        var rounds = 1
        while true {
            let count = logs(world.transport).count
            world.session.writable()
            guard logs(world.transport).count > count else { break }
            #expect(logs(world.transport).count == count + 1)
            client.apply(try #require(logs(world.transport).last))
            rounds += 1
            guard rounds < 100 else { Issue.record("never caught up"); break }
        }
        #expect(rounds > 1)
        let log = try #require(ControlDispatcher(store: world.store).job(world.web)?.log)
        #expect(client.first == log.firstLineNumber && client.texts == log.lines)
    }

    @Test func aDefinitionRemovedWhileIdleIsGoneAfterTheStateThatRemovesIt() async throws {
        let (store, _, web) = try makeJobStore()
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        session.writable()
        await send(session, try subscribe(id: 1, to: web))
        session.writable()
        let mark = transport.everything.count

        let empty = WorkspaceConfig(name: nil, agents: [], terminals: [], processes: [:], tests: [:], checks: [:])
        store.processes.apply(empty, projectId: web.workspace, directory: makeFolder())
        let before = heard.count
        await until("the source telling of the removal") { heard.count > before }

        let after = Array(transport.everything.dropFirst(mark))
        #expect(after.count == 2)
        #expect(after.first.map { if case .wrote(.state(ControlPart.jobs, _)) = $0 { return true }; return false } == true)
        #expect(after.last == .wrote(.log(LogChunk(subscription: 1, first: 0, from: 0, lines: [], gone: true))))
        #expect(session.logSubscriptions == 0)
    }

    @Test func withStateInFlightGoneWaitsForWritableAndFollowsTheJobsPart() async throws {
        let (store, _, web) = try makeJobStore()
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let (session, transport) = makeSession(store, source)
        await send(session, hello())
        session.writable()
        await send(session, try subscribe(id: 1, to: web))
        session.writable()
        // State goes in flight with a change of its own, one that leaves the jobs as they are.
        await groupCreated(store, heard)
        let mark = transport.everything.count

        let empty = WorkspaceConfig(name: nil, agents: [], terminals: [], processes: [:], tests: [:], checks: [:])
        store.processes.apply(empty, projectId: web.workspace, directory: makeFolder())
        let before = heard.count
        await until("the source telling of the removal") { heard.count > before }
        #expect(transport.everything.count == mark)

        session.writable()
        let after = Array(transport.everything.dropFirst(mark))
        #expect(after.count == 2)
        #expect(after.first.map { if case .wrote(.state(ControlPart.jobs, _)) = $0 { return true }; return false } == true)
        #expect(after.last == .wrote(.log(LogChunk(subscription: 1, first: 0, from: 0, lines: [], gone: true))))
    }

    @Test func anOrphanIsGoneWhenItStopsAndNotWhenItIsOrphaned() async throws {
        let world = try await makeLogWorld()
        await send(world.session, try subscribe(id: 1, to: world.web))
        world.session.writable()

        let empty = WorkspaceConfig(name: nil, agents: [], terminals: [], processes: [:], tests: [:], checks: [:])
        world.store.processes.apply(empty, projectId: world.web.workspace, directory: makeFolder())
        let before = world.heard.count
        await until("the source telling of the orphan") { world.heard.count > before }
        world.session.writable()
        #expect(!logs(world.transport).contains { $0.gone })
        #expect(world.session.logSubscriptions == 1)

        world.launcher.last.onExit(0)
        await until("the orphan's gone") {
            world.session.writable()
            return logs(world.transport).contains { $0.gone }
        }
        #expect(logs(world.transport).last == LogChunk(subscription: 1, first: 0, from: 2, lines: [], gone: true))
        #expect(world.session.logSubscriptions == 0)
        #expect(ControlDispatcher(store: world.store).job(world.web) == nil)
    }

    @Test func withStateInFlightAnAppendedLineWaitsForWritableAndFollowsTheState() async throws {
        let world = try await makeLogWorld()
        await send(world.session, try subscribe(id: 1, to: world.web))
        world.session.writable()
        await groupCreated(world.store, world.heard)
        let mark = world.transport.everything.count

        world.launcher.last.onOutput("three\n")
        let before = world.heard.count
        await until("the source telling of the output") { world.heard.count > before }
        #expect(world.transport.everything.count == mark)

        world.session.writable()
        let after = Array(world.transport.everything.dropFirst(mark))
        #expect(after.count == 2)
        #expect(after.first.map { if case .wrote(.state(ControlPart.jobs, _)) = $0 { return true }; return false } == true)
        #expect(after.last == .wrote(.log(LogChunk(subscription: 1, first: 0, from: 2, lines: ["three"]))))
    }

    @Test func aWritableInsideTheWriteOfALogKeepsTheRestOfTheRoundInFlight() async throws {
        let world = try await makeLogWorld()
        // Two subscriptions whose histories wait behind the first one's.
        await send(world.session, try subscribe(id: 1, to: world.web))
        await send(world.session, try subscribe(id: 2, to: world.web))
        // The next round holds the second history and the first one's new line. The
        // transport says writable from inside the write of the first of them, once.
        world.launcher.last.onOutput("three\n")
        var nested = false
        world.transport.onWrite = { [weak transport = world.transport, session = world.session] in
            guard !nested, case .wrote(.log)? = transport?.everything.last else { return }
            nested = true
            session.writable()
        }
        let before = world.heard.count
        await until("the source telling of the output") { world.heard.count > before }
        world.session.writable()
        #expect(nested)
        world.transport.onWrite = nil
        let written = logs(world.transport).count
        #expect(written == 3)

        // A later change starts no round before the next writable.
        world.launcher.last.onOutput("four\n")
        let again = world.heard.count
        await until("the source telling of the next output") { world.heard.count > again }
        #expect(logs(world.transport).count == written)
        world.session.writable()
        #expect(Array(logs(world.transport).dropFirst(written)) == [
            LogChunk(subscription: 1, first: 0, from: 3, lines: ["four"]),
            LogChunk(subscription: 2, first: 0, from: 3, lines: ["four"]),
        ])
    }

    @Test func endLeavesNoSubscriptionAndNothingCallsIntoTheSession() async throws {
        let world = try await makeLogWorld()
        await send(world.session, try subscribe(id: 1, to: world.web))
        await send(world.session, try subscribe(id: 2, to: world.web))
        #expect(world.session.logSubscriptions == 2)
        // A change the session's logs have seen, whose turn comes after the end.
        world.launcher.last.onOutput("three\n")
        world.session.end()
        #expect(world.session.logSubscriptions == 0)
        let after = world.transport.everything

        let before = world.heard.count
        await until("the source telling of the output") { world.heard.count > before }
        world.session.writable()
        #expect(world.transport.everything == after)
    }

    // MARK: - A log_end that only moves

    /// A session on a clock the test moves, holding a `jobs` part that only moved its
    /// `log_end` for 250 ms after its last `jobs` message.
    private func makeTimedSession(_ store: ProjectStore, _ source: ControlStateSource, _ time: ManualTime)
        -> (session: ControlSession, transport: Transport) {
        let transport = Transport()
        let session = ControlSession(dispatcher: ControlDispatcher(store: store), source: source,
                                     logEndInterval: .milliseconds(250),
                                     now: { time.now }, schedule: { time.schedule($0, $1) },
                                     write: { transport.write($0) }, close: { transport.close() })
        return (session, transport)
    }

    /// Every `jobs` message a transport was handed, decoded.
    private func jobsMessages(_ transport: Transport) throws -> [[JobWorkspace]] {
        try transport.everything.compactMap {
            guard case let .wrote(.state(ControlPart.jobs, value)) = $0 else { return nil }
            return try ControlJSON.decode([JobWorkspace].self, from: value)
        }
    }

    /// One line of output, the turn in which the source tells of it, and a transport
    /// that has sent whatever was written.
    private func line(_ text: String, _ launcher: FakeProcessLauncher, _ heard: Heard,
                      _ sessions: ControlSession...) async {
        let before = heard.count
        launcher.last.onOutput(text + "\n")
        await until("the source telling of the line") { heard.count > before }
        sessions.forEach { $0.writable() }
    }

    /// A process that logs 100 lines over a second: its `jobs` part is sent at most
    /// once per 250 ms, and the last one, sent when the time is up after the last line,
    /// carries the last `log_end`.
    @Test func aBurstOfLogEndChangesIsSentAtMostFourTimesASecondAndTheLastGoesOut() async throws {
        let (store, launcher, web) = try makeJobStore()
        let process = try #require(ControlDispatcher(store: store).job(web))
        #expect(process.start())
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let time = ManualTime()
        let (session, transport) = makeTimedSession(store, source, time)
        var sent: [ContinuousClock.Instant] = []
        transport.onWrite = {
            if case .wrote(.state(ControlPart.jobs, _))? = transport.everything.last { sent.append(time.now) }
        }
        await send(session, hello())
        session.writable()
        #expect(sent.count == 1)

        for index in 0..<100 {
            await line("line \(index)", launcher, heard, session)
            time.advance(.milliseconds(10))
            session.writable()
        }
        let duringBurst = sent.count - 1
        time.advance(.milliseconds(250))

        #expect(duringBurst <= 4, "\(duringBurst) jobs messages in one second")
        #expect(sent.count - 1 <= 5)
        for (earlier, later) in zip(sent, sent.dropFirst()) {
            #expect(later - earlier >= .milliseconds(250))
        }
        let last = try #require(try jobsMessages(transport).last)
        #expect(last[0].processes[0].logEnd == process.log.end)
        #expect(process.log.end == 100)
        #expect(time.scheduled == 0)
    }

    /// The same with the clock standing still: nothing during the burst, one message
    /// when the time is up.
    @Test func aBurstWithinTheIntervalIsOneMessageWhenItIsUp() async throws {
        let (store, launcher, web) = try makeJobStore()
        let process = try #require(ControlDispatcher(store: store).job(web))
        #expect(process.start())
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let time = ManualTime()
        let (session, transport) = makeTimedSession(store, source, time)
        await send(session, hello())
        session.writable()

        for index in 0..<100 { await line("line \(index)", launcher, heard, session) }
        #expect(try jobsMessages(transport).count == 1)
        #expect(time.scheduled == 1)

        time.advance(.milliseconds(250))
        #expect(try jobsMessages(transport).count == 2)
        #expect(try jobsMessages(transport).last?[0].processes[0].logEnd == process.log.end)
    }

    /// A change of state in the middle of a burst is sent at once, held part or not,
    /// and carries the `log_end` of the moment.
    @Test func aStateChangeDuringABurstIsSentAtOnceWithTheCurrentLogEnd() async throws {
        let (store, launcher, web) = try makeJobStore()
        let process = try #require(ControlDispatcher(store: store).job(web))
        #expect(process.start())
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let time = ManualTime()
        let (session, transport) = makeTimedSession(store, source, time)
        await send(session, hello())
        session.writable()
        for index in 0..<5 { await line("line \(index)", launcher, heard, session) }
        #expect(try jobsMessages(transport).count == 1)

        launcher.last.onOutput("one more\n")
        process.stop()
        let before = heard.count
        await until("the source telling of the stop") { heard.count > before }

        let messages = try jobsMessages(transport)
        #expect(messages.count == 2)
        let row = try #require(messages.last?[0].processes.first)
        #expect(row.state == .stopping)
        #expect(row.logEnd == process.log.end)
        #expect(row.logEnd == 6)
    }

    /// A line is not held behind a `jobs` part that only moved its `log_end`: the `log`
    /// message goes out, and the part follows when its time is up.
    @Test func aLineIsNotHeldBehindAJobsPartThatOnlyMovedItsLogEnd() async throws {
        let (store, launcher, web) = try makeJobStore()
        let process = try #require(ControlDispatcher(store: store).job(web))
        #expect(process.start())
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let time = ManualTime()
        let (session, transport) = makeTimedSession(store, source, time)
        await send(session, hello())
        session.writable()
        await send(session, try subscribe(id: 1, to: web))
        session.writable()
        let mark = transport.everything.count

        await line("three", launcher, heard)
        #expect(Array(transport.everything.dropFirst(mark))
            == [.wrote(.log(LogChunk(subscription: 1, first: 0, from: 0, lines: ["three"])))])

        session.writable()
        time.advance(.milliseconds(250))
        let after = Array(transport.everything.dropFirst(mark + 1))
        #expect(after.count == 1)
        #expect(try jobsMessages(transport).last?[0].processes[0].logEnd == 1)
    }

    /// A session that ends drops what it holds, and its wake writes nothing.
    @Test func aHeldPartIsDroppedWhenTheSessionEnds() async throws {
        let (store, launcher, web) = try makeJobStore()
        let process = try #require(ControlDispatcher(store: store).job(web))
        #expect(process.start())
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let time = ManualTime()
        let (session, transport) = makeTimedSession(store, source, time)
        await send(session, hello())
        session.writable()
        await line("one", launcher, heard, session)
        #expect(time.scheduled == 1)
        let after = transport.everything

        session.end()
        time.advance(.seconds(1))

        #expect(transport.everything == after)
        #expect(time.scheduled == 0)
    }

    /// Each connection holds on its own: one whose last `jobs` message is old enough
    /// is sent the line's `log_end` at once, one that was sent a part just now waits.
    @Test func aSecondSessionHoldsOnItsOwn() async throws {
        let (store, launcher, web) = try makeJobStore()
        let process = try #require(ControlDispatcher(store: store).job(web))
        #expect(process.start())
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let time = ManualTime()
        let (early, earlyTransport) = makeTimedSession(store, source, time)
        await send(early, hello())
        early.writable()
        time.advance(.milliseconds(200))
        let (late, lateTransport) = makeTimedSession(store, source, time)
        await send(late, hello())
        late.writable()
        time.advance(.milliseconds(60))

        await line("one", launcher, heard, early, late)
        #expect(try jobsMessages(earlyTransport).count == 2)
        #expect(try jobsMessages(lateTransport).count == 1)

        time.advance(.milliseconds(190))
        #expect(try jobsMessages(lateTransport).count == 2)
        #expect(try jobsMessages(lateTransport).last?[0].processes[0].logEnd == 1)
        #expect(try jobsMessages(earlyTransport).count == 2)
    }

    /// A timed session past its handshake with a line of `web` held: the clock stands
    /// still, so every later `jobs` message is one the hold let through as a real change.
    private func makeHeldWorld() async throws
        -> (store: ProjectStore, launcher: FakeProcessLauncher, web: JobRef, source: ControlStateSource,
            session: ControlSession, transport: Transport, heard: Heard, time: ManualTime) {
        let (store, launcher, web) = try makeJobStore()
        let process = try #require(ControlDispatcher(store: store).job(web))
        #expect(process.start())
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let time = ManualTime()
        let (session, transport) = makeTimedSession(store, source, time)
        await send(session, hello())
        session.writable()
        await line("one", launcher, heard, session)
        #expect(time.scheduled == 1)
        return (store, launcher, web, source, session, transport, heard, time)
    }

    private func isJobs(_ did: Did?) -> Bool {
        if case .wrote(.state(ControlPart.jobs, _))? = did { return true }
        return false
    }

    /// A definition removed while a line is held: the `jobs` part that drops the row goes
    /// at once, and the `gone` behind it, with no time passing.
    @Test func withAPartHeldADefinitionRemovedIsTheJobsPartAndThenGone() async throws {
        let (store, launcher, web) = try makeJobStore()
        let folder = makeFolder()
        let both = WorkspaceConfig(name: nil, agents: [], terminals: [],
                                   processes: ["web": ProcessConfig(command: "serve", kind: .longRunning),
                                               "idle": ProcessConfig(command: "idle", kind: .longRunning)],
                                   tests: [:], checks: [:])
        store.processes.apply(both, projectId: web.workspace, directory: folder)
        let idle = JobRef(workspace: web.workspace, kind: .process, name: "idle")
        let process = try #require(ControlDispatcher(store: store).job(web))
        #expect(process.start())
        let source = ControlStateSource(store: store)
        let heard = listen(to: source)
        let time = ManualTime()
        let (session, transport) = makeTimedSession(store, source, time)
        await send(session, hello())
        session.writable()
        await send(session, try subscribe(id: 1, to: idle))
        session.writable()
        await line("one", launcher, heard, session)
        #expect(time.scheduled == 1)
        let mark = transport.everything.count

        let onlyWeb = WorkspaceConfig(name: nil, agents: [], terminals: [],
                                      processes: ["web": ProcessConfig(command: "serve", kind: .longRunning)],
                                      tests: [:], checks: [:])
        store.processes.apply(onlyWeb, projectId: web.workspace, directory: folder)
        let before = heard.count
        await until("the source telling of the removal") { heard.count > before }

        let after = Array(transport.everything.dropFirst(mark))
        #expect(after.count == 2)
        #expect(isJobs(after.first))
        #expect(after.last == .wrote(.log(LogChunk(subscription: 1, first: 0, from: 0, lines: [], gone: true))))
        #expect(try jobsMessages(transport).last?[0].processes.map(\.name) == ["web"])
    }

    /// A request while a line is held: the state its action produced goes before its
    /// response, with no time passing.
    @Test func withAPartHeldAStopsJobsPartComesBeforeItsResponse() async throws {
        let world = try await makeHeldWorld()
        let mark = world.transport.everything.count

        await send(world.session, .request(id: 7, method: ControlMethod.jobStop,
                                           params: try ControlJSON.encode(world.web)))

        let after = Array(world.transport.everything.dropFirst(mark))
        let response = try #require(after.firstIndex(where: isResponse))
        #expect(after[..<response].contains(where: isJobs))
        #expect(try jobsMessages(world.transport).last?[0].processes[0].state == .stopping)
        #expect(try jobsMessages(world.transport).last?[0].processes[0].logEnd == 1)
    }

    /// The wake comes while other state is in flight: it writes nothing, and the next
    /// `writable()` writes the part with the last `log_end`.
    @Test func aWakeWhileStateIsInFlightLeavesThePartToWritable() async throws {
        let world = try await makeHeldWorld()
        await line("two", world.launcher, world.heard)
        await groupCreated(world.store, world.heard)
        let mark = world.transport.everything.count

        world.time.advance(.milliseconds(250))
        #expect(world.transport.everything.count == mark)
        #expect(world.time.scheduled == 0)

        world.session.writable()
        let after = Array(world.transport.everything.dropFirst(mark))
        #expect(after.count == 1)
        #expect(isJobs(after.first))
        #expect(try jobsMessages(world.transport).last?[0].processes[0].logEnd == 2)
    }

    /// A real change sent while a wake waits: the next held part is due later than that
    /// wake, which finds it still held and makes a wake for the rest.
    @Test func anOldWakeFindsThePartHeldAgainAndWaitsForTheRest() async throws {
        let world = try await makeHeldWorld()
        let process = try #require(ControlDispatcher(store: world.store).job(world.web))
        world.time.advance(.milliseconds(100))
        process.stop()
        let before = world.heard.count
        await until("the source telling of the stop") { world.heard.count > before }
        world.session.writable()
        #expect(try jobsMessages(world.transport).count == 2)
        world.time.advance(.milliseconds(10))
        await line("two", world.launcher, world.heard, world.session)

        world.time.advance(.milliseconds(140))
        #expect(try jobsMessages(world.transport).count == 2)
        #expect(world.time.scheduled == 1)

        world.time.advance(.milliseconds(100))
        #expect(try jobsMessages(world.transport).count == 3)
        #expect(try jobsMessages(world.transport).last?[0].processes[0].logEnd == 2)
        #expect(world.time.scheduled == 0)
    }
}
