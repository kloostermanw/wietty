import Foundation
import Observation

/// Owns every run of each workspace's freshness `checks`, reconciles them against
/// the on-disk `checks` definitions, and records the result of each run. A check is
/// run-to-completion, so it is a `ManagedProcess` in `short_running` mode, the same
/// shape a test is.
///
/// There is one path: the scheduled freshness pass (`ProjectStore`, which applies
/// `FreshnessService`'s cache rule first) and Run now (`ProjectStore.runCheckNow`,
/// from the card's Checks menu) both start the same process through `run`, and the end of
/// the run is the result the `!` marker reads and the log "Open log" shows. Every
/// run starts from an empty log, so the two always describe the same run. The file
/// is the source of truth; this type never writes definitions back.
@MainActor
@Observable
package final class CheckSupervisor {
    private var byProject: [UUID: [ManagedProcess]] = [:]
    /// Each check's `message`, from the last `apply`, resolved to the name when empty.
    private var messages: [UUID: [String: String]] = [:]
    /// The last result of every check that has run, by workspace and name. Stored and
    /// observed, so whoever reads a result inside observation tracking hears of the
    /// next one.
    private var recorded: [UUID: [String: FreshnessResult]] = [:]
    /// The watch over each run in flight, keyed by its process, ending in the run's
    /// result (nil when it recorded none). The token tells a run from the one after
    /// it, which can start before the watch over the first has resumed.
    @ObservationIgnored private var inFlight: [ObjectIdentifier: (token: UUID, watch: Task<FreshnessResult?, Never>)] = [:]
    private let launcher: ProcessLaunching
    /// Set by `endAll`: the server is stopping.
    @ObservationIgnored private var isEnded = false

    /// How many of the run's last lines a result's `detail` holds at most.
    package static let detailLineLimit = 100
    /// How many bytes of UTF-8 a result's `detail` holds at most, cut from the front.
    package static let detailByteLimit = 16 * 1024

    package init(launcher: ProcessLaunching = PTYProcessLauncher()) {
        self.launcher = launcher
    }

    package func checks(for projectId: UUID) -> [ManagedProcess] {
        (byProject[projectId] ?? []).sorted { $0.name < $1.name }
    }

    package func check(projectId: UUID, name: String) -> ManagedProcess? {
        byProject[projectId]?.first { $0.name == name }
    }

    /// The last result of every check of a workspace that has run, sorted by name.
    package func results(for projectId: UUID) -> [FreshnessResult] {
        (recorded[projectId] ?? [:]).values.sorted { $0.name < $1.name }
    }

    package func result(projectId: UUID, name: String) -> FreshnessResult? {
        recorded[projectId]?[name]
    }

    /// A check is a `short_running` process. A `CheckConfig` has only a command (its
    /// `message` is the result's, its `watch` the store's cache), so the mapping is
    /// simpler than a test's: no env, no per-check `shell_init`. The workspace-wide
    /// lines are folded in per launch by `ManagedProcess`, as for tests and processes.
    ///
    /// A check gets no `WIETTY_*` variables (`apply` hands the process none), so a
    /// reference expands to empty in the shell; `allowEmptyVars` keeps such a
    /// reference from being refused as blocked, which it would be with no variables.
    private func processConfig(_ def: CheckConfig) -> ProcessConfig {
        ProcessConfig(command: def.command, kind: .shortRunning, allowEmptyVars: true)
    }

    /// Reconciles check definitions for one workspace: adds new, updates existing,
    /// drops removed. Checks are not daemons and never auto-start, so a removed
    /// definition is simply dropped (any in-flight run is torn down) and its result
    /// goes with it.
    package func apply(_ config: WorkspaceConfig?, projectId: UUID, directory: URL) {
        let defined = config?.checks ?? [:]
        let current = byProject[projectId] ?? []
        let global = config?.shellInit ?? []

        var kept: [ManagedProcess] = []
        for check in current {
            if let def = defined[check.name] {
                check.updateDefinition(processConfig(def), globalShellInit: global)
                kept.append(check)
            } else {
                drop(check)
            }
        }

        let existingNames = Set(kept.map(\.name))
        for (name, def) in defined where !existingNames.contains(name) {
            kept.append(ManagedProcess(
                name: name, config: processConfig(def), globalShellInit: global,
                directory: directory, launcher: launcher
            ))
        }

        byProject[projectId] = kept
        messages[projectId] = defined.mapValues { $0.message }
            .reduce(into: [:]) { $0[$1.key] = $1.value.isEmpty ? $1.key : $1.value }
        if let results = recorded[projectId] {
            let remaining = results.filter { defined[$0.key] != nil }
            if remaining.count != results.count { recorded[projectId] = remaining }
        }
    }

    /// The server stops: every check of every workspace is sent SIGTERM and will
    /// launch nothing again (`ManagedProcess.endForShutdown`), and no check starts
    /// after it. Returns the process groups that were signalled, for
    /// `ProcessShutdown` to wait on.
    package func endAll() -> [pid_t] {
        isEnded = true
        return byProject.values.flatMap { $0 }.compactMap { $0.endForShutdown() }
    }

    /// Clears the check's log and starts it. False when it is unknown or in flight,
    /// and then the log of the run in flight is left alone. The run's end is
    /// recorded whoever started it.
    @discardableResult
    package func run(projectId: UUID, name: String) -> Bool {
        guard !isEnded, let check = check(projectId: projectId, name: name), isStartable(check.state) else { return false }
        check.clearLog()
        guard check.start() else { return false }
        let key = ObjectIdentifier(check)
        let token = UUID()
        let watch = Task { [weak self] () -> FreshnessResult? in
            let result = await self?.settle(check, projectId: projectId, name: name, token: token)
            if self?.inFlight[key]?.token == token { self?.inFlight[key] = nil }
            return result
        }
        inFlight[key] = (token, watch)
        return true
    }

    /// As `run`, and returns the result when the run ends. Nil when it did not start,
    /// or when the run was cancelled (it ended idle) or the check went away meanwhile.
    package func runAndWait(projectId: UUID, name: String) async -> FreshnessResult? {
        guard run(projectId: projectId, name: name),
              let check = check(projectId: projectId, name: name),
              let watch = inFlight[ObjectIdentifier(check)]?.watch else { return nil }
        return await watch.value
    }

    /// A `CheckConfig` never defines a `stop` command, so `kill()` alone is the full
    /// teardown, the same as a test.
    package func removeWorkspace(_ projectId: UUID) {
        byProject[projectId]?.forEach(drop)
        byProject[projectId] = nil
        messages[projectId] = nil
        recorded[projectId] = nil
    }

    // MARK: Internals

    private func isStartable(_ state: ProcessState) -> Bool {
        switch state {
        case .idle, .finished, .failed: return true
        case .starting, .running, .stopping, .orphaned: return false
        }
    }

    /// Kills a check that left its workspace and ends the watch over its run, so a
    /// `runAndWait` on it answers nil rather than waiting on an exit a fake or a
    /// stuck process may never deliver.
    private func drop(_ check: ManagedProcess) {
        check.kill()
        inFlight.removeValue(forKey: ObjectIdentifier(check))?.watch.cancel()
    }

    /// Waits, without polling, for the run to leave the running states, then records
    /// its result: `finished` passes, `failed` asks for action, and anything else (a
    /// stop leaves it idle) records nothing, so the earlier result stands. A check
    /// that is no longer the supervisor's records nothing either, nor does a run
    /// whose next run started before this watch resumed: that run's watch records.
    private func settle(_ check: ManagedProcess, projectId: UUID, name: String,
                        token: UUID) async -> FreshnessResult? {
        while processIsRunning(for: check.state) {
            if Task.isCancelled || inFlight[ObjectIdentifier(check)]?.token != token { return nil }
            await check.waitForStateChange(from: check.state)
        }
        guard !Task.isCancelled, inFlight[ObjectIdentifier(check)]?.token == token,
              self.check(projectId: projectId, name: name) === check else { return nil }
        let actionNeeded: Bool
        switch check.state {
        case .finished: actionNeeded = false
        case .failed: actionNeeded = true
        default: return nil
        }
        let result = FreshnessResult(
            name: name,
            actionNeeded: actionNeeded,
            message: messages[projectId]?[name] ?? name,
            detail: Self.detail(of: check.log.lines)
        )
        recorded[projectId, default: [:]][name] = result
        return result
    }

    /// The end of a run's log, as a result's `detail`: its last `detailLineLimit`
    /// lines, cut further from the front to at most `detailByteLimit` bytes of UTF-8
    /// at a character's edge, then trimmed of whitespace. The `jobs` part carries
    /// it to every client whenever any job's log moves, so it is kept small: the
    /// whole output stays in the log.
    package static func detail(of lines: [String]) -> String {
        var text = lines.suffix(detailLineLimit).joined(separator: "\n")
        if text.utf8.count > detailByteLimit {
            var start = text.endIndex
            var bytes = 0
            while start > text.startIndex {
                let before = text.index(before: start)
                let size = text[before].utf8.count
                if bytes + size > detailByteLimit { break }
                bytes += size
                start = before
            }
            text = String(text[start...])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
