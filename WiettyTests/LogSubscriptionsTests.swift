import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The log subscriptions of one connection, on supervisors with a fake launcher,
/// resolving through the dispatcher as a session does.
@MainActor
@Suite struct LogSubscriptionsTests {
    @MainActor
    private final class Counter {
        var count = 0
    }

    private struct World {
        let store: ProjectStore
        let dispatcher: ControlDispatcher
        let launcher: FakeProcessLauncher
        let workspace: UUID
        let folder: URL
        let subscriptions: LogSubscriptions
        let changed: Counter

        var web: JobRef { JobRef(workspace: workspace, kind: .process, name: "web") }
        var unit: JobRef { JobRef(workspace: workspace, kind: .test, name: "unit") }
        var lint: JobRef { JobRef(workspace: workspace, kind: .check, name: "lint") }
    }

    private static let config = WorkspaceConfig(
        name: nil, agents: [], terminals: [],
        processes: ["web": ProcessConfig(command: "serve", kind: .longRunning)],
        tests: ["unit": TestConfig(command: "run-unit")],
        checks: ["lint": CheckConfig(command: "run-lint")])

    private func make() throws -> World {
        let launcher = FakeProcessLauncher()
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService(), gitProvider: FakeGitInfoProvider(),
                                 processSupervisor: ProcessSupervisor(launcher: launcher),
                                 testSupervisor: TestSupervisor(launcher: launcher),
                                 checkSupervisor: CheckSupervisor(launcher: launcher))
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let project = try store.addProject(url: folder)
        store.processes.apply(Self.config, projectId: project.id, directory: folder)
        store.testSupervisor.apply(Self.config, projectId: project.id, directory: folder)
        store.checkSupervisor.apply(Self.config, projectId: project.id, directory: folder)
        let dispatcher = ControlDispatcher(store: store)
        let changed = Counter()
        let subscriptions = LogSubscriptions(resolve: { dispatcher.job($0) }, changed: { changed.count += 1 })
        return World(store: store, dispatcher: dispatcher, launcher: launcher, workspace: project.id,
                     folder: folder, subscriptions: subscriptions, changed: changed)
    }

    /// Gives the main actor away until the condition holds. The limit only ends a run
    /// in which it never does: it fails the test and proves nothing by passing.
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

    private func expectError(_ code: String, _ message: String, sourceLocation: SourceLocation = #_sourceLocation,
                             _ body: () throws -> Void) {
        do {
            try body()
            Issue.record("no error where one was expected", sourceLocation: sourceLocation)
        } catch let error as ControlError {
            #expect(error.code == code, sourceLocation: sourceLocation)
            #expect(error.message == message, sourceLocation: sourceLocation)
        } catch {
            Issue.record("not a ControlError: \(error)", sourceLocation: sourceLocation)
        }
    }

    /// Starts the process and writes `text` as its output.
    private func output(_ world: World, _ text: String) {
        world.launcher.last.onOutput(text)
    }

    // MARK: - Ids and limits

    @Test func idsCountUpFromOne() throws {
        let world = try make()
        #expect(try world.subscriptions.subscribe(world.web) == 1)
        #expect(try world.subscriptions.subscribe(world.unit) == 2)
        // The same job twice is two subscriptions.
        #expect(try world.subscriptions.subscribe(world.web) == 3)
        try world.subscriptions.unsubscribe(2)
        #expect(try world.subscriptions.subscribe(world.lint) == 4)
        #expect(world.subscriptions.count == 3)
    }

    @Test func theNinthIsInvalid() throws {
        let world = try make()
        for _ in 0..<ControlProtocol.maxLogSubscriptions { _ = try world.subscriptions.subscribe(world.web) }
        expectError("invalid", "Too many logs are open on this connection.") {
            _ = try world.subscriptions.subscribe(world.web)
        }
        #expect(world.subscriptions.count == 8)
        // One that ends makes room again.
        try world.subscriptions.unsubscribe(3)
        #expect(try world.subscriptions.subscribe(world.web) == 9)
    }

    @Test func anUnknownJobIsNotFound() throws {
        let world = try make()
        expectError("not-found", "No such test.") {
            _ = try world.subscriptions.subscribe(JobRef(workspace: world.workspace, kind: .test, name: "nope"))
        }
        #expect(world.subscriptions.count == 0)
    }

    @Test func anUnknownIdIsNotFound() throws {
        let world = try make()
        let id = try world.subscriptions.subscribe(world.web)
        expectError("not-found", "No log subscription has that id.") {
            try world.subscriptions.unsubscribe(id + 1)
        }
        try world.subscriptions.unsubscribe(id)
        expectError("not-found", "No log subscription has that id.") {
            try world.subscriptions.unsubscribe(id)
        }
    }

    // MARK: - Messages

    @Test func theFirstRoundCarriesTheHistoryOfEverySubscriptionInIdOrder() throws {
        let world = try make()
        #expect(world.dispatcher.job(world.web)?.start() == true)
        output(world, "one\ntwo\n")
        let web = try world.subscriptions.subscribe(world.web)
        let unit = try world.subscriptions.subscribe(world.unit)

        #expect(world.subscriptions.nextMessages() == [
            LogChunk(subscription: web, first: 0, from: 0, lines: ["one", "two"]),
            LogChunk(subscription: unit, first: 0, from: 0, lines: []),
        ])
        // Up to date: nothing more.
        #expect(world.subscriptions.nextMessages().isEmpty)

        output(world, "three\n")
        #expect(world.subscriptions.nextMessages() == [
            LogChunk(subscription: web, first: 0, from: 2, lines: ["three"]),
        ])
    }

    @Test func aRoundHoldsAtMostOneMessagePerSubscriptionEachWithinTheLimit() throws {
        let world = try make()
        #expect(world.dispatcher.job(world.web)?.start() == true)
        let line = String(repeating: "\u{1}", count: 8192)   // six bytes each in JSON
        for _ in 0..<1000 { output(world, line + "\n") }
        let id = try world.subscriptions.subscribe(world.web)

        var client = LogLines()
        var rounds = 0
        while true {
            let round = world.subscriptions.nextMessages()
            if round.isEmpty { break }
            rounds += 1
            #expect(round.count == 1)
            for chunk in round {
                #expect(chunk.subscription == id)
                #expect(ControlCodec.text(for: .log(chunk)).utf8.count < ControlProtocol.maxLogMessageSize)
                client.apply(chunk)
            }
            guard rounds < 1000 else { Issue.record("never caught up"); break }
        }
        #expect(rounds > 1)
        let log = try #require(world.dispatcher.job(world.web)?.log)
        #expect(client.first == log.firstLineNumber && client.texts == log.lines)
    }

    @Test func changedIsCalledOnTheNextTurnOnceForManyAppends() async throws {
        let world = try make()
        #expect(world.dispatcher.job(world.web)?.start() == true)
        _ = try world.subscriptions.subscribe(world.web)
        _ = world.subscriptions.nextMessages()
        #expect(world.changed.count == 0)

        for number in 0..<100 { output(world, "\(number)\n") }
        // Told on a later turn, not inside the appends.
        #expect(world.changed.count == 0)
        await until("changed") { world.changed.count == 1 }

        // Only a round watches again: the next change after it is told once more.
        _ = world.subscriptions.nextMessages()
        output(world, "more\n")
        await until("changed again") { world.changed.count >= 2 }
        #expect(world.changed.count == 2)
    }

    @Test func theDefinitionRemovedWhileIdleIsGone() throws {
        let world = try make()
        let id = try world.subscriptions.subscribe(world.web)
        _ = world.subscriptions.nextMessages()
        let empty = WorkspaceConfig(name: nil, agents: [], terminals: [], processes: [:], tests: [:], checks: [:])
        world.store.processes.apply(empty, projectId: world.workspace, directory: world.folder)

        #expect(world.subscriptions.nextMessages() == [
            LogChunk(subscription: id, first: 0, from: 0, lines: [], gone: true),
        ])
        #expect(world.subscriptions.count == 0)
        #expect(world.subscriptions.nextMessages().isEmpty)
    }

    @Test func theWorkspaceRemovedIsGoneForEveryKind() throws {
        let world = try make()
        #expect(world.dispatcher.job(world.web)?.start() == true)
        output(world, "one\ntwo\n")
        let web = try world.subscriptions.subscribe(world.web)
        let unit = try world.subscriptions.subscribe(world.unit)
        let lint = try world.subscriptions.subscribe(world.lint)
        _ = world.subscriptions.nextMessages()
        world.store.remove(try #require(world.store.projects.first))

        // `first` and `from` are where the cursor is, and no line changes on the client.
        #expect(world.subscriptions.nextMessages() == [
            LogChunk(subscription: web, first: 0, from: 2, lines: [], gone: true),
            LogChunk(subscription: unit, first: 0, from: 0, lines: [], gone: true),
            LogChunk(subscription: lint, first: 0, from: 0, lines: [], gone: true),
        ])
        #expect(world.subscriptions.count == 0)
    }

    @Test func aRestartKeepsTheSubscription() throws {
        let world = try make()
        let process = try #require(world.dispatcher.job(world.web))
        #expect(process.start())
        output(world, "first run\n")
        let id = try world.subscriptions.subscribe(world.web)
        _ = world.subscriptions.nextMessages()

        process.restart()
        world.launcher.launches[0].onExit(143)
        #expect(world.launcher.launches.count == 2)
        output(world, "second run\n")

        let round = world.subscriptions.nextMessages()
        #expect(round.allSatisfy { !$0.gone })
        #expect(round.last?.subscription == id)
        #expect(round.last?.lines.last == "second run")
        #expect(world.subscriptions.count == 1)
    }

    @Test func aSubscriptionAfterOneWentGoneIsWatched() async throws {
        let world = try make()
        _ = try world.subscriptions.subscribe(world.web)
        _ = world.subscriptions.nextMessages()
        let empty = WorkspaceConfig(name: nil, agents: [], terminals: [], processes: [:], tests: [:], checks: [:])
        world.store.processes.apply(empty, projectId: world.workspace, directory: world.folder)
        #expect(world.subscriptions.nextMessages().map(\.gone) == [true])
        #expect(world.subscriptions.count == 0)

        // The definition comes back as a new process, which a new subscription watches.
        world.store.processes.apply(Self.config, projectId: world.workspace, directory: world.folder)
        let process = try #require(world.dispatcher.job(world.web))
        _ = try world.subscriptions.subscribe(world.web)
        _ = world.subscriptions.nextMessages()
        #expect(process.start())
        output(world, "new run\n")
        await until("changed for the new process") { world.changed.count >= 1 }
    }

    @Test func removeAllLeavesNothingAndNoCallToChanged() async throws {
        let world = try make()
        #expect(world.dispatcher.job(world.web)?.start() == true)
        _ = try world.subscriptions.subscribe(world.web)
        _ = world.subscriptions.nextMessages()
        output(world, "before\n")
        // The change has been seen, and its turn is on its way.
        world.subscriptions.removeAll()
        #expect(world.subscriptions.count == 0)
        #expect(world.subscriptions.nextMessages().isEmpty)

        // A second instance watching the same log is told: by then the first one's
        // turn, scheduled earlier, has run too, and it called nothing.
        let other = Counter()
        let second = LogSubscriptions(resolve: { world.dispatcher.job($0) }, changed: { other.count += 1 })
        _ = try second.subscribe(world.web)
        _ = second.nextMessages()
        output(world, "after\n")
        await until("the second instance told") { other.count == 1 }
        #expect(world.changed.count == 0)
    }
}
