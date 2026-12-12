import Darwin
import Foundation
import Observation
import os
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What a logging managed process costs the control channel's state: every chunk it
/// writes moves its row's `log_end`, so it changes the `jobs` part. Each session sends
/// such a change at most four times a second (`ControlSession.logEndInterval`), so the
/// part is encoded per chunk and sent far less often.
///
/// A measurement, not a test of the timings. In a sandbox of 12 workspaces, each with
/// two rows, git state, 3 processes, 4 tests and 2 checks, one process of the first
/// workspace writes, and the package's `WorkspaceStore` on a real `LocalControlServer`
/// (as the app's local section has it) is connected, once with 1 client and once
/// with 3. Three writers, each run once per client count:
///
/// - `steady-20`: 20 lines a second for 10 seconds, each line written on its own.
/// - `steady-200`: 200 lines a second for 10 seconds, the same.
/// - `flood`: 20 MB of 80 character lines (250,000) as fast as they come.
///
/// Each prints one line starting with `JOBSLOAD`:
///
/// - `lines`, `wall`: how many lines the writer's log took, and the time from its
///   start until its exit reached the main actor.
/// - `rounds`: how often the state source encoded (`ControlStateSource.encodeCount`).
/// - `encodes`: how often each part was encoded (for `jobs`, how often at least one
///   of its entries was, a part only put together again from the entries it had not
///   counted), `jobs-entries` how many workspace entries of the `jobs` part were
///   encoded, and `encode` the main actor time all of it took (`partEncodeCounts`,
///   `jobEntryEncodeCount`, `encodeTime`).
/// - `jobs-msgs`, `jobs-kb`: per client, how many `jobs` messages it received and
///   their bytes in all. The session sends a part only when its bytes differ from what
///   the client last had, so each message is one change of the client's `store.jobs`.
/// - `other-msgs`: per client, the state messages of every other part.
/// - `observed`: per client, how often an observer of `store.jobs` was told of a
///   change (told once per turn however many changes it had, as a view is).
/// - `main-busy`: the main thread's CPU time over the wall time, and `delay` how late
///   a main actor task that sleeps 5 ms wakes (median, p95, worst).
///
/// An `idle` line first gives `main-busy` and `delay` with nothing writing, an
/// `encode-cost` line the main actor time of one encode of each part and its size,
/// and a `frontend` line last gives the main actor time of what a section's body and its
/// job leaves do per `jobs` part for the 12 cards (`cardJobs`, the card's `CardConfig`, a
/// `liveJob` per process and test row), measured on the client's store.
///
/// The clients run in the test host beside the server, so with 3 clients their
/// decoding is in `main-busy` as well. No view is drawn: a test host shows no window.
///
/// **This does not run in the normal suite, by design.** It runs only when
/// `WIETTY_JOBS_LOAD_CHECK=1` is in the environment, and the one supported way to run
/// it is `scripts/jobs-load-check.sh`. Without the variable the suite is reported as
/// skipped.
@Suite(.enabled(if: JobsLoadCheck.isRequested), .serialized)
@MainActor
struct JobsLoadMeasurementTests {
    struct Writer {
        let name: String
        let command: String
    }

    /// Writes `rate` lines a second, `count` of them, each flushed on its own and timed
    /// against its start so the rate holds.
    private static func steady(rate: Int, seconds: Int) -> Writer {
        Writer(name: "steady-\(rate)", command: """
            perl -MTime::HiRes=time,sleep -e '$|=1; $t=time; for $i (1..\(rate * seconds)) \
            { print "line $i of a steadily logging process, with some text to make it realistic\\n"; \
            $d=$t+$i/\(rate)-time; sleep $d if $d>0 }'
            """)
    }

    static let writers = [
        steady(rate: 20, seconds: 10),
        steady(rate: 200, seconds: 10),
        Writer(name: "flood",
               command: "yes \(String(String(repeating: "abcdefghij", count: 8).prefix(79))) | head -c 20000000"),
    ]

    @Test func whatALoggingProcessCostsTheChannelsState() async throws {
        let world = try JobsLoadWorld(writers: Self.writers)
        defer { world.shutDown() }
        await world.fillGit()

        let idle = await MainActorProbe.measure(for: .seconds(3))
        print("JOBSLOAD idle \(idle)")

        for clients in [1, 3] {
            while world.clients.count < clients { world.addClient() }
            try await Self.until("every client connected and listing the writers", within: .seconds(20)) {
                world.clients.allSatisfy { client in
                    client.state == .connected
                        && client.jobs(of: world.writerWorkspace)?.processes.count == Self.writers.count
                }
            }
            try await Task.sleep(for: .seconds(1))
            for writer in Self.writers {
                print("JOBSLOAD \(writer.name) clients=\(clients) \(try await world.run(writer))")
                try await Task.sleep(for: .seconds(1))
            }
        }

        print("JOBSLOAD encode-cost \(world.encodeCost())")
        print("JOBSLOAD frontend \(world.frontendCost())")
    }

    static func until(_ what: String, within limit: Duration,
                      _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { throw JobsLoadError.neverCame(what) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

enum JobsLoadCheck {
    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["WIETTY_JOBS_LOAD_CHECK"] == "1"
    }
}

private enum JobsLoadError: Error {
    case neverCame(String)
}

/// The main thread's CPU time beside the wall time, and the scheduling delay of a
/// main actor task that sleeps 5 ms at a time, over one stretch.
@MainActor
private final class MainActorProbe {
    private static let tick: Duration = .milliseconds(5)
    /// The main thread, since the probe is made on the main actor.
    private let thread = pthread_mach_thread_np(pthread_self())
    private var delays: [Duration] = []
    private var task: Task<Void, Never>?
    private var startedCPU = 0.0
    private var startedWall = ContinuousClock.now

    static func measure(for duration: Duration) async -> String {
        let probe = MainActorProbe()
        probe.start()
        try? await Task.sleep(for: duration)
        return probe.stop()
    }

    func start() {
        startedCPU = cpuSeconds()
        startedWall = .now
        // Ends with the probe too, so a run that throws before `stop()` leaves no task behind.
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let before = ContinuousClock.now
                try? await Task.sleep(for: Self.tick)
                let late = ContinuousClock.now - before - Self.tick
                guard let self else { return }
                self.delays.append(max(late, .zero))
            }
        }
    }

    func stop() -> String {
        task?.cancel()
        let wall = (ContinuousClock.now - startedWall) / .seconds(1)
        let busy = (cpuSeconds() - startedCPU) / wall * 100
        let sorted = delays.sorted()
        func ms(_ quantile: Double) -> String {
            guard !sorted.isEmpty else { return "-" }
            let rank = Int((quantile * Double(sorted.count)).rounded(.up))
            return String(format: "%.1f", sorted[min(max(rank - 1, 0), sorted.count - 1)] / .milliseconds(1))
        }
        return String(format: "main-busy=%.0f%% ", busy)
            + "delay-ms median=\(ms(0.5)) p95=\(ms(0.95)) worst=\(ms(1)) samples=\(sorted.count)"
    }

    /// User and system time of the main thread, in seconds.
    private func cpuSeconds() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size
                                           / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1e6
            + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1e6
    }
}

/// What a workspace of the load world declares: the agent `agent`, the terminal `shell`, and
/// the processes, tests and checks it runs. The first workspace's processes are the writers.
enum JobsLoadSandbox {
    static func config(index: Int, writers: [(name: String, command: String)]) -> WorkspaceConfig {
        let processes: [String: ProcessConfig]
        if index == 0 {
            processes = Dictionary(uniqueKeysWithValues: writers.map {
                ($0.name, ProcessConfig(command: $0.command, kind: .shortRunning))
            })
        } else {
            processes = ["web": ProcessConfig(command: "npm run dev"),
                         "worker": ProcessConfig(command: "php artisan queue:work"),
                         "build": ProcessConfig(command: "npm run build", kind: .shortRunning)]
        }
        return WorkspaceConfig(
            name: nil, agents: [WorkspaceConfig.Agent(slot: "agent", type: "claude")], terminals: ["shell"],
            processes: processes,
            tests: ["unit": TestConfig(command: "vendor/bin/phpunit"),
                    "feature": TestConfig(command: "vendor/bin/phpunit --testsuite feature"),
                    "lint": TestConfig(command: "npm run lint"),
                    "types": TestConfig(command: "npm run typecheck")],
            checks: ["migrations": CheckConfig(command: "php artisan migrate:status",
                                               message: "Run the migrations"),
                     "composer": CheckConfig(command: "composer validate",
                                             message: "Run composer install", watch: "composer.lock")])
    }
}

/// The sandbox: 12 workspaces in the test's scratch folder, each with an agent row
/// and a terminal row, git state, 3 processes, 4 tests and 2 checks. The processes
/// of the first are the writers, launched by a real `PTYProcessLauncher`; every other
/// job is defined and never run. A `LocalControlServer` on a socket of its own.
@MainActor
private final class JobsLoadWorld {
    static let workspaceCount = 12

    let store: ProjectStore
    let source: ControlStateSource
    let server: LocalControlServer
    let path: String
    let writerWorkspace: UUID
    private(set) var clients: [WorkspaceStore] = []
    private var tallies: [StateTally] = []
    private var observers: [JobsObserver] = []
    private let git = FakeGitInfoProvider()
    private let suite = "test.\(UUID().uuidString)"

    init(writers: [JobsLoadMeasurementTests.Writer]) throws {
        let root = TestScratch.root.appendingPathComponent(UUID().uuidString)
        store = ProjectStore(defaults: UserDefaults(suiteName: suite)!,
                             service: FakeTerminalService(), gitProvider: git,
                             processSupervisor: ProcessSupervisor(launcher: PTYProcessLauncher(spawnsFromTestHost: true)),
                             testSupervisor: TestSupervisor(launcher: FakeProcessLauncher()),
                             checkSupervisor: CheckSupervisor(launcher: FakeProcessLauncher()))
        var first: UUID?
        for index in 0..<Self.workspaceCount {
            let folder = root.appendingPathComponent("workspace-\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // The file is written first and approved after, the way a workspace that has one
            // arrives: the agent row, the terminal row and every job come out of the file.
            _ = try ConfigFile.write(JobsLoadSandbox.config(index: index, writers: writers.map { ($0.name, $0.command) }),
                                     in: folder)
            let project = try store.addProject(url: folder)
            first = first ?? project.id
            try store.approveConfig(commands: store.pendingConfigApprovals[project.id] ?? [], for: project.id)
            git.results[folder.standardizedFileURL.path] = GitInfo(
                branch: "feature/issue-\(100 + index)-a-realistic-branch-name", behind: 1, ahead: 3,
                hasUpstream: true, issueNumber: 100 + index, prNumber: 200 + index,
                issueURL: URL(string: "https://github.com/example/repo/issues/\(100 + index)"),
                prURL: URL(string: "https://github.com/example/repo/pull/\(200 + index)"))
        }
        writerWorkspace = first!
        source = ControlStateSource(store: store)
        path = NSTemporaryDirectory() + "jlm-\(UUID().uuidString.prefix(8)).sock"
        server = LocalControlServer(path: path, source: source,
                                    dispatcher: ControlDispatcher(store: store),
                                    events: ControlEventHub(store: store))
        try server.start()
    }

    func fillGit() async {
        await store.refreshAllGitInfo()
    }

    func addClient() {
        let path = self.path
        let tally = StateTally()
        let client = WorkspaceStore(makeLink: { StateMeasuringLink(path: path, tally: tally) },
                                    requestTimeout: .seconds(10), retryDelay: .milliseconds(50))
        clients.append(client)
        tallies.append(tally)
        observers.append(JobsObserver(client))
        client.start()
    }

    /// Runs one writer to its end through the first client and says what it cost.
    func run(_ writer: JobsLoadMeasurementTests.Writer) async throws -> String {
        let process = try #require(store.processes.process(projectId: writerWorkspace, name: writer.name))
        let job = JobRef(workspace: writerWorkspace, kind: .process, name: writer.name)
        let rounds = source.encodeCount
        let encodes = source.partEncodeCounts
        let entries = source.jobEntryEncodeCount
        let encodeTime = source.encodeTime
        let tallied = tallies.map(\.snapshot)
        let observed = observers.map(\.count)
        let lines = process.log.end
        let probe = MainActorProbe()
        probe.start()
        let start = ContinuousClock.now
        try await clients[0].startJob(job)
        try await JobsLoadMeasurementTests.until("the writer finishing", within: .seconds(300)) {
            process.state != .running && process.state != .starting
        }
        let wall = (ContinuousClock.now - start) / .seconds(1)
        // What the last chunks set off reaches the clients.
        try await Task.sleep(for: .milliseconds(300))
        let main = probe.stop()
        #expect(process.state == .finished, "the writer \(writer.name) ended \(process.state)")

        let parts = [ControlPart.agents, ControlPart.config, ControlPart.groups, ControlPart.jobs, ControlPart.notices,
                     ControlPart.settings, ControlPart.workspaces]
        let encodeList = parts.map { "\($0):\((source.partEncodeCounts[$0] ?? 0) - (encodes[$0] ?? 0))" }
        let now = tallies.map(\.snapshot)
        let jobsMessages = zip(now, tallied).map { "\($0.jobs - $1.jobs)" }
        let jobsKB = zip(now, tallied).map { String(format: "%.0f", Double($0.jobsBytes - $1.jobsBytes) / 1024) }
        let other = zip(now, tallied).map { "\($0.other - $1.other)" }
        let observedNow = zip(observers.map(\.count), observed).map { "\($0 - $1)" }
        return String(format: "lines=%d wall=%.1fs rounds=%d ", process.log.end - lines, wall,
                      source.encodeCount - rounds)
            + "encodes=\(encodeList.joined(separator: ",")) jobs-entries=\(source.jobEntryEncodeCount - entries) "
            + String(format: "encode=%.0fms ", (source.encodeTime - encodeTime) / .milliseconds(1))
            + "jobs-msgs=\(jobsMessages.joined(separator: "/")) jobs-kb=\(jobsKB.joined(separator: "/")) "
            + "other-msgs=\(other.joined(separator: "/")) observed=\(observedNow.joined(separator: "/")) "
            + main
    }

    /// The main actor time of encoding each part once, as the state source encodes it
    /// (the encoder, then `ControlJSON`), and its size.
    func encodeCost() -> String {
        let iterations = 200
        func cost<Value: Encodable>(_ name: String, _ make: () -> Value) -> String {
            var bytes = 0
            let start = ContinuousClock.now
            for _ in 0..<iterations { bytes = (try? ControlJSON.encode(make()))?.count ?? 0 }
            let micros = (ContinuousClock.now - start) / .microseconds(1) / Double(iterations)
            return String(format: "%@=%.0fus/%dB", name, micros, bytes)
        }
        return [cost(ControlPart.agents) { ControlStateEncoder.agents(from: store) },
                cost(ControlPart.config) { ControlStateEncoder.config(from: store) },
                cost(ControlPart.groups) { ControlStateEncoder.groups(from: store) },
                cost(ControlPart.jobs) { ControlStateEncoder.jobs(from: store) },
                cost(ControlPart.notices) { ControlStateEncoder.notices(from: store) },
                cost(ControlPart.settings) { ControlStateEncoder.settings(from: store) },
                cost(ControlPart.workspaces) { ControlStateEncoder.workspaces(from: store) }]
            .joined(separator: " ")
    }

    /// The main actor time of what a local section's body and its leaves do with one
    /// `jobs` part, measured on the first client's store: per card the card's jobs and
    /// actions and its `CardConfig`, and per process and test row a `liveJob`.
    func frontendCost() -> String {
        let client = clients[0]
        let actions = SectionActions.everything()
        let iterations = 200
        var sink = 0
        func time(_ body: () -> Void) -> Double {
            let start = ContinuousClock.now
            for _ in 0..<iterations { body() }
            return (ContinuousClock.now - start) / .microseconds(1) / Double(iterations)
        }
        let ids = client.workspaces.map(\.id)
        let cards = time {
            for id in ids { sink &+= WorkspaceSectionView.cardJobs(of: client, workspace: id, actions: actions)
                .jobs?.processes.count ?? 0 }
        }
        let config = time {
            for id in ids where CardConfig.make(client.config(of: id))?.sync == true { sink &+= 1 }
        }
        let leaves = time {
            for id in ids {
                let live = WorkspaceSectionView.liveJob(in: client, workspace: id)
                guard let entry = client.jobs(of: id) else { continue }
                for row in entry.processes { sink &+= live(.process, row).logEnd }
                for row in entry.tests { sink &+= live(.test, row).logEnd }
            }
        }
        return String(format: "cards=%d card-jobs=%.1fus card-config=%.1fus leaves=%.1fus per-part=%.1fus (sink %d)",
                      ids.count, cards, config, leaves, cards + config + leaves, sink % 10)
    }

    func shutDown() {
        clients.forEach { $0.stop() }
        for process in store.processes.processes(for: writerWorkspace) where process.state == .running {
            process.kill()
        }
        server.stop()
        UserDefaults().removePersistentDomain(forName: suite)
    }
}

/// Counts how often an observer of `store.jobs` is told of a change: once per turn,
/// however many changes the turn had, as a view's body is invalidated.
@MainActor
private final class JobsObserver {
    private(set) var count = 0
    private let store: WorkspaceStore

    init(_ store: WorkspaceStore) {
        self.store = store
        watch()
    }

    private func watch() {
        withObservationTracking {
            _ = store.jobs
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.count += 1
                self?.watch()
            }
        }
    }
}

/// The state messages one client received: the `jobs` ones and their bytes, and those
/// of every other part.
private final class StateTally: Sendable {
    struct Snapshot {
        var jobs = 0
        var jobsBytes = 0
        var other = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    var snapshot: Snapshot { state.withLock { $0 } }

    func note(part: String, bytes: Int) {
        state.withLock { tally in
            if part == ControlPart.jobs {
                tally.jobs += 1
                tally.jobsBytes += bytes
            } else {
                tally.other += 1
            }
        }
    }
}

/// `LocalControlLink`, with every state message it hands on counted.
private final class StateMeasuringLink: ControlLink, Sendable {
    let events: AsyncStream<ControlLinkEvent>
    private let inner: LocalControlLink

    init(path: String, tally: StateTally) {
        let inner = LocalControlLink(path: path)
        self.inner = inner
        let (stream, continuation) = AsyncStream.makeStream(of: ControlLinkEvent.self)
        events = stream
        let source = inner.events
        Task.detached {
            for await event in source {
                if case .message(.state(let part, let value)) = event { tally.note(part: part, bytes: value.count) }
                continuation.yield(event)
            }
            continuation.finish()
        }
    }

    func start() { inner.start() }
    func send(_ message: ControlMessage) { inner.send(message) }
    func stop() { inner.stop() }
}
