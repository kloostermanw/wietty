import Foundation
import Observation

/// Owns the managed processes of every workspace and reconciles them against the
/// on-disk definitions. The file is the source of truth; this type never writes
/// definitions back.
@MainActor
@Observable
package final class ProcessSupervisor {
    private var byProject: [UUID: [ManagedProcess]] = [:]
    /// The watch over each orphan, keyed by its process: a process whose definition
    /// left `wietty.json` while it ran. The watch drops it once it stops, so it does
    /// not wait in the list, startable, for the next apply. Present exactly while the
    /// process is an orphan, so it is also what `isOrphan` reads.
    @ObservationIgnored private var orphanWatches: [ObjectIdentifier: (token: UUID, watch: Task<Void, Never>)] = [:]
    private let launcher: ProcessLaunching
    private let graceInterval: Duration
    /// Set by `endAll`: the server is stopping.
    @ObservationIgnored private var isEnded = false

    package init(launcher: ProcessLaunching = PTYProcessLauncher(), graceInterval: Duration = .seconds(5)) {
        self.launcher = launcher
        self.graceInterval = graceInterval
    }

    package func processes(for projectId: UUID) -> [ManagedProcess] {
        (byProject[projectId] ?? []).sorted { $0.name < $1.name }
    }

    package func process(projectId: UUID, name: String) -> ManagedProcess? {
        byProject[projectId]?.first { $0.name == name }
    }

    /// Whether the process is an orphan: its definition is no longer in `wietty.json`
    /// and it has not stopped yet. Its state says `orphaned` until something acts on
    /// it, but a stop it was given turns that into `stopping`, and it is still an
    /// orphan then. Nothing may launch its command again (the control channel's
    /// `job.start` and `job.restart` ask this).
    package func isOrphan(_ process: ManagedProcess) -> Bool {
        orphanWatches[ObjectIdentifier(process)] != nil
    }

    /// Reconciles process definitions for one workspace: adds new, updates
    /// existing, drops removed (or orphans them if still running), auto-starts
    /// new definitions (probing already-up daemons first). An orphan leaves on its
    /// own when it stops (`watchOrphan`); one whose definition comes back before
    /// that is an ordinary process again.
    package func apply(
        _ config: WorkspaceConfig?,
        projectId: UUID,
        directory: URL,
        variables: @escaping @MainActor () -> [String: String] = { [:] }
    ) {
        let defined = config?.processes ?? [:]
        let current = byProject[projectId] ?? []
        // The workspace-wide prelude travels alongside each definition rather than
        // being merged into it. The store rewrites `wietty.json` from the
        // decoded definitions it keeps on `Project`, so a merged definition would
        // duplicate the global lines into every process on disk. `ManagedProcess`
        // merges the two per launch, which also keeps `ProcessConfig.shellInit`
        // meaning one thing wherever it is read.
        let global = config?.shellInit ?? []

        // Update or drop existing.
        var kept: [ManagedProcess] = []
        for process in current {
            if let def = defined[process.name] {
                process.updateDefinition(def, globalShellInit: global)
                if let orphan = orphanWatches.removeValue(forKey: ObjectIdentifier(process)) {
                    orphan.watch.cancel()
                    process.unmarkOrphaned()
                }
                kept.append(process)
            } else if process.state == .running || process.state == .orphaned || process.state == .starting || process.state == .stopping {
                process.markOrphaned()
                kept.append(process)
                watchOrphan(process, projectId: projectId)
            } else {
                // idle/finished/failed and no longer defined -> drop, with the watch
                // of an orphan that stopped in the turn before this apply.
                orphanWatches.removeValue(forKey: ObjectIdentifier(process))?.watch.cancel()
            }
        }

        // Add new definitions.
        let existingNames = Set(kept.map(\.name))
        for (name, def) in defined where !existingNames.contains(name) {
            let process = ManagedProcess(
                name: name, config: def, globalShellInit: global, directory: directory,
                launcher: launcher, graceInterval: graceInterval,
                variables: variables
            )
            kept.append(process)
            if def.autoStart { autoStart(process) }
        }

        byProject[projectId] = kept
    }

    /// The server stops: every process of every workspace is sent SIGTERM and will
    /// launch nothing again (`ManagedProcess.endForShutdown`), and no process this
    /// supervisor is handed later starts by itself. Returns the process groups that
    /// were signalled, for `ProcessShutdown` to wait on.
    package func endAll() -> [pid_t] {
        isEnded = true
        return byProject.values.flatMap { $0 }.compactMap { $0.endForShutdown() }
    }

    /// Re-probes every daemon that has a status command.
    package func refreshStatuses() {
        for processes in byProject.values {
            for process in processes where process.config.kind == .daemon && process.config.status != nil {
                process.probeStatus()
            }
        }
    }

    /// Re-probes the status-bearing daemons of one workspace only.
    package func refreshStatusesForWorkspace(_ projectId: UUID) {
        for process in byProject[projectId] ?? [] where process.config.kind == .daemon && process.config.status != nil {
            process.probeStatus()
        }
    }

    package func removeWorkspace(_ projectId: UUID) {
        // Tear down both process kinds synchronously before dropping the map
        // entry. A daemon's start command has already exited (no live
        // handle), so `stop()` -- which runs its configured `stop` command --
        // is what actually brings the backing service down; the spawned stop
        // subprocess runs to completion independently of this ManagedProcess,
        // so it isn't lost when the map entry is cleared. `kill()` then
        // SIGKILLs any live handle immediately and synchronously, which is
        // the effective teardown for a long-running process (a harmless
        // no-op for a daemon with no live handle). Any escalation `Task`
        // `stop()` may have started would not survive deallocation, hence
        // the synchronous `kill()` as a backstop.
        byProject[projectId]?.forEach {
            orphanWatches.removeValue(forKey: ObjectIdentifier($0))?.watch.cancel()
            $0.stop()
            $0.kill()
        }
        byProject[projectId] = nil
    }

    /// Waits, without polling, for an orphan to stop, then takes it out of its
    /// workspace's list, and so out of the `jobs` part and out of reach of every
    /// tool: the spec's "stays orphaned until it stops, then goes". A subscriber of
    /// its log is sent `gone` then, by the session, which notices the job no longer
    /// resolves when the state source tells of the change. The watch is cancelled
    /// when the definition comes back first, when an apply drops the process itself,
    /// and when the workspace is removed. A process that is brought up again before
    /// the watch resumes (a restart in the window) is waited for again.
    private func watchOrphan(_ process: ManagedProcess, projectId: UUID) {
        let key = ObjectIdentifier(process)
        guard orphanWatches[key] == nil else { return }
        let token = UUID()
        let watch = Task { [weak self, weak process] in
            while let process, processIsRunning(for: process.state) {
                if Task.isCancelled { return }
                await process.waitForStateChange(from: process.state)
            }
            guard !Task.isCancelled, let self, self.orphanWatches[key]?.token == token else { return }
            self.orphanWatches[key] = nil
            self.byProject[projectId]?.removeAll { ObjectIdentifier($0) == key }
        }
        orphanWatches[key] = (token, watch)
    }

    /// Starts a newly-added process, probing daemons with a status command
    /// first so an already-up daemon isn't relaunched. With the fake launcher
    /// used in tests the probe's exit lands synchronously, so `process.state`
    /// is already `.running` here. With a real (async) launcher the probe
    /// result lands later, so this races and the start command may still run
    /// against an already-up daemon; that's harmless because daemon start
    /// commands are expected to be idempotent (e.g. `sail up -d` on an already
    /// up stack is a no-op).
    private func autoStart(_ process: ManagedProcess) {
        guard !isEnded else { return }
        if process.config.kind == .daemon, process.config.status != nil {
            process.probeStatus()
            if process.state == .running { return }
        }
        process.start()
    }
}
