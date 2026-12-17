import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The older tests here wait for the output they assert on, not only for the exit,
/// from when `PTYProcessLauncher` hopped output and exit to the main actor from two
/// threads with no order between them and the exit routinely landed first. The
/// launcher now delivers the output ahead of the exit, which
/// `everyOutputArrivesBeforeTheExit` pins.
@MainActor
@Suite struct PTYProcessLauncherTests {
    let dir = URL(fileURLWithPath: "/tmp")

    @Test func capturesOutputAndZeroExit() async throws {
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        var output = ""
        var exit: Int32?
        _ = try launcher.launch(
            command: "printf 'hello\\n'", directory: dir, environment: [:],
            onOutput: { output += $0 },
            onExit: { exit = $0 }
        )
        try await waitUntil { exit != nil && output.contains("hello") }
        #expect(exit == 0)
        #expect(output.contains("hello"))
    }

    @Test func reportsNonZeroExit() async throws {
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        var exit: Int32?
        _ = try launcher.launch(
            command: "exit 3", directory: dir, environment: [:],
            onOutput: { _ in },
            onExit: { exit = $0 }
        )
        try await waitUntil { exit != nil }
        #expect(exit == 3)
    }

    @Test func reportsTTYToChild() async throws {
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        var output = ""
        var exit: Int32?
        _ = try launcher.launch(
            command: "test -t 1 && echo istty || echo notty", directory: dir, environment: [:],
            onOutput: { output += $0 },
            onExit: { exit = $0 }
        )
        try await waitUntil { exit != nil && output.contains("istty") }
        #expect(output.contains("istty"))
    }

    /// End to end through the real shell: a binary that exists only in a folder
    /// the prelude adds to PATH is found, which is the case `env` cannot express.
    @Test func shellInitPutsABinaryOnThePathForTheCommand() async throws {
        let bin = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let tool = bin.appendingPathComponent("only-here")
        try "#!/bin/sh\necho found-it\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let process = ManagedProcess(
            name: "p",
            config: ProcessConfig(
                command: "only-here", kind: .shortRunning,
                shellInit: ["export PATH=\(bin.path):$PATH"]
            ),
            directory: dir,
            launcher: PTYProcessLauncher(spawnsFromTestHost: true)
        )
        process.start()
        try await waitUntil {
            process.state != .running && process.log.lines.contains { $0.contains("found-it") }
        }
        #expect(process.state == .finished)
        #expect(process.log.lines.contains { $0.contains("found-it") })
    }

    /// Without the prelude the same binary is not on PATH, which is what makes
    /// the test above prove the prelude did the work.
    @Test func withoutShellInitTheSameBinaryIsNotFound() async throws {
        let bin = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let tool = bin.appendingPathComponent("only-here-too")
        try "#!/bin/sh\necho found-it\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let process = ManagedProcess(
            name: "p",
            config: ProcessConfig(command: "only-here-too", kind: .shortRunning),
            directory: dir,
            launcher: PTYProcessLauncher(spawnsFromTestHost: true)
        )
        process.start()
        try await waitUntil { process.state != .running }
        #expect(process.state != .finished)
    }

    /// The default launcher refuses to spawn from a test host, which is what keeps
    /// `ProjectStore`'s default supervisors inert in the suite. A workspace config
    /// carrying `auto_start` was once applied straight through to a real login shell
    /// with the developer's own `HOME`, and the fixture command was `rm -rf ~`.
    @Test func theDefaultLauncherRefusesToSpawnFromATestHost() {
        #expect(PTYProcessLauncher.isRunningInTestHost)
        #expect(throws: ProcessLaunchError.spawnRefusedInTestHost) {
            _ = try PTYProcessLauncher().launch(
                command: "echo this must never run", directory: dir, environment: [:],
                onOutput: { _ in }, onExit: { _ in }
            )
        }
    }

    /// And a store built the way most of the suite builds one launches nothing, even
    /// though its supervisors hold the real launcher by default.
    ///
    /// The assertions are all synchronous, and deliberately so. Checking that the
    /// command's side effect never happened cannot fail: `posix_spawn` returns as
    /// soon as the child exists, and the child still has to load a login shell
    /// before it runs anything, so the side effect is always absent this early
    /// whether or not the guard is there. What separates the two is the state the
    /// refusal leaves behind: `launchMain` marks the process `.failed(-1)` the
    /// moment `launch` throws, and a spawn that went through would leave it
    /// `.running` instead.
    @Test func aDefaultStoreLaunchesNothingFromAnAutoStartConfig() throws {
        let workspace = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let marker = workspace.appendingPathComponent("spawned")
        _ = try ConfigFile.write(
            WorkspaceConfig(
                name: nil, agents: [], terminals: [],
                processes: ["boot": ProcessConfig(command: "touch \(marker.path)", autoStart: true)]
            ),
            in: workspace
        )

        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService())
        try store.addProject(url: workspace)
        try store.approveAllPending()

        // Without these the test would also pass if the file stopped being
        // detected or approving became a no-op, which is to say if nothing ever
        // reached the launcher in the first place.
        let project = try #require(store.projects.first)
        #expect(project.configProcesses?["boot"]?.autoStart == true)
        let process = try #require(store.processes.process(projectId: project.id, name: "boot"))

        #expect(process.state == .failed(-1))

        // The control for the assertion above: the same config through a launcher
        // that does hand back a handle leaves the process `.running` at exactly
        // this point, so `.failed(-1)` is reading the refusal and not something
        // every auto-started process would show.
        let permissive = ProjectStore(
            defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
            service: FakeTerminalService(),
            processSupervisor: ProcessSupervisor(launcher: FakeProcessLauncher())
        )
        try permissive.addProject(url: workspace)
        try permissive.approveAllPending()
        let permissiveProject = try #require(permissive.projects.first)
        let permissiveProcess = try #require(
            permissive.processes.process(projectId: permissiveProject.id, name: "boot")
        )
        #expect(permissiveProcess.state == .running)
    }

    // MARK: Output before exit

    /// Launches every command at once and returns, per launch, what `onOutput` had
    /// delivered at the moment `onExit` was called, without the PTY's carriage
    /// returns.
    private func outputsAtExit(_ commands: [String]) async throws -> [String] {
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        var outputs = Array(repeating: "", count: commands.count)
        var atExit = Array(repeating: "", count: commands.count)
        var pending = commands.count
        var done: CheckedContinuation<Void, Never>?
        for index in commands.indices {
            _ = try launcher.launch(
                command: commands[index], directory: dir, environment: [:],
                onOutput: { outputs[index] += $0 },
                onExit: { _ in
                    // A chunk can end between the `\r` and the `\n` of a line, so the
                    // carriage returns are dropped scalar by scalar.
                    atExit[index] = String(String.UnicodeScalarView(
                        outputs[index].unicodeScalars.filter { $0 != "\r" }))
                    pending -= 1
                    if pending == 0 { done?.resume(); done = nil }
                }
            )
        }
        if pending > 0 { await withCheckedContinuation { done = $0 } }
        return atExit
    }

    /// A command that prints and exits at once has all of its output delivered before
    /// its exit is reported, so a result built when a run ends holds the whole output.
    /// Launched in concurrent batches, many times over: before the fix, output hopped
    /// to the main actor from the read source and the exit from the `waitpid` thread
    /// with no order between them, and the exit regularly came first.
    @Test func everyOutputArrivesBeforeTheExit() async throws {
        let lines = (1...300).map { "line \($0)\n" }.joined()
        let many = "i=1; while [ $i -le 300 ]; do echo \"line $i\"; i=$((i+1)); done"
        let single = "printf 'no newline at the end'"
        var misses = 0
        var runs = 0
        for _ in 0..<5 {
            let commands = Array(repeating: [many, single], count: 8).flatMap { $0 }
            let outputs = try await outputsAtExit(commands)
            for (command, output) in zip(commands, outputs) {
                runs += 1
                let expected = command == many ? lines : "no newline at the end"
                if !output.hasSuffix(expected) { misses += 1 }
            }
        }
        #expect(misses == 0, "\(misses) of \(runs) exits came before their output")
    }

    /// The exit is reported without waiting for the pty's end of file: a grandchild
    /// that keeps the terminal open (a daemon's start command that forks) does not
    /// hold the exit back, and what the child printed is already in the output.
    @Test func aGrandchildHoldingTheTerminalDoesNotDelayTheExit() async throws {
        let marker = "wietty-grandchild-\(UUID().uuidString.prefix(8))"
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        var output = ""
        var handle: ProcessHandle?
        let started = ContinuousClock.now
        let atExit: String = try await withCheckedThrowingContinuation { continuation in
            do {
                handle = try launcher.launch(
                    command: "sleep 30 & echo \(marker)", directory: dir, environment: [:],
                    onOutput: { output += $0 },
                    onExit: { _ in continuation.resume(returning: output) }
                )
            } catch {
                continuation.resume(throwing: error)
            }
        }
        // The grandchild is in the child's process group; take it down.
        handle?.send(signal: SIGKILL)
        #expect(ContinuousClock.now - started < .seconds(20))
        #expect(atExit.contains(marker))
    }

    // MARK: How the command is wrapped

    /// Runs one command through a real launcher and returns its exit code and what it
    /// printed by then, without the PTY's carriage returns.
    private func run(_ command: String) async throws -> (code: Int32, output: String) {
        var output = ""
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            do {
                _ = try PTYProcessLauncher(spawnsFromTestHost: true).launch(
                    command: command, directory: dir, environment: [:],
                    onOutput: { output += $0 },
                    onExit: { continuation.resume(returning: $0) }
                )
            } catch {
                continuation.resume(throwing: error)
            }
        }
        return (code, String(String.UnicodeScalarView(output.unicodeScalars.filter { $0 != "\r" })))
    }

    /// The launcher puts the command in parentheses after a `cd`. A command whose
    /// last line ends in a `#` comment once swallowed the closing parenthesis, so the
    /// shell failed to parse the whole line and nothing ran.
    @Test func aCommandEndingInACommentRuns() async throws {
        let (code, output) = try await run("echo wietty-comment # says hello")
        #expect(code == 0)
        #expect(output.contains("wietty-comment\n"))
    }

    @Test func aCommandEndingInANewlineRuns() async throws {
        let (code, output) = try await run("echo wietty-newline\n")
        #expect(code == 0)
        #expect(output.contains("wietty-newline\n"))
    }

    @Test func aCommandOfSeveralLinesRunsEveryLineAndKeepsTheLastExitCode() async throws {
        let (code, output) = try await run("echo wietty-one # first\n# a line of its own\necho wietty-two\nexit 4 # last")
        #expect(code == 4)
        #expect(output.contains("wietty-one\nwietty-two\n"))
    }

    /// The same, through a scheduled check's path: a check whose command ends in a
    /// comment passed before the launcher wrapped it, and failed on every tick after.
    @Test func aCheckWithATrailingCommentPassesThroughTheRealLauncher() async throws {
        let sup = CheckSupervisor(launcher: PTYProcessLauncher(spawnsFromTestHost: true))
        let workspace = UUID()
        sup.apply(WorkspaceConfig(name: nil, agents: [], terminals: [],
                                  checks: ["fresh": CheckConfig(command: "echo wietty-check # up to date")]),
                  projectId: workspace, directory: dir)
        let result = try #require(await sup.runAndWait(projectId: workspace, name: "fresh"))
        #expect(!result.actionNeeded)
        #expect(result.detail == "wietty-check")
    }

    // MARK: The drain at the exit

    /// A writer that outlives the child and keeps the terminal full gives the drain
    /// at the exit something to read on every read. The drain stops after
    /// `exitDrainLimit` bytes, so the exit is reported; the rest keeps streaming
    /// through the read source, as a grandchild's output does. A reader that never
    /// runs dry stands in for that writer: whether a real one keeps the terminal full
    /// on every read depends on how the two are scheduled.
    @Test func theDrainAtTheExitStopsAfterItsLimitWhenTheTerminalNeverRunsDry() {
        var delivered = 0
        var reads = 0
        let end = PTYExitDrain.drain(limit: 10_000, read: {
            reads += 1
            return .data(String(repeating: "y", count: 4096), bytes: 4096)
        }, deliver: { delivered += $0.utf8.count })
        #expect(end == .limit)
        #expect(reads == 3)
        #expect(delivered == 3 * 4096)
        #expect(PTYExitDrain.exitDrainLimit == 1024 * 1024)
    }

    @Test func theDrainAtTheExitStopsWhenAReadWouldBlockOrAtTheEnd() {
        var queue: [PTYExitDrain.Read] = [.data("a", bytes: 1), .data("b", bytes: 1), .wouldBlock, .data("c", bytes: 1)]
        var delivered = ""
        let empty = PTYExitDrain.drain(limit: 100, read: { queue.removeFirst() }, deliver: { delivered += $0 })
        #expect(empty == .empty)
        #expect(delivered == "ab")

        queue = [.data("x", bytes: 1), .end]
        delivered = ""
        let end = PTYExitDrain.drain(limit: 100, read: { queue.removeFirst() }, deliver: { delivered += $0 })
        #expect(end == .end)
        #expect(delivered == "x")
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(5)) async throws {
        let start = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - start > timeout { Issue.record("timed out"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The shell has the pty as its controlling terminal: `/dev/tty` opens.
    @Test func theChildHasAControllingTerminal() async throws {
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        var output = ""
        var exit: Int32?
        _ = try launcher.launch(
            command: "(: < /dev/tty) 2>/dev/null && echo hasctty || echo noctty",
            directory: dir, environment: [:],
            onOutput: { output += $0 }, onExit: { exit = $0 })
        try await waitUntil { exit != nil && output.contains("ctty") }
        #expect(output.contains("hasctty"))
    }

    /// The shell leads a session of its own, so the handle's group is its pid.
    @Test func theChildLeadsASessionOfItsOwn() async throws {
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        var exit: Int32?
        let handle = try launcher.launch(command: "sleep 30", directory: dir, environment: [:],
                                         onOutput: { _ in }, onExit: { exit = $0 })
        let pid = try #require(handle.processGroup)
        #expect(getsid(pid) == pid)
        #expect(getsid(pid) != getsid(0))
        handle.send(signal: SIGKILL)
        try await waitUntil { exit != nil }
    }

    /// The child's group is in place when `launch` returns, so a signal sent at once
    /// reaches it (a `killpg` before the child's `setsid` reads ESRCH and signals nobody).
    @Test func aSignalRightAfterLaunchReachesTheChild() async throws {
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        for _ in 0..<20 {
            var exit: Int32?
            let handle = try launcher.launch(command: "sleep 30", directory: dir, environment: [:],
                                             onOutput: { _ in }, onExit: { exit = $0 })
            handle.send(signal: SIGKILL)
            try await waitUntil { exit != nil }
            #expect(exit == 128 + SIGKILL)
        }
    }

    /// A descriptor the launching process holds, not marked close on exec, does not
    /// reach the child (issue 85).
    @Test func noDescriptorOfTheLauncherReachesTheChild() async throws {
        var ends: [Int32] = [0, 0]
        try #require(pipe(&ends) == 0)
        defer { close(ends[0]); close(ends[1]) }
        let launcher = PTYProcessLauncher(spawnsFromTestHost: true)
        var output = ""
        var exit: Int32?
        _ = try launcher.launch(
            command: "(: >&\(ends[1])) 2>/dev/null && echo fd-open || echo fd-closed",
            directory: dir, environment: [:],
            onOutput: { output += $0 }, onExit: { exit = $0 })
        try await waitUntil { exit != nil && output.contains("fd-") }
        #expect(output.contains("fd-closed"))
    }
}
