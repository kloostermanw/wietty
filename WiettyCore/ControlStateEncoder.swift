import Foundation
import Observation
import os
import WiettyShared

/// Logging for the serving side of the control channel.
package enum ControlLog {
    package static let state = Logger(subsystem: "eu.kloosterman.wietty", category: "control")
}

/// The state parts of the control channel as the package's model values, read from
/// the store.
///
/// Separate from `WorkspaceSerializer`, which keeps MCP's JSON. The two differ on
/// purpose: a row here has no `project_id` and no `project_name`, it says `running`
/// and `exited` apart, and git carries every field that is not optional whatever its
/// value.
@MainActor
package enum ControlStateEncoder {
    /// The `workspaces` part as model values, in sidebar order.
    ///
    /// Everything it reads is a stored property of the `@Observable` store
    /// (`projects`, `liveLabels`, `jobNames`, `attention`, `gitInfo`; of a project, its
    /// path, `groupId`, `collapsed` and `displayName`), which is what
    /// lets `ControlStateSource` watch it by running it inside observation tracking.
    /// Whatever is added here has to be observable too, or a change to it alone is
    /// never sent.
    package static func workspaces(from store: ProjectStore) -> [Workspace] {
        store.projects.map { project in
            Workspace(id: project.id, name: project.name,
                      terminals: project.terminals.map { row($0, in: store) },
                      git: store.gitInfo[project.id].map(git),
                      path: project.url.standardizedFileURL.path,
                      group: project.groupId, collapsed: project.collapsed,
                      customName: project.displayName != nil)
        }
    }

    /// The `groups` part: the groups in the order they are shown and the selected one.
    /// `groups` and the selection are stored properties of the `@Observable` store, so
    /// a rename, a move or a selection alone is reported.
    package static func groups(from store: ProjectStore) -> GroupList {
        GroupList(groups: store.groups.map { GroupItem(id: $0.id, name: $0.name) },
                  selected: store.selectedGroupId)
    }

    /// The `config` part: one entry per workspace, in the order of the `workspaces` part. Every
    /// input is a stored property of the `@Observable` store (`projects`,
    /// `pendingConfigApprovals`, `configSyncEnabled`, `configChangedOnDisk`, `configReadErrors`),
    /// and none belongs to a supervisor, a live title or a log, so a logging process is not read.
    package static func config(from store: ProjectStore) -> [WorkspaceConfigState] {
        store.projects.map { configEntry($0, in: store) }
    }

    /// One workspace's entry of the `config` part: what is applied, never what the file says.
    package static func configEntry(_ project: Project, in store: ProjectStore) -> WorkspaceConfigState {
        WorkspaceConfigState(
            workspace: project.id,
            sync: store.isSyncEnabled(project),
            changed: store.configChangedOnDisk.contains(project.id),
            pending: store.pendingConfigApprovals[project.id] ?? [],
            error: store.configReadErrors[project.id],
            shellInit: project.configShellInit ?? [],
            processes: (project.configProcesses ?? [:]).sorted { $0.key < $1.key }
                .map { definition($0.key, $0.value) },
            tests: (project.configTests ?? [:]).sorted { $0.key < $1.key }
                .map { definition($0.key, $0.value) },
            checks: (project.configChecks ?? [:]).sorted { $0.key < $1.key }
                .map { definition($0.key, $0.value) },
            agents: project.terminals.filter { $0.kind == .claude }.map {
                AgentRowDefinition(row: $0.id, slot: $0.slot, type: $0.command ?? ConfigReconcile.defaultAgentType,
                                   prefix: $0.prefix, fixedNaming: $0.fixedNaming)
            },
            terminals: project.terminals.filter { $0.kind == .terminal }.map {
                TerminalRowDefinition(row: $0.id, slot: $0.slot)
            })
    }

    /// A process as the `config` part lists it.
    package static func definition(_ name: String, _ config: ProcessConfig) -> ProcessDefinition {
        ProcessDefinition(name: name, value: ProcessValue(
            command: config.command, kind: config.kind.rawValue, stop: config.stop, status: config.status,
            autoStart: config.autoStart, autoRestart: config.autoRestart,
            restartWhenChanged: config.restartWhenChanged, env: config.env,
            allowEmptyVars: config.allowEmptyVars, shellInit: config.shellInit))
    }

    package static func definition(_ name: String, _ config: TestConfig) -> TestDefinition {
        TestDefinition(name: name, value: TestValue(
            command: config.command, env: config.env, allowEmptyVars: config.allowEmptyVars,
            shellInit: config.shellInit))
    }

    package static func definition(_ name: String, _ config: CheckConfig) -> CheckDefinition {
        CheckDefinition(name: name, value: CheckValue(command: config.command, message: config.message,
                                                      watch: config.watch))
    }

    /// The `jobs` part: one entry per workspace of the store, in its order, with the
    /// processes, tests and checks the supervisors hold for it (three empty lists for a
    /// workspace with no approved `wietty.json`). Everything read is observable: the
    /// supervisors' lists and a check's recorded result are stored properties of
    /// `@Observable` objects, and so are a `ManagedProcess`'s `state` and `log`, so a
    /// state change, a log line or a result alone is reported.
    package static func jobs(from store: ProjectStore) -> [JobWorkspace] {
        store.projects.map { jobEntry($0.id, from: store) }
    }

    /// One workspace's entry of the `jobs` part. It reads the supervisors and not
    /// `projects`, so `ControlStateSource` can watch each entry on its own.
    package static func jobEntry(_ workspace: UUID, from store: ProjectStore) -> JobWorkspace {
        JobWorkspace(
            workspace: workspace,
            processes: store.processes.processes(for: workspace)
                .map { jobRow($0, kind: .process, result: nil) },
            tests: store.testSupervisor.tests(for: workspace)
                .map { jobRow($0, kind: .test, result: nil) },
            checks: store.checkSupervisor.checks(for: workspace).map {
                jobRow($0, kind: .check,
                       result: store.checkSupervisor.result(projectId: workspace, name: $0.name))
            })
    }

    /// One row of the `jobs` part. `kind` is set for a process only, and the check's
    /// fields only for a check that has a result; its `detail` is left out when it is
    /// empty (a passing check that printed nothing).
    package static func jobRow(_ process: ManagedProcess, kind: JobKind, result: FreshnessResult?) -> JobRow {
        let (state, exitCode) = jobState(process.state)
        return JobRow(name: process.name, state: state, exitCode: exitCode,
                      kind: kind == .process ? process.config.kind.rawValue : nil,
                      logEnd: process.log.end,
                      actionNeeded: result?.actionNeeded, message: result?.message,
                      detail: result.flatMap { $0.detail.isEmpty ? nil : $0.detail })
    }

    /// A process's state as the wire's, with the exit code of a failed one.
    package static func jobState(_ state: ProcessState) -> (state: JobState, exitCode: Int?) {
        switch state {
        case .idle: return (.idle, nil)
        case .starting: return (.starting, nil)
        case .running: return (.running, nil)
        case .stopping: return (.stopping, nil)
        case .finished: return (.finished, nil)
        case let .failed(code): return (.failed, Int(code))
        case .orphaned: return (.orphaned, nil)
        }
    }

    /// One row. `running` and `exited` are two questions and not each other's
    /// opposite: a row no job is known for is neither.
    package static func row(_ ref: TerminalRef, in store: ProjectStore) -> TerminalRow {
        TerminalRow(id: ref.id, session: ref.sessionId, label: store.displayName(for: ref),
                    kind: ref.kind.rawValue, running: store.isSessionRunning(ref),
                    exited: store.runState(for: ref) == .exited,
                    needsAttention: store.attention.contains(ref.id),
                    jobName: store.jobNames[ref.id],
                    status: store.programStatusSummary(for: ref).map(status),
                    localOnly: store.localOnlyTerminals.contains(ref.id))
    }

    /// The `agents` part: the Settings menu in its order. `store.agents` is a stored
    /// property of the `@Observable` store, so adding one alone is reported.
    package static func agents(from store: ProjectStore) -> [Agent] {
        store.agents.map {
            Agent(id: $0.id, name: $0.displayName, command: $0.command,
                  defaultArguments: $0.defaultArguments)
        }
    }

    /// The `settings` part: the server's settings, as the Settings window shows them. The
    /// remote access token is read nowhere here. Optionals that are nil are left out of
    /// the JSON by the model's own encoding. `server` is the server's own identity, fixed
    /// for the life of the core, so it never makes the part change.
    package static func settings(from store: ProjectStore, server: ServerInfo? = nil) -> ServerSettings {
        let mcp: MCPState = switch store.mcpStatus {
        case .stopped:
            MCPState(port: store.mcpPort, status: MCPState.Status.stopped)
        case let .starting(port):
            MCPState(port: store.mcpPort, status: MCPState.Status.starting, statusPort: port)
        case let .running(port):
            MCPState(port: store.mcpPort, status: MCPState.Status.running, statusPort: port)
        case let .failed(port, message):
            MCPState(port: store.mcpPort, status: MCPState.Status.failed, statusPort: port,
                     message: message)
        }
        let intervals = store.checkIntervals
        return ServerSettings(
            scrollbackLines: store.scrollbackLines,
            checkIntervals: CheckIntervalsValue(fast: intervals.fast, normal: intervals.normal,
                                                slow: intervals.slow),
            notificationSource: store.notificationSource.rawValue,
            remote: RemoteAccessState(enabled: store.remoteEnabled, port: store.remotePort,
                                      error: store.remoteStartupError),
            mcp: mcp, server: server)
    }

    /// The `notices` part: the server's open notices, oldest first, `[]` with none. Only a
    /// session of the local socket is sent it. `store.notices.notices` is a stored property of
    /// an `@Observable` type, so a raise or a dismissal alone is reported.
    package static func notices(from store: ProjectStore) -> [ServerNotice] {
        store.notices.notices
    }

    /// A row's program status summary, every field as it is. `idle` is sent too: the
    /// client draws nothing for it.
    package static func status(_ record: ProgramStatusRecord) -> ProgramStatus {
        ProgramStatus(state: ProgramStatus.State(rawValue: record.state.rawValue) ?? .idle,
                      kind: record.kind.flatMap { ProgramStatus.Kind(rawValue: $0.rawValue) },
                      progress: record.progress, app: record.app, title: record.title, msg: record.msg)
    }

    /// A workspace's git state. Unlike `WorkspaceSerializer.git`, nothing is left out
    /// for being zero or false, and the refs the ahead and behind counts are against
    /// are sent.
    package static func git(_ info: GitInfo) -> GitState {
        GitState(branch: info.branch, ahead: info.ahead, behind: info.behind,
                 hasUpstream: info.hasUpstream, upstreamRef: info.upstreamRef,
                 hasBase: info.hasBase, baseRef: info.baseRef,
                 baseAhead: info.hasBase ? info.baseAhead : 0,
                 baseBehind: info.hasBase ? info.baseBehind : 0,
                 uncommitted: info.uncommitted,
                 issueNumber: info.issueNumber, issueURLString: info.issueURL?.absoluteString,
                 prNumber: info.prNumber, prURLString: info.prURL?.absoluteString,
                 checks: info.checks.map {
                     GitChecks(passing: $0.passing, failing: $0.failing, cancelled: $0.cancelled,
                               skipped: $0.skipped, pending: $0.pending, summary: $0.summaryText)
                 })
    }
}

/// Encodes each part inside observation tracking of its own and says when one may
/// have changed.
///
/// One per server, shared by every `ControlSession`: a part is encoded once per
/// change and each session compares the bytes with what its connection was last sent.
///
/// **What is watched is what was read, per part.** Each part is encoded inside a
/// `withObservationTracking` of its own, so the next change to any property its
/// encoder read marks that part stale, and only that part is encoded again. A log
/// line moves a row's `log_end`, which only the `jobs` part reads, so a logging
/// process costs the encode of `jobs` alone and not of all seven. A registration
/// fires once, so every encode of a part makes a new one for it. The `jobs` part has
/// one scope for the order of the workspaces and one per workspace's entry, and each
/// of them is read again only after its own registration fired (or when it has none
/// yet: the first encode, a workspace added, an entry that failed). The `config` part
/// has one scope for the whole part, read only when that registration fired, because
/// every input of its entries is a property of the store as a whole. So between an
/// encode and the first change after it there is exactly one live registration for
/// each of `workspaces`, `agents`, `config`, `groups`, `settings` and `notices`, one for the order of the
/// `jobs` part and one per entry of it, and once a registration fired there is none for what it
/// watched until that is read again. Observation removes a registration only when it
/// fires, so reading again on a mark some other scope raised would add one more each
/// time.
///
/// **Stale at once, told a turn later.** The mark is set inside the registration's
/// `onChange`, so a `parts()` later in the same main actor turn encodes the part
/// again. That is what lets a session take the state an action produced before it
/// writes the action's response. Subscribers are told on the next turn, once,
/// however many properties of however many parts changed and however often
/// `parts()` encoded in between.
///
/// **A subscriber is told that something read has changed, not that the bytes
/// differ.** A change to `projects` that no field of a part carries (a card being
/// collapsed) gives the same bytes and still calls the subscribers. Comparing here
/// would need one baseline for subscribers that each last saw something else, and a
/// session compares per connection anyway.
///
/// **Nobody listening, nothing encoded.** With no subscriber a change only leaves the
/// mark. Nothing is encoded and no registration is made until someone calls `parts()`
/// or subscribes.
///
/// **A part too large is not offered.** The limit is on the message, not on the part:
/// a part is offered when the `state` message `ControlCodec` writes around it is at
/// most `maxMessageSize` bytes, so the most a part may have is that less the
/// message's own bytes for a part of its name (`largestPart(named:inMessageOf:)`).
/// One over that is a fault (spec section 5.3): it is logged when it starts and left
/// out of what `parts()` returns, so no transport can send it. A session finds no
/// value for the part and sends nothing, and its client keeps what it last had. A
/// part that cannot be encoded at all is treated the same way.
@MainActor
package final class ControlStateSource {
    /// Every part, in the order they are encoded.
    private nonisolated static let partNames = [ControlPart.workspaces, ControlPart.agents,
                                    ControlPart.config, ControlPart.groups, ControlPart.jobs,
                                    ControlPart.settings, ControlPart.notices]

    /// What `onChange` writes, which Observation may call from any thread and calls
    /// before the property has its new value.
    private struct Marks {
        /// The parts something read has changed for since their cached encoding was
        /// made, or that have none.
        var stale = Set(ControlStateSource.partNames)
        /// The workspaces whose entry of the `jobs` part something read has changed for
        /// since it was encoded.
        var staleJobEntries: Set<UUID> = []
        /// The order of the workspaces may have changed since it was read for the
        /// `jobs` part, or was never read.
        var staleJobOrder = true
        /// A turn that tells the subscribers is already on its way.
        var turnScheduled = false
    }

    private let store: ProjectStore
    private let maxMessageSize: Int
    private let serverInfo: ServerInfo?
    private let marks = OSAllocatedUnfairLock(initialState: Marks())
    private var cached: [String: Data] = [:]
    /// Each workspace's entry of the `jobs` part, by workspace: its encoding, or nil
    /// when it could not be encoded. A failed entry is kept as such, and encoded again
    /// only when something it read changes, as any other entry is.
    private var jobEntries: [UUID: Data?] = [:]
    /// The order of the workspaces as last read for the `jobs` part.
    private var jobOrder: [UUID] = []
    /// Each workspace's entry of the `jobs` part as last encoded, with every row's
    /// `log_end` set to 0, by workspace.
    private var jobEntryShapes: [UUID: JobWorkspace] = [:]
    /// Each workspace's entry of the `config` part as last encoded, with the value it was
    /// encoded from, by workspace. The part has one tracking scope and tells its entries
    /// apart by comparing these values.
    private var configEntries: [UUID: (value: WorkspaceConfigState, data: Data)] = [:]
    private var subscribers: [UUID: @MainActor () -> Void] = [:]
    /// The parts whose last encoding was too large, so that the fault is logged when
    /// it starts and not on every change while it lasts.
    private var oversized: Set<String> = []
    /// The parts whose last encoding failed, for the same reason.
    private var unencodable: Set<String> = []

    /// How often `parts()` encoded something, one part or more. For tests and measurements.
    package private(set) var encodeCount = 0
    /// How often each part was encoded, by part name. For `jobs`, how often at least
    /// one of its entries was encoded: a part put together again from the entries it
    /// has (the order changed, nothing in an entry did) is not counted. For tests and
    /// measurements.
    package private(set) var partEncodeCounts: [String: Int] = [:]
    /// How many entries of the `jobs` part were encoded, one per workspace. For tests
    /// and measurements.
    package private(set) var jobEntryEncodeCount = 0
    /// How often the order of the workspaces was read for the `jobs` part, each read
    /// making a registration on `ProjectStore.projects`. For tests: it moves once per
    /// change of `projects`, and not for a change of an entry alone.
    package private(set) var jobOrderReadCount = 0
    /// A number that moves whenever the `jobs` part changes in anything but a row's
    /// `log_end`: a state, an exit code, a row or a workspace added, removed or moved,
    /// a check's result, an entry that cannot be encoded. It is the number of the part
    /// `parts()` last returned, so it is read after `parts()`. Two equal numbers mean
    /// that the two parts differ, if at all, only in `log_end` values. It may also
    /// move for a change that is undone before the next send, never the other way
    /// round. `ControlSession` holds a `jobs` part that only moved its `log_end`.
    package private(set) var jobsShapeVersion = 0
    /// How many entries of the `config` part were encoded, one per workspace. For tests and
    /// measurements.
    package private(set) var configEntryEncodeCount = 0
    /// How often the `config` part's inputs were read, each read making one registration. For
    /// tests and measurements: it moves once per round in which an input changed (any change of `projects`, a collapse included), and never for a log line.
    package private(set) var configReadCount = 0
    /// The main actor time the encodes took, in all. For measurements.
    package private(set) var encodeTime: Duration = .zero
    /// How many subscriptions are live: one per session that is past its `hello`
    /// and not over. For tests and logs.
    package var subscriberCount: Int { subscribers.count }

    /// - Parameters:
    ///   - maxMessageSize: the most bytes the `state` message of a part may
    ///     have. A test passes a small one.
    ///   - serverInfo: the `server` object of the `settings` part. Fixed for the life of
    ///     the source and read by that part's encode only.
    package init(store: ProjectStore, maxMessageSize: Int = ControlProtocol.maxMessageSize,
                 serverInfo: ServerInfo? = nil) {
        self.store = store
        self.serverInfo = serverInfo
        self.maxMessageSize = maxMessageSize
    }

    /// The most bytes a part of this name may have for its `state` message to be at
    /// most `messageSize` bytes. Taken from the codec, by writing the message of a
    /// four byte value and taking those four off, so it follows whatever the codec
    /// puts around a value.
    package static func largestPart(named part: String, inMessageOf messageSize: Int) -> Int {
        let probe = Data("null".utf8)
        let envelope = ControlCodec.text(for: .state(part: part, value: probe)).utf8.count - probe.count
        return messageSize - envelope
    }

    /// The current encoding of every part, by part name. A part is encoded at most
    /// once per main actor turn unless something it read changed after its encode,
    /// and only the parts that are stale are. A part that is too large has no entry.
    package func parts() -> [String: Data] {
        let stale = marks.withLock { marks in
            defer { marks.stale = [] }
            return marks.stale
        }
        guard !stale.isEmpty else { return cached }
        encodeCount += 1
        let started = ContinuousClock.now
        for part in Self.partNames where stale.contains(part) {
            // The `jobs` part makes its scopes itself, one per entry, and the `config` part one.
            guard part != ControlPart.jobs else {
                cached[part] = encodeJobs()
                continue
            }
            guard part != ControlPart.config else {
                cached[part] = encodeConfig()
                continue
            }
            cached[part] = withObservationTracking {
                encode(part)
            } onChange: { [weak self] in
                self?.readValueWillChange(part)
            }
        }
        encodeTime += ContinuousClock.now - started
        return cached
    }

    /// Called on the main actor, at most once per turn, after something an encoder
    /// read has changed. The bytes may be the same as before.
    package func subscribe(_ onChange: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        subscribers[id] = onChange
        // A subscriber that never asks for the parts is still told of a change, which
        // takes a live registration.
        _ = parts()
        return id
    }

    package func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
    }

    /// One part's encoding, or nil when it is not offered. Not for `jobs`
    /// (`encodeJobs()`) or `config` (`encodeConfig()`).
    private func encode(_ part: String) -> Data? {
        switch part {
        case ControlPart.workspaces: offer(part, ControlStateEncoder.workspaces(from: store))
        case ControlPart.agents: offer(part, ControlStateEncoder.agents(from: store))
        case ControlPart.groups: offer(part, ControlStateEncoder.groups(from: store))
        case ControlPart.settings: offer(part, ControlStateEncoder.settings(from: store, server: serverInfo))
        case ControlPart.notices: offer(part, ControlStateEncoder.notices(from: store))
        default: nil
        }
    }

    /// The `jobs` part, put together from one encoding per workspace, or nil when it
    /// is not offered.
    ///
    /// The order of the workspaces is read in a tracking scope of its own, and each
    /// entry is encoded in one of its own, so a change to what one entry reads (a log
    /// line moving a row's `log_end`) encodes that entry again and no other. Each scope
    /// is read again only when its own registration marked it stale, so a log line
    /// does not read the order again. None of the scopes is nested in another:
    /// Observation merges a nested scope's reads into the one around it. The entries
    /// are joined as `ControlJSON` writes an array, which puts no whitespace between its
    /// elements, so the part is the encoding of the whole list byte for byte.
    ///
    /// An entry that cannot be encoded leaves the part not offered, and every other
    /// stale entry is still encoded, so each keeps a registration of its own.
    private func encodeJobs() -> Data? {
        let part = ControlPart.jobs
        let (stale, orderIsStale) = marks.withLock { marks in
            defer {
                marks.staleJobEntries = []
                marks.staleJobOrder = false
            }
            return (marks.staleJobEntries, marks.staleJobOrder)
        }
        if orderIsStale {
            jobOrderReadCount += 1
            let order = withObservationTracking {
                store.projects.map(\.id)
            } onChange: { [weak self] in
                self?.jobOrderWillChange()
            }
            if order != jobOrder {
                jobsShapeVersion &+= 1
                // Only a new order can leave a workspace out.
                let present = Set(order)
                jobEntries = jobEntries.filter { present.contains($0.key) }
                jobEntryShapes = jobEntryShapes.filter { present.contains($0.key) }
            }
            jobOrder = order
        }
        let ids = jobOrder
        var joined = Data("[".utf8)
        var encodedAny = false
        var failure: (any Error)?
        // An entry that failed before and has not changed since.
        var stillFailing = false
        for (index, id) in ids.enumerated() {
            if index > 0 { joined.append(contentsOf: ",".utf8) }
            if !stale.contains(id), let cached = jobEntries[id] {
                if let entry = cached { joined.append(entry) } else { stillFailing = true }
                continue
            }
            encodedAny = true
            jobEntryEncodeCount += 1
            let (value, encoded) = withObservationTracking {
                let value = ControlStateEncoder.jobEntry(id, from: store)
                return (value, Result { try ControlJSON.encode(value) })
            } onChange: { [weak self] in
                self?.jobEntryWillChange(id)
            }
            switch encoded {
            case let .success(entry):
                jobEntries[id] = .some(entry)
                joined.append(entry)
                let shape = Self.withoutLogEnds(value)
                if jobEntryShapes[id] != shape { jobsShapeVersion &+= 1 }
                jobEntryShapes[id] = shape
            case let .failure(error):
                // Kept as failed: it is encoded again when what it read changes.
                jobEntries[id] = .some(nil)
                jobEntryShapes[id] = nil
                jobsShapeVersion &+= 1
                failure = failure ?? error
            }
        }
        if encodedAny { partEncodeCounts[part, default: 0] += 1 }
        if let failure {
            noteUnencodable(part, failure)
            return nil
        }
        // Logged when it started.
        guard !stillFailing else { return nil }
        joined.append(contentsOf: "]".utf8)
        unencodable.remove(part)
        return accepted(part, joined)
    }

    /// The `config` part, put together from one encoding per workspace, or nil when it is not
    /// offered.
    ///
    /// Every input of an entry is a property of the store as a whole, so a scope per entry would
    /// fire for every workspace on every change of `projects`. The part has one scope instead,
    /// read only when its own registration fired: `parts()` calls this only when the part is
    /// stale, and only this scope's registration (or the first encode) marks it stale, so exactly
    /// one registration is live between an encode and the next change. A logging process changes
    /// nothing this scope read, so it never gets here. The entries are told apart by comparing
    /// the values they were encoded from, and are joined as `ControlJSON` writes an array, so the
    /// part is the encoding of the whole list byte for byte.
    private func encodeConfig() -> Data? {
        let part = ControlPart.config
        configReadCount += 1
        let entries = withObservationTracking {
            ControlStateEncoder.config(from: store)
        } onChange: { [weak self] in
            self?.readValueWillChange(part)
        }
        let present = Set(entries.map(\.workspace))
        configEntries = configEntries.filter { present.contains($0.key) }
        var joined = Data("[".utf8)
        var encodedAny = false
        var failure: (any Error)?
        for (index, entry) in entries.enumerated() {
            if index > 0 { joined.append(contentsOf: ",".utf8) }
            if let held = configEntries[entry.workspace], held.value == entry {
                joined.append(held.data)
                continue
            }
            encodedAny = true
            configEntryEncodeCount += 1
            do {
                let data = try ControlJSON.encode(entry)
                configEntries[entry.workspace] = (value: entry, data: data)
                joined.append(data)
            } catch {
                configEntries[entry.workspace] = nil      // tried again at the next read
                failure = failure ?? error
            }
        }
        if encodedAny { partEncodeCounts[part, default: 0] += 1 }
        if let failure {
            noteUnencodable(part, failure)
            return nil
        }
        joined.append(contentsOf: "]".utf8)
        unencodable.remove(part)
        return accepted(part, joined)
    }

    /// An entry with every row's `log_end` set to 0, what is compared to tell a change
    /// of `log_end` alone from any other.
    private static func withoutLogEnds(_ entry: JobWorkspace) -> JobWorkspace {
        func zeroed(_ rows: [JobRow]) -> [JobRow] {
            rows.map { row in
                var row = row
                row.logEnd = 0
                return row
            }
        }
        return JobWorkspace(workspace: entry.workspace, processes: zeroed(entry.processes),
                            tests: zeroed(entry.tests), checks: zeroed(entry.checks))
    }

    private func offer<Value: Encodable>(_ part: String, _ value: Value) -> Data? {
        let data: Data
        partEncodeCounts[part, default: 0] += 1
        do {
            data = try ControlJSON.encode(value)
        } catch {
            noteUnencodable(part, error)
            return nil
        }
        unencodable.remove(part)
        return accepted(part, data)
    }

    /// Logs a part that could not be encoded, when that starts.
    private func noteUnencodable(_ part: String, _ error: any Error) {
        // The error's type and not its description, which may quote the value.
        if unencodable.insert(part).inserted {
            ControlLog.state.fault("""
                state part \(part, privacy: .public) could not be encoded \
                (\(String(describing: type(of: error)), privacy: .public)) and is not sent
                """)
        }
    }

    /// The part's bytes, or nil when its message would be too large.
    private func accepted(_ part: String, _ data: Data) -> Data? {
        let limit = Self.largestPart(named: part, inMessageOf: maxMessageSize)
        guard data.count <= limit else {
            if oversized.insert(part).inserted {
                ControlLog.state.fault("""
                    state part \(part, privacy: .public) is \(data.count, privacy: .public) bytes, over the \
                    \(limit, privacy: .public) that fit in a message, and is not sent
                    """)
            }
            return nil
        }
        oversized.remove(part)
        return data
    }

    /// Observation's `onChange`: on whatever thread the change is made, and before it.
    private nonisolated func readValueWillChange(_ part: String) {
        markStale { $0.stale.insert(part) }
    }

    /// The same for one workspace's entry of the `jobs` part, which makes the part
    /// stale too.
    private nonisolated func jobEntryWillChange(_ workspace: UUID) {
        markStale { marks in
            marks.staleJobEntries.insert(workspace)
            marks.stale.insert(ControlPart.jobs)
        }
    }

    /// The same for the order of the workspaces in the `jobs` part.
    private nonisolated func jobOrderWillChange() {
        markStale { marks in
            marks.staleJobOrder = true
            marks.stale.insert(ControlPart.jobs)
        }
    }

    private nonisolated func markStale(_ mark: @Sendable (inout Marks) -> Void) {
        let schedule = marks.withLock { marks in
            mark(&marks)
            defer { marks.turnScheduled = true }
            return !marks.turnScheduled
        }
        guard schedule else { return }
        Task { @MainActor [weak self] in self?.tellSubscribers() }
    }

    private func tellSubscribers() {
        marks.withLock { $0.turnScheduled = false }
        // With nobody listening the mark stays and nothing is encoded.
        guard !subscribers.isEmpty else { return }
        // Encoded before anyone is told, so there is a live registration again even
        // when no subscriber asks for the parts.
        _ = parts()
        // By id over the ones there are now: a subscriber another one removes on being
        // told is not called, and one added on being told waits for the next change.
        for id in Array(subscribers.keys) { subscribers[id]?() }
    }
}
