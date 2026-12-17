import Foundation
import os
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What a busy managed process's log costs a terminal's keystroke echo, with and
/// without a client of the control channel subscribed to that log (spec section 10).
///
/// A measurement, not a test of the timings. It prints three lines starting with
/// `LOGSTREAM`, each the echo of one keystroke on a quiet terminal as
/// `StreamBaselineTests` measures it, through that suite's own `measureEcho()`:
///
/// - `quiet`: no managed process writing.
/// - `output`: a managed process writing 100 MB through a real `PTYProcessLauncher`,
///   nobody subscribed to its log.
/// - `subscribed`: the same, with a client of a real `LocalControlServer` subscribed
///   to that log and reading it. This line also gives how many `log` messages the
///   client received and the largest one in bytes.
///
/// Every line says how long the echo took (`echo`). One run of the writer takes less
/// time than the echo, so in `output` and `subscribed` it is started again each time
/// it finishes until the echo is done. Those two lines also say how many runs there
/// were (`runs`), the mean time of a run until its exit reached the main actor, which
/// is after the log took its last chunk (`run`), and the share of the echo's time a
/// run was going (`beside`).
///
/// The client (the package's `WorkspaceStore` on `LocalControlLink`, as the app's
/// local section has it) is connected in all three, so it is sent the `jobs` part
/// throughout and the subscription is the only thing `subscribed` adds to `output`.
///
/// It fails when the largest `log` message is over `ControlProtocol.maxLogMessageSize`,
/// when the lines the client holds once the writer has exited and the client has
/// caught up differ from the buffer's (each line's number as well as its text), and
/// when `beside` is under `minimumBeside` in `output` or `subscribed`, because then
/// part of the echo was measured beside no output and the comparison says little.
/// Never on the timings: `subscribed` more than
/// 20 % worse than `output` at the median is a stop of spec section 12, for a person
/// to read off the numbers.
///
/// **This does not run in the normal suite, by design**, for the reasons
/// `StreamBaselineTests` gives. It runs only when `WIETTY_LOG_STREAM_CHECK=1` is in
/// the environment, and the one supported way to run it is
/// `scripts/log-stream-check.sh`. Without the variable the suite is reported as
/// skipped.
@Suite(.enabled(if: LogStreamCheck.isRequested), .serialized)
@MainActor
struct LogStreamMeasurementTests {
    /// 100,000,000 bytes of 80 character lines (79 and a newline), so 1,250,000
    /// lines, as `StreamBaselineTests.throughputLines` writes them.
    private static let writerCommand =
        "yes \(String(String(repeating: "abcdefghij", count: 8).prefix(79))) | head -c 100000000"
    private static let processName = "flood"
    /// Only ends a run in which the writer never finishes.
    private static let writerLimit: Duration = .seconds(900)
    /// The least share of the echo, in percent, during which a run of the writer has
    /// to be going for a phase to count.
    private static let minimumBeside = 90

    @Test func echoBesideABusyLogWithAndWithoutASubscriber() async throws {
        let world = try LogStreamWorld(command: Self.writerCommand, name: Self.processName)
        defer { world.shutDown() }
        let job = JobRef(workspace: world.workspace, kind: .process, name: Self.processName)
        let process = try #require(world.store.processes.process(projectId: world.workspace,
                                                                 name: Self.processName))
        let client = world.makeClient()
        defer { client.stop() }
        try await Self.until("the client connected and listing the process", within: .seconds(10)) {
            client.state == .connected
                && client.jobs(of: world.workspace)?.processes.contains { $0.name == Self.processName } == true
        }

        // quiet
        let quietStart = ContinuousClock.now
        let quiet = try await StreamBaselineTests().measureEcho()
        let quietSeconds = (ContinuousClock.now - quietStart) / .seconds(1)
        print("LOGSTREAM quiet \(Self.summary(quiet)) \(String(format: "echo=%.1fs", quietSeconds))")

        // output: nobody subscribed.
        let output = try await Self.echoWhileWriting(process: process, job: job, client: client)
        print("LOGSTREAM output \(Self.summary(output.samples)) \(output.writer)")
        #expect(world.tally.count == 0, "a log message reached a client that never subscribed")
        #expect(output.beside >= Self.minimumBeside,
                "output: a run of the writer went beside only \(output.beside)% of the echo")

        // subscribed: the same, with the client following the log.
        try await client.clearLog(of: job)
        let feed = client.log(of: job)
        feed.start()
        defer { feed.stop() }
        try await Self.until("the subscription's first log message", within: .seconds(10)) {
            !feed.loading && world.tally.count > 0
        }
        let subscribed = try await Self.echoWhileWriting(process: process, job: job, client: client)

        // Caught up: once the writer has exited, the client's lines become the buffer's.
        // A wait for that condition on what the client received, which only a defect
        // keeps from coming.
        let caughtUp = await Self.wait(within: .seconds(60)) {
            feed.lines.map(\.id) == Self.numbers(of: process.log)
                && feed.lines.map(\.text) == process.log.lines
        }
        let tally = world.tally.snapshot
        print("""
            LOGSTREAM subscribed \(Self.summary(subscribed.samples)) \(subscribed.writer) \
            log-messages=\(tally.count) largest=\(tally.largest)
            """)

        #expect(subscribed.beside >= Self.minimumBeside,
                "subscribed: a run of the writer went beside only \(subscribed.beside)% of the echo")
        #expect(tally.largest <= ControlProtocol.maxLogMessageSize,
                "a log message of \(tally.largest) bytes, over \(ControlProtocol.maxLogMessageSize)")
        #expect(tally.sizeMismatches == 0,
                "\(tally.sizeMismatches) log messages measured differently from their encoding")
        #expect(caughtUp, """
            the client's final lines differ from the buffer's: the client holds \(feed.lines.count) \
            from \(feed.lines.first?.id ?? -1), the buffer \(process.log.lines.count) from \
            \(process.log.firstLineNumber), first difference at index \
            \(Self.firstDifference(feed.lines.map(\.text), process.log.lines).map(String.init) ?? "none") \
            in the texts and \
            \(Self.firstDifference(feed.lines.map(\.id), Self.numbers(of: process.log)).map(String.init) ?? "none") \
            in the numbers
            """)
    }

    // MARK: The phases

    /// Measures the echo beside a writer that writes 100 MB, started again through the
    /// client each time it finishes while the echo goes on, so the whole echo is
    /// measured beside output and not half of it beside a writer that is done. Each run
    /// is checked: it finishes, and it wrote its 1,250,000 lines.
    ///
    /// A run ends when its exit reaches the main actor, which is after every chunk the
    /// child wrote (`PTYProcessLauncher`), so until then the log is still taking output,
    /// whether or not the child is still running. Says how many runs there were, how
    /// long the echo took, the mean time of a run from its start to that exit, and the
    /// share of the echo's time a run was going (`beside`): the rest is the gaps between
    /// one run's exit and the next one's start.
    private static func echoWhileWriting(process: ManagedProcess, job: JobRef,
                                         client: WorkspaceStore) async throws
        -> (samples: [UInt64], writer: String, beside: Int) {
        let echoing = Flag()
        let firstOutput = process.log.end
        let writer = Task { @MainActor () throws -> [Range<ContinuousClock.Instant>] in
            var runs: [Range<ContinuousClock.Instant>] = []
            repeat {
                let before = process.log.end
                let start = ContinuousClock.now
                try await client.startJob(job)
                try await until("a run of the writer finishing", within: writerLimit) {
                    process.state != .running && process.state != .starting
                }
                runs.append(start..<ContinuousClock.now)
                #expect(process.state == .finished, "a run of the writer ended \(process.state)")
                // The login shell may print a line of its own; the writer's are 1,250,000.
                #expect(process.log.end - before >= 1_250_000,
                        "a run of the writer wrote \(process.log.end - before) lines, not 1,250,000")
            } while echoing.value
            return runs
        }
        let samples: [UInt64]
        let echoStart: ContinuousClock.Instant
        do {
            try await until("the writer's first output", within: .seconds(30)) { process.log.end > firstOutput }
            echoStart = ContinuousClock.now
            samples = try await StreamBaselineTests().measureEcho()
        } catch {
            echoing.value = false
            _ = try? await writer.value
            throw error
        }
        let echoEnd = ContinuousClock.now
        echoing.value = false
        let runs = try await writer.value
        let echoSeconds = (echoEnd - echoStart) / .seconds(1)
        let runSeconds = runs.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) / .seconds(1) } / Double(runs.count)
        let beside = runs.reduce(0) { total, run in
            total + max(0, (min(run.upperBound, echoEnd) - max(run.lowerBound, echoStart)) / .seconds(1))
        } / echoSeconds
        let besidePercent = Int((beside * 100).rounded())
        return (samples, String(format: "echo=%.1fs runs=%d run=%.1fs beside=%d%%",
                                echoSeconds, runs.count, runSeconds, besidePercent), besidePercent)
    }

    // MARK: Helpers

    /// Waits for a condition on the main actor, polled as `controlUntil` polls, and
    /// throws when it never comes.
    private static func until(_ what: String, within limit: Duration,
                              _ condition: @MainActor () -> Bool) async throws {
        guard await wait(within: limit, condition) else { throw LogStreamError.neverCame(what) }
    }

    private static func wait(within limit: Duration, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    /// The number of every line the buffer holds: contiguous, from its first.
    private static func numbers(of log: ProcessLogBuffer) -> [Int] {
        Array(log.firstLineNumber..<(log.firstLineNumber + log.lines.count))
    }

    private static func firstDifference<T: Equatable>(_ left: [T], _ right: [T]) -> Int? {
        if let index = zip(left, right).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset {
            return index
        }
        return left.count == right.count ? nil : min(left.count, right.count)
    }

    /// Nearest rank, as `StreamBaselineTests` reports it, with the worst sample added.
    private static func summary(_ samples: [UInt64]) -> String {
        let sorted = samples.sorted()
        func ms(_ quantile: Double) -> String {
            let rank = Int((quantile * Double(sorted.count)).rounded(.up))
            let index = min(max(rank - 1, 0), sorted.count - 1)
            return String(format: "%.3f", Double(sorted[index]) / 1e6)
        }
        return "median=\(ms(0.5)) p95=\(ms(0.95)) worst=\(ms(1))"
    }
}

enum LogStreamCheck {
    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["WIETTY_LOG_STREAM_CHECK"] == "1"
    }
}

/// Whether the echo is still being measured, read by the writer between its runs.
@MainActor
private final class Flag {
    var value = true
}

private enum LogStreamError: Error {
    case neverCame(String)
}

/// A store with one workspace in the test's sandbox whose one process definition is
/// the writer, launched by a real `PTYProcessLauncher`, and a `LocalControlServer` on
/// a socket of its own. As `ControlServerFixture`, but with a launcher that spawns.
@MainActor
private final class LogStreamWorld {
    let store: ProjectStore
    let workspace: UUID
    let server: LocalControlServer
    let path: String
    let tally = LogTally()
    private let suite = "test.\(UUID().uuidString)"
    private var clients: [WorkspaceStore] = []

    init(command: String, name: String) throws {
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        store = ProjectStore(defaults: UserDefaults(suiteName: suite)!,
                             service: FakeTerminalService(), gitProvider: FakeGitInfoProvider(),
                             processSupervisor: ProcessSupervisor(launcher: launcher),
                             testSupervisor: TestSupervisor(launcher: FakeProcessLauncher()),
                             checkSupervisor: CheckSupervisor(launcher: FakeProcessLauncher()))
        let project = try store.addProject(url: folder)
        workspace = project.id
        let config = WorkspaceConfig(name: nil, agents: [], terminals: [],
                                     processes: [name: ProcessConfig(command: command, kind: .shortRunning)],
                                     tests: [:], checks: [:])
        store.processes.apply(config, projectId: project.id, directory: project.url)
        path = NSTemporaryDirectory() + "lsm-\(UUID().uuidString.prefix(8)).sock"
        server = LocalControlServer(path: path, source: ControlStateSource(store: store),
                                    dispatcher: ControlDispatcher(store: store),
                                    events: ControlEventHub(store: store))
        try server.start()
    }

    /// A started client, as the app's local section makes it, whose link counts and
    /// measures every `log` message on its way to the store.
    func makeClient() -> WorkspaceStore {
        let path = self.path
        let tally = self.tally
        let client = WorkspaceStore(makeLink: { MeasuringLink(path: path, tally: tally) },
                                    requestTimeout: .seconds(10), retryDelay: .milliseconds(50))
        clients.append(client)
        client.start()
        return client
    }

    func shutDown() {
        clients.forEach { $0.stop() }
        if let process = store.processes.process(projectId: workspace, name: "flood"), process.state == .running {
            process.kill()
        }
        server.stop()
        UserDefaults().removePersistentDomain(forName: suite)
    }
}

/// How many `log` messages the client received and the largest one's JSON in bytes.
private final class LogTally: Sendable {
    struct Snapshot {
        var count = 0
        var largest = 0
        /// Messages whose size worked out from their lines differed from their encoding.
        var sizeMismatches = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    var count: Int { state.withLock { $0.count } }
    var snapshot: Snapshot { state.withLock { $0 } }

    /// The size is worked out from the lines with `ControlCodec.jsonStringSize`, which
    /// builds no string, as `ControlCodec` writes the message. A message that would be
    /// the largest yet is encoded as well, and its encoding is what counts.
    func note(_ chunk: LogChunk) {
        let head = #"{"type":"log","subscription":\#(chunk.subscription),"first":\#(chunk.first),"from":\#(chunk.from),"lines":["#
        let gone = chunk.gone ? #","gone":true"# : ""
        let strings = chunk.lines.reduce(0) { $0 + ControlCodec.jsonStringSize($1) }
        let worked = head.utf8.count + strings + max(chunk.lines.count - 1, 0) + 1 + gone.utf8.count + 1
        let largest = state.withLock { $0.largest }
        let size = worked >= largest ? ControlCodec.text(for: .log(chunk)).utf8.count : worked
        let mismatch = size != worked
        state.withLock { tally in
            tally.count += 1
            tally.largest = max(tally.largest, size)
            if mismatch { tally.sizeMismatches += 1 }
        }
    }
}

/// `LocalControlLink`, with every `log` message it hands on counted and measured.
private final class MeasuringLink: ControlLink, Sendable {
    let events: AsyncStream<ControlLinkEvent>
    private let inner: LocalControlLink

    init(path: String, tally: LogTally) {
        let inner = LocalControlLink(path: path)
        self.inner = inner
        let (stream, continuation) = AsyncStream.makeStream(of: ControlLinkEvent.self)
        events = stream
        let source = inner.events
        Task.detached {
            for await event in source {
                if case .message(.log(let chunk)) = event { tally.note(chunk) }
                continuation.yield(event)
            }
            continuation.finish()
        }
    }

    func start() { inner.start() }
    func send(_ message: ControlMessage) { inner.send(message) }
    func stop() { inner.stop() }
}
