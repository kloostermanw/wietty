import Foundation
import Observation
import os

/// Logging for the store.
///
/// `notices` is how the store normally reports a failure, and it is the better
/// channel whenever there is still a row or a click for the message to belong to.
/// This is for the work that outlives what it belonged to, where an alert would
/// name something the user can no longer see.
package enum StoreLog {
    package static let store = Logger(subsystem: "eu.kloosterman.wietty", category: "store")
}

package enum ClaudeRunState: Equatable {
    case running
    case exited
}

/// Errors surfaced by `ProjectStore`'s programmatic (MCP-facing) helpers.
package enum StoreError: LocalizedError, Equatable {
    case unknownProject
    case unknownSession
    case terminal(String)

    package var errorDescription: String? {
        switch self {
        case .unknownProject: return "No workspace has that id."
        case .unknownSession: return "No tracked terminal has that session id."
        case let .terminal(message): return message
        }
    }
}

/// Why `ProjectStore.addProject(url:)` refused a folder, checked in this order.
///
/// `message` is the one sentence for each, said the same by MCP's `create_project`
/// and by the control channel's `workspace.create`. None quotes the path it was
/// given, so an answer never echoes what a client sent.
package enum AddWorkspaceError: Error, Equatable {
    /// Nothing is at the path (a symlink that leads nowhere included).
    case folderMissing
    /// Something is there, and it is not a folder (a symlink to a folder is one).
    case notAFolder
    /// The workspace already at that folder, found through a symlink too.
    case alreadyAWorkspace(UUID)
    /// The folder exists but no bookmark can be made of it.
    case unbookmarkable

    package var message: String {
        switch self {
        case .folderMissing: return "The folder does not exist."
        case .notAFolder: return "The path is not a folder."
        case .alreadyAWorkspace: return "The folder is already a workspace."
        case .unbookmarkable: return "The folder could not be added."
        }
    }
}

@MainActor
@Observable
package final class ProjectStore: SettingsPairSource {
    package private(set) var projects: [Project] = []
    /// The failures nobody waits for: the settings file unreadable at launch, a save on
    /// the `didSet` path that failed, a `wietty.json` that could not be rewritten for a
    /// caller with nobody to tell, and the reporting entry points (`openTerminal`,
    /// `activate`, `closeTerminal`, `restartTerminal`).
    package let notices = ServerNotices()

    package private(set) var gitInfo: [UUID: GitInfo] = [:]
    /// Per-workspace freshness cache: the passing results a `watch` check remembers
    /// against its file's hash, so an unchanged file skips re-running the command.
    /// Written by the scheduled pass, forgotten per check by `runCheckNow`. In memory
    /// only, like the results themselves, so it is rebuilt from launch.
    private var freshnessCache: [UUID: FreshnessCache] = [:]
    /// The cache rule the scheduled pass applies before it runs a check.
    private let freshnessRule = FreshnessService()
    /// Each workspace's scheduled pass of checks in flight. A pass runs in a task of
    /// its own, so a check that does not end (a pager waiting on a terminal that never
    /// gets input) holds up only the checks of its own workspace, never the scheduler.
    /// The token tells a pass from the one after it.
    @ObservationIgnored private var freshnessPasses: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    package private(set) var attention: Set<UUID> = [] {
        didSet {
            // Every path that clears a flag, in one place. There are a dozen of them
            // (activating, closing, restarting, renaming, removing a row), and a hook
            // on each would be a hook forgotten on the next one.
            let cleared = oldValue.subtracting(attention)
            if !cleared.isEmpty { events.emit(.attentionCleared(cleared)) }
        }
    }
    /// What the store did that the frontend has to react to: bells, notifications,
    /// program status and attention being cleared.
    ///
    /// One channel rather than the four optional closures this replaced. Delivery is
    /// synchronous and the events are values, which is what makes the four rules
    /// above survive a move into another process. See `StoreEventSink`.
    package let events = StoreEventSink()
    package private(set) var jobNames: [UUID: String] = [:]

    /// Live agent-reported tab titles, keyed by terminal id. Display-only and
    /// ephemeral (rebuilt from launch), mirroring `jobNames`.
    ///
    /// A `.title` event lands here rather than in `TerminalRef.label`, so a busy
    /// agent retitling constantly no longer mutates `projects`, re-renders the whole
    /// sidebar, and tears down an open workspace-card context menu. The persisted
    /// `label` stays the configured name; this is the name the row shows on top of
    /// it. Read through `displayName(for:)` for the sidebar and the serializers, or
    /// directly by `RemoteServer` when it hands the dictionary to `RemoteSessionList`.
    /// The bell/notification banners and the workspace settings list deliberately keep
    /// the configured `label` instead, so a notification's identity and the config view
    /// do not follow the live title. A `fixed_naming` row is never written here because
    /// `handle(.title)` ignores its reported title. Issue #60.
    package private(set) var liveLabels: [UUID: String] = [:]

    /// The program status records each row's terminal reported (`OSC 7501`), keyed
    /// by terminal id. Display only and ephemeral, like `jobNames`: a record
    /// describes a running program, and none survives a relaunch. An empty set is
    /// stored as no entry, so a row with nothing to show costs nothing.
    package private(set) var programStatus: [UUID: ProgramStatusRecords] = [:]
    /// The sessions that have sent at least one `OSC 7501` report. Under
    /// `.programStatus` their `OSC 9` and `OSC 777` are dropped, because the same
    /// agent sends both and would otherwise be announced twice. Keyed by session
    /// rather than row, so a restart, which is a different program, starts over.
    private var programStatusSessions: Set<String> = []
    /// When each row last posted a program status banner, for the rate limit.
    private var lastProgramStatusBanner: [UUID: ContinuousClock.Instant] = [:]
    /// How soon one row may post another program status banner. A program can
    /// change state as fast as it likes, and section 8 of the protocol asks for the
    /// effects a person notices to be rate limited. The row itself is never held
    /// back: only the banner.
    package static let programStatusBannerInterval: Duration = .seconds(2)
    /// Read for the banner rate limit. Injected so a test can move time by hand.
    private let now: @MainActor () -> ContinuousClock.Instant

    /// Terminal ids that are tracked locally but absent from the on-disk config
    /// (kept alive after an external removal). Cleared when the config is written.
    package private(set) var localOnlyTerminals: Set<UUID> = []

    /// The exact bytes last read from or written to each workspace's config file,
    /// used to ignore the app's own writes when the watcher fires.
    private var lastConfigData: [UUID: Data] = [:]

    /// Workspaces whose on-disk config differs from what the app last saw; drives
    /// the "config changed" affordance on the card.
    package private(set) var configChangedOnDisk: Set<UUID> = []

    /// The shell lines from each workspace's config file the user has agreed to run.
    ///
    /// Kept per workspace rather than globally, because agreeing to a line in a
    /// folder you trust is not agreeing to it everywhere. Lines rather than a hash of
    /// the file, so removing a row or renaming the workspace does not ask again: only
    /// a line nobody has seen can run something new. See `ConfigTrust`.
    package private(set) var approvedCommands: [UUID: Set<String>] = [:] {
        didSet {
            guard approvedCommands != oldValue else { return }
            persistSettings()
        }
    }

    /// The lines of each workspace's `wietty.json` that wait to be agreed to. A
    /// workspace with nothing pending has no key, and several can wait at once.
    package private(set) var pendingConfigApprovals: [UUID: [String]] = [:]

    /// The workspaces that have a `wietty.json`, kept here so that it is observable
    /// and answering costs no disk read.
    package private(set) var configSyncEnabled: Set<UUID> = []

    /// Why each workspace's `wietty.json` cannot be read, in words that name its
    /// folder. A workspace's own state: it is never an alert.
    package private(set) var configReadErrors: [UUID: String] = [:]

    private var watchers: [UUID: ConfigWatcher] = [:]

    /// One `.git` watcher per workspace, giving snappy local git feedback
    /// alongside the poll. Started for every workspace; a no-op for non-repos.
    private var gitWatchers: [UUID: GitDirWatcher] = [:]

    /// Foreground job names that mean "no agent running, just a shell".
    /// Confirmed/extended by the design spike (Task 0).
    package static let shellJobNames: Set<String> = [
        "zsh", "-zsh", "bash", "-bash", "fish", "-fish",
        "sh", "-sh", "tcsh", "-tcsh", "login", "dash", "-dash"
    ]

    package func isShell(_ jobName: String) -> Bool {
        Self.shellJobNames.contains(jobName)
    }

    /// The settings file this store reads and writes (`config`). Package for tests.
    package let configFile: WiettyConfigFile
    /// Every settings write goes through this, so the file keeps one order.
    package let settingsWriter: SettingsWriter

    /// The window's two settings a migrating launch found in the old `UserDefaults`
    /// (the bell sound and the sidebar's width), under their config names. Emitted until
    /// a write of `config` succeeds (the seed, or a later write of the run when the seed
    /// failed), so the window's move (`FrontendSettingsFile`) finds them in `config`;
    /// emptied by that write (`writeSettings`), so no later write emits them and they
    /// stay as lines the writer keeps and does not own.
    @ObservationIgnored private var migratedWindowPairs: [(key: String, value: String)] = []
    private let service: TerminalService
    private let gitProvider: GitInfoProviding
    package let processes: ProcessSupervisor
    package let testSupervisor: TestSupervisor
    package let checkSupervisor: CheckSupervisor
    // The old `UserDefaults` keys, read once during migration and then removed. Their
    // values now live in `~/.config/wietty/config`; see `SettingsKeys`.
    private let storageKey = "wietty.projects.bookmarks"
    /// Of a setting that no longer exists (see `SettingsKeys.retired`). Never read,
    /// only cleared with the others, so a migrating install does not keep it.
    private let retiredBadgeKey = "wietty.showWorkspaceBadge"
    private let bellSoundKey = "wietty.bellSound"
    private let intervalsKey = "wietty.checkIntervals"
    private let remoteEnabledKey = "wietty.remote.enabled"
    private let mcpPortKey = "wietty.mcpPort"
    private let remotePortKey = "wietty.remotePort"
    private let sidebarWidthKey = "wietty.sidebarWidth"
    private let agentsKey = "wietty.agents"
    private let approvedCommandsKey = "wietty.approvedCommands"

    /// Every old `UserDefaults` key this store migrated out of, cleared once the
    /// config file has been seeded so nothing reads them again. The remote token is a
    /// secret and is not managed here at all: `RemoteAccessToken` keeps it in a file of
    /// its own (`remote-token`) and leaves the old key where it was, so it is neither in
    /// this list nor ever written to the config file.
    private var migratedDefaultsKeys: [String] {
        [storageKey, retiredBadgeKey, bellSoundKey, intervalsKey, remoteEnabledKey,
         mcpPortKey, remotePortKey, sidebarWidthKey, agentsKey, approvedCommandsKey]
    }

    /// Guards `clearDeadSessions()` against running twice in one process.
    ///
    /// Not a `UserDefaults` flag: the wipe must run
    /// again on every real relaunch, since a fresh process again has no live
    /// PTYs for whatever the last run stored. What must not happen is a second
    /// run inside the same process. `store` is `@State` on `WiettyApp`, one
    /// level above the `Window` that hosts `ContentView`, so it outlives the
    /// window: closing and reopening "Wietty" recreates the view and re-fires
    /// its `.task` against the same store, while `GhosttyStack`'s surfaces (also
    /// `@State` at the app level) keep running underneath it. An unguarded
    /// second run would read those live rows' real session ids as stale
    /// leftovers and wipe them, orphaning their PTYs and making running
    /// terminals look closed. The other steps in that `.task` already survive
    /// re-entry on their own (`mcpHost == nil`, and the remote sync against what is
    /// already connected). This is that same protection for a step with no such
    /// check built in.
    private var deadSessionsClearedThisLaunch = false

    /// Where job names come from.
    ///
    /// Injected rather than reached for: the answer needs a live `GhosttyService`,
    /// and this store is built before one exists and is exercised in tests without
    /// one. libghostty pushes a terminal's title and its bell through the action
    /// callback but says nothing about its foreground command, so that has to be
    /// asked for. The poll is cheap: one `tcgetpgrp` on the master fd plus one name
    /// lookup per live terminal, with no fork.
    private let jobEvents: @MainActor () -> [MonitorEvent]

    /// Allowed range for the configurable server ports (unprivileged, valid TCP).
    package static let portRange = 1024...65535
    private var refreshTask: Task<Void, Never>?
    private var schedule = CheckSchedule()

    /// While true, a setting's `didSet` does not write: `saveChange` makes one write for
    /// the whole change and keeps it only when that write happened.
    private var holdsSaves = false

    /// Cached owner/repo per workspace, set by the gitSync check and read by the
    /// pullRequest/ciChecks checks (and the issue/PR URL composition) so those
    /// checks do not need to re-derive it themselves.
    private var ownerRepo: [UUID: (String?, String?)] = [:]

    /// Which sequence a program's banners come from. Persisted, and applied to the
    /// next event rather than needing a restart.
    package var notificationSource: NotificationSource {
        didSet {
            guard notificationSource != oldValue else { return }
            persistSettings()
        }
    }

    /// Tier durations (seconds) for periodic checks. Clamped to valid ranges and
    /// persisted. Changing it takes effect on the next scheduler tick.
    package var checkIntervals: CheckIntervals {
        didSet {
            let clamped = checkIntervals.clamped()
            if clamped != checkIntervals { checkIntervals = clamped; return } // re-enter with clamped value
            guard checkIntervals != oldValue else { return }
            persistSettings()
        }
    }

    /// Whether the opt-in LAN remote terminal server runs. Off by default and
    /// persisted. `CoreServers` starts and stops `RemoteServer` as it changes.
    package var remoteEnabled: Bool {
        didSet {
            guard remoteEnabled != oldValue else { return }
            persistSettings()
        }
    }

    /// Port for the loopback MCP server. Clamped to `portRange` and persisted.
    /// `CoreServers` restarts the MCP host on it when it changes.
    package var mcpPort: Int {
        didSet {
            let clamped = Self.clampPort(mcpPort)
            if clamped != mcpPort { mcpPort = clamped; return }
            guard mcpPort != oldValue else { return }
            persistSettings()
        }
    }

    /// Port for the LAN remote terminal server. Clamped to `portRange` and
    /// persisted. `CoreServers` makes a new server on it when it changes while
    /// remote access is on.
    package var remotePort: Int {
        didSet {
            let clamped = Self.clampPort(remotePort)
            if clamped != remotePort { remotePort = clamped; return }
            guard remotePort != oldValue else { return }
            persistSettings()
        }
    }

    /// Lines of history each terminal's screen model keeps (`TerminalScrollback`).
    ///
    /// Here and not in `UIPreferences`, by the rule that sorted the others: it
    /// decides how much history the server holds and sends a viewer that attaches,
    /// whether or not a frontend is attached. Read by `GhosttyService.open`, so it applies
    /// to terminals opened after a change.
    package var scrollbackLines: Int {
        didSet {
            let clamped = TerminalScrollback.clamped(scrollbackLines)
            if clamped != scrollbackLines { scrollbackLines = clamped; return }
            guard scrollbackLines != oldValue else { return }
            persistSettings()
        }
    }

    package var agents: [AgentDefinition] {
        didSet {
            guard agents != oldValue else { return }
            // Reported rather than dropped on failure (see `persistSettings`): silence
            // leaves the list on screen and the list on disk disagreeing, with the
            // agent the user just added present in the menu now and gone next launch.
            persistSettings()
        }
    }

    // MARK: Changes that are saved before they are kept

    /// What `saveChange` puts back when the file cannot be written.
    private struct SettingsSnapshot: Equatable {
        var scrollbackLines: Int
        var checkIntervals: CheckIntervals
        var notificationSource: NotificationSource
        var remoteEnabled: Bool
        var remotePort: Int
        var mcpPort: Int
        var agents: [AgentDefinition]
    }

    private var settingsSnapshot: SettingsSnapshot {
        SettingsSnapshot(scrollbackLines: scrollbackLines, checkIntervals: checkIntervals,
                         notificationSource: notificationSource, remoteEnabled: remoteEnabled,
                         remotePort: remotePort, mcpPort: mcpPort, agents: agents)
    }

    /// Runs `mutate` through the properties (so their clamping holds), then writes the
    /// file once. When nothing changed there is no write. When the write fails every
    /// property goes back to what it was and `.writeFailed` is thrown: the control
    /// channel answers a client, so a failure must not also be left on the screen as a
    /// notice for a change that did not happen. Nothing here raises one: while
    /// `holdsSaves` is true a property's `didSet` does not reach `persistSettings`'s
    /// write, and the one write made here reports only by its result, so `notices` is
    /// left as it was without being restored.
    private func saveChange(_ mutate: () -> Void) throws {
        let before = settingsSnapshot
        holdsSaves = true
        defer { holdsSaves = false }
        mutate()
        guard settingsSnapshot != before else { return }
        guard writeSettings() else {
            let s = before
            scrollbackLines = s.scrollbackLines
            checkIntervals = s.checkIntervals
            notificationSource = s.notificationSource
            remoteEnabled = s.remoteEnabled
            remotePort = s.remotePort
            mcpPort = s.mcpPort
            agents = s.agents
            throw SettingsEditError.writeFailed
        }
    }

    /// Applies every field of `change` that is not nil and saves, or keeps nothing.
    package func applySettings(_ change: SettingsChange) throws {
        try saveChange {
            if let v = change.scrollbackLines { scrollbackLines = v }
            if change.fast != nil || change.normal != nil || change.slow != nil {
                var intervals = checkIntervals
                if let v = change.fast { intervals.fast = v }
                if let v = change.normal { intervals.normal = v }
                if let v = change.slow { intervals.slow = v }
                checkIntervals = intervals
            }
            if let v = change.notificationSource { notificationSource = v }
            if let v = change.remoteEnabled { remoteEnabled = v }
            if let v = change.remotePort { remotePort = v }
            if let v = change.mcpPort { mcpPort = v }
        }
    }

    /// Appends an agent and answers its id. Trims nothing: the name and the command are
    /// stored as given, and only an empty one (after trimming, as `isValid` reads it)
    /// is refused.
    @discardableResult
    package func createAgent(name: String, command: String, defaultArguments: String) throws -> UUID {
        let agent = AgentDefinition(name: name, command: command, defaultArguments: defaultArguments)
        try Self.requireValid(agent)
        try saveChange { agents.append(agent) }
        return agent.id
    }

    /// Applies the fields that are not nil to the agent with `id`.
    package func updateAgent(id: UUID, name: String?, command: String?, defaultArguments: String?) throws {
        guard let index = agents.firstIndex(where: { $0.id == id }) else { throw SettingsEditError.unknownAgent }
        var agent = agents[index]
        if let name { agent.name = name }
        if let command { agent.command = command }
        if let defaultArguments { agent.defaultArguments = defaultArguments }
        try Self.requireValid(agent)
        try saveChange { agents[index] = agent }
    }

    /// Moves the agent so it stands at `to` after the move.
    package func moveAgent(id: UUID, to: Int) throws {
        guard let from = agents.firstIndex(where: { $0.id == id }) else { throw SettingsEditError.unknownAgent }
        guard agents.indices.contains(to) else { throw SettingsEditError.badPosition }
        guard from != to else { return }
        try saveChange {
            let agent = agents.remove(at: from)
            agents.insert(agent, at: to)
        }
    }

    package func deleteAgent(id: UUID) throws {
        guard agents.contains(where: { $0.id == id }) else { throw SettingsEditError.unknownAgent }
        try saveChange { agents.removeAll { $0.id == id } }
    }

    private static func requireValid(_ agent: AgentDefinition) throws {
        // `isValid` is the rule; the name is looked at first only to say which half failed.
        if agent.displayName.isEmpty { throw SettingsEditError.emptyName }
        if !agent.isValid { throw SettingsEditError.emptyCommand }
    }

    /// The groups a workspace can be filed under, in the order they are shown.
    /// Persisted like the agents, and edited over the control channel (`group.*`),
    /// from a section's Manage groups… sheet on any client. Empty on a fresh install
    /// and never seeded, so the sidebar shows every workspace until the user makes a
    /// group.
    package var groups: [WorkspaceGroup] {
        didSet {
            guard groups != oldValue else { return }
            persistSettings()
        }
    }

    /// Appends a group to the end of the list. No production caller since the
    /// groups moved onto the control channel (`createGroup(named:)` is the
    /// dispatcher's); kept for the tests that build a store's groups with it.
    package func addGroup(_ group: WorkspaceGroup) {
        groups.append(group)
    }

    /// Reorders the group list by offsets. No production caller since Settings lost
    /// its groups list (`moveGroup(id:before:)` is the dispatcher's); kept for the
    /// tests that use it.
    package func moveGroup(fromOffsets: IndexSet, toOffset: Int) {
        groups.move(fromOffsets: fromOffsets, toOffset: toOffset)
    }

    /// Replaces the group with the same id, and does nothing when there is none, so
    /// an edit of a deleted group does not put it back. No production caller since
    /// Settings lost its groups list (`renameGroup(id:to:)` is the dispatcher's);
    /// kept for the tests that use it.
    package func updateGroup(_ group: WorkspaceGroup) {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        groups[index] = group
    }

    /// Makes a group and appends it to the list. The name is taken as given: a
    /// caller that must refuse a blank one (the control channel's `group.create`)
    /// does so before calling.
    @discardableResult
    package func createGroup(named name: String) -> WorkspaceGroup {
        let group = WorkspaceGroup(name: name)
        groups.append(group)
        return group
    }

    /// Renames the group with this id. False when there is none.
    package func renameGroup(id: UUID, to name: String) -> Bool {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return false }
        groups[index].name = name
        return true
    }

    /// Moves a group in front of another, or to the end when `before` is nil. False
    /// when either id names no group. A group moved in front of itself stays where
    /// it is, and that is not a failure: it is where it was asked to be.
    package func moveGroup(id: UUID, before: UUID?) -> Bool {
        guard let from = groups.firstIndex(where: { $0.id == id }) else { return false }
        var reordered = groups
        if let before {
            guard groups.contains(where: { $0.id == before }) else { return false }
            guard before != id else { return true }
            let group = reordered.remove(at: from)
            // Present: checked above, and only `id`, which is not `before`, was removed.
            let to = reordered.firstIndex(where: { $0.id == before })!
            reordered.insert(group, at: to)
        } else {
            reordered.append(reordered.remove(at: from))
        }
        // One assignment, so one write and one observed change.
        groups = reordered
        return true
    }

    /// What `selected-group` holds, which is not always what `selectedGroupId`
    /// answers. A stored property so that `@Observable` tracks it: the control
    /// channel's state reads the selection inside observation tracking, and a change
    /// of the filter alone has to be sent.
    private var storedSelectedGroupId: UUID?

    /// The group whose workspaces the sidebar shows, or nil for "All".
    ///
    /// Resolved against the groups that exist on every read, so an id no group
    /// answers to (a hand edited file, a group removed by an older build) reads as
    /// "All" rather than hiding every workspace. Written to the file as the resolved
    /// value, so such an id leaves the file on the next write.
    ///
    /// The store's since the control channel can change it: before, it was
    /// `UIPreferences`', which a client of the channel cannot reach. The key and its
    /// meaning are unchanged, so a file the old code wrote loads the same selection.
    package var selectedGroupId: UUID? {
        get {
            guard let stored = storedSelectedGroupId,
                  groups.contains(where: { $0.id == stored }) else { return nil }
            return stored
        }
        set {
            guard newValue != storedSelectedGroupId else { return }
            storedSelectedGroupId = newValue
            persistSettings()
        }
    }

    /// Removes a group and unfiles every workspace that was in it, so no workspace
    /// keeps an id no group answers to. Clears the active selection too when it was
    /// this group, rather than filtering every workspace away against one that is
    /// gone, and clears the stored id rather than only resolving it away, so a group
    /// that came back with that id would not bring the filter back with it.
    package func removeGroup(id: UUID) {
        if storedSelectedGroupId == id { storedSelectedGroupId = nil }
        groups.removeAll { $0.id == id }
        for index in projects.indices where projects[index].groupId == id {
            projects[index].groupId = nil
        }
        save()
    }

    /// Files a workspace under a group, or unfiles it when `groupId` is nil. No
    /// production caller since the Edit workspace page lost its group picker
    /// (`setGroup(of:to:)` is the dispatcher's); kept for the tests that use it.
    package func assignGroup(_ project: Project, to groupId: UUID?) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        guard projects[index].groupId != groupId else { return }
        projects[index].groupId = groupId
        save()
    }

    /// Files the workspace with this id under a group, or unfiles it when `groupId`
    /// is nil. False when the workspace is unknown or `groupId` names no group, so
    /// no workspace is ever filed under an id no group answers to.
    package func setGroup(of id: UUID, to groupId: UUID?) -> Bool {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return false }
        if let groupId, !groups.contains(where: { $0.id == groupId }) { return false }
        guard projects[index].groupId != groupId else { return true }
        projects[index].groupId = groupId
        save()
        return true
    }

    /// The stored list, or the seed when nothing has ever been stored.
    ///
    /// The distinction matters: seeding on an empty list rather than on an absent
    /// key would put Claude back on the launch after the last entry was deleted,
    /// which reads as a delete that did not work. An unreadable list is stored data
    /// too, so it is not the seed either: reseeding there hands back an agent the
    /// user did not ask for and the next edit writes it over what was stored.
    ///
    /// Entry by entry, so one bad entry costs that entry rather than the list, and
    /// only entries that could actually start something are kept.
    private static func loadAgents(_ defaults: UserDefaults?, key: String) -> [AgentDefinition] {
        guard let data = defaults?.data(forKey: key) else { return [.claude] }
        let stored = (try? JSONDecoder().decode([FailableAgentDefinition].self, from: data)) ?? []
        return stored.compactMap(\.agent).filter(\.isValid)
    }

    /// The shared secret required on every remote request and socket.
    package let remoteToken: RemoteAccessToken

    /// Last error from starting the remote server (e.g. the port is in use), or
    /// nil when it started cleanly. Shown in Settings; not persisted.
    package var remoteStartupError: String?

    /// Where the MCP server is, mirrored from `MCPServerHost` so the status bar and
    /// Settings can show it (a failure carries its reason, e.g. the port is in
    /// use). Not persisted.
    package var mcpStatus: MCPServerStatus = .stopped

    private static func clampPort(_ port: Int) -> Int {
        min(max(port, portRange.lowerBound), portRange.upperBound)
    }

    /// The old workspace record, kept only to decode what earlier builds wrote to
    /// `UserDefaults` so it can be migrated into the config file. Nothing encodes it
    /// anymore; it is `Decodable`, not `Codable`.
    private struct StoredProject: Decodable {
        let id: UUID
        let bookmark: Data
        let terminals: [TerminalRef]
        let terminalSeq: Int
        let claudeSeq: Int
        let displayName: String?
        let windowId: String?
        let collapsed: Bool

        private enum CodingKeys: String, CodingKey {
            case id, bookmark, terminals, terminalSeq, claudeSeq, displayName, windowId, collapsed
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Legacy records predate persisted ids; mint one so workspace ids
            // are stable from this launch onward.
            id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            bookmark = try container.decode(Data.self, forKey: .bookmark)
            terminals = try container.decode([TerminalRef].self, forKey: .terminals)
            terminalSeq = try container.decode(Int.self, forKey: .terminalSeq)
            claudeSeq = try container.decodeIfPresent(Int.self, forKey: .claudeSeq) ?? 0
            // Absent in every record written before workspaces could be renamed,
            // which is why it decodes optionally rather than requiring a migration.
            displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
            windowId = try container.decodeIfPresent(String.self, forKey: .windowId)
            collapsed = try container.decodeIfPresent(Bool.self, forKey: .collapsed) ?? false
        }
    }

    /// Where the user-facing settings live now, keyed to `defaults` so isolation
    /// carries over. Production hands the standard defaults and gets the real file at
    /// `~/.config/wietty/config`; a test that isolates its defaults gets a config file
    /// isolated the same way, so two stores built with one defaults share one file
    /// (settings-round-trip tests rely on that), and two built with different defaults
    /// do not.
    ///
    /// The isolation directory is stamped into `defaults` on first use, not derived
    /// from the instance's address: a freed `UserDefaults` can be reallocated at the
    /// same address, so an address-derived path would let one test read the file
    /// another test left behind. A stored id is unique per suite and stable for as
    /// long as that suite exists.
    ///
    /// Under a test host the directory lives in `TestHost.sandbox`, which is emptied as
    /// each run starts, so these do not pile up in the temporary directory.
    private static func defaultConfig(for defaults: UserDefaults) -> WiettyConfigFile {
        guard defaults !== TestHost.defaults else { return WiettyConfigFile() }
        let markerKey = "wietty.isolatedConfigDir"
        let id = defaults.string(forKey: markerKey) ?? {
            let fresh = UUID().uuidString
            defaults.set(fresh, forKey: markerKey)
            return fresh
        }()
        // Under a test host the directory goes inside the sandbox, which is emptied as
        // each run starts. Directly in the temporary directory nothing removed them:
        // about 380 per run, 65,000 entries over time. Outside a test host a
        // non standard `defaults` is still possible (a caller handing its own suite), so
        // that case keeps the temporary directory.
        let base = TestHost.isActive
            ? TestHost.sandbox.appendingPathComponent("settings-\(id)")
            : FileManager.default.temporaryDirectory.appendingPathComponent("wietty-settings-\(id)")
        return WiettyConfigFile(url: base.appendingPathComponent("config"))
    }

    package init(
        defaults: UserDefaults = TestHost.defaults,
        config: WiettyConfigFile? = nil,
        legacyDefaults: Bool = true,
        service: TerminalService,
        jobEvents: @escaping @MainActor () -> [MonitorEvent] = { [] },
        gitProvider: GitInfoProviding = GitInfoService(),
        processSupervisor: ProcessSupervisor = ProcessSupervisor(),
        testSupervisor: TestSupervisor = TestSupervisor(),
        checkSupervisor: CheckSupervisor = CheckSupervisor(),
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        let file = config ?? Self.defaultConfig(for: defaults)
        self.configFile = file
        self.settingsWriter = SettingsWriter(file: file)
        self.service = service
        self.jobEvents = jobEvents
        self.now = now
        self.gitProvider = gitProvider
        self.processes = processSupervisor
        self.testSupervisor = testSupervisor
        self.checkSupervisor = checkSupervisor
        // The secret has a file of its own beside the config, which never holds it.
        // Older builds kept it in `UserDefaults`, read only when `legacyDefaults` says so.
        self.remoteToken = RemoteAccessToken(
            file: file.url.deletingLastPathComponent().appendingPathComponent(RemoteAccessToken.fileName),
            legacy: legacyDefaults ? defaults : nil)

        // The file is the source of truth once it exists. Its absence means the first
        // launch since settings moved here (or a fresh install, or the user deleted
        // it), and only then are the old `UserDefaults` keys read, to migrate them, and
        // only when `legacyDefaults` allows it.
        //
        // A read that throws is a file that is present but unreadable (bad encoding, a
        // partial write, a permission change). It is treated as neither of those: the
        // settings load as their defaults so the app still opens, but nothing is
        // migrated over it and nothing is written back (`settingsPersistable` stays
        // false), so a corrupt or half-written file is left for the user to fix rather
        // than silently overwritten with defaults, taking every workspace with it.
        let fileExisted = FileManager.default.fileExists(atPath: configFile.url.path)
        let cfg: [String: String]
        let readError: Error?
        do {
            cfg = try configFile.read()
            readError = nil
        } catch {
            cfg = [:]
            readError = error
        }
        // Read from the file (empty means defaults) whenever there is a file, readable
        // or not; migrate from `UserDefaults` only when there is genuinely no file.
        let migrating = !fileExisted && readError == nil
        // Where the old keys are read from while migrating. Nil when the caller said not
        // to read them (`legacyDefaults`): the store then starts as a fresh install, and
        // no old key is removed.
        let old: UserDefaults? = legacyDefaults ? defaults : nil

        // The window's two settings that lived in `UserDefaults` go into the seed
        // write below, because the migration removes those keys once it has seeded
        // the file, and the window reads its settings from `config` when it has no
        // file of its own yet (`FrontendSettingsFile`).
        var windowPairs: [(key: String, value: String)] = []
        if migrating {
            if let sound = old?.string(forKey: bellSoundKey) {
                windowPairs.append((SettingsKeys.bellSound, sound))
            }
            let storedWidth = old?.double(forKey: sidebarWidthKey) ?? 0
            if storedWidth != 0 { windowPairs.append((SettingsKeys.sidebarWidth, String(storedWidth))) }
        }
        self.migratedWindowPairs = windowPairs

        if !migrating {
            self.notificationSource = NotificationSource(stored: cfg[SettingsKeys.notificationSource] ?? "")
            self.checkIntervals = Self.intervals(from: cfg)
            self.remoteEnabled = cfg[SettingsKeys.remoteEnabled] == "true"
            self.mcpPort = Self.port(cfg[SettingsKeys.mcpPort], default: MCPServerHost.defaultPort)
            self.remotePort = Self.port(cfg[SettingsKeys.remotePort], default: RemoteServer.defaultPort)
            self.scrollbackLines = Self.scrollback(cfg[SettingsKeys.scrollbackLines])
            self.agents = Self.agents(from: cfg)
            self.approvedCommands = Self.approvals(from: cfg)
            self.groups = Self.groups(from: cfg)
            // The line `UIPreferences` used to write: same key, same meaning.
            self.storedSelectedGroupId = cfg[SettingsKeys.selectedGroup].flatMap { UUID(uuidString: $0) }
        } else {
            // New with the file: no build wrote it to `UserDefaults`.
            self.notificationSource = .desktopNotifications
            if let arr = old?.array(forKey: intervalsKey) as? [Int], arr.count == 3 {
                self.checkIntervals = CheckIntervals(fast: arr[0], normal: arr[1], slow: arr[2]).clamped()
            } else {
                self.checkIntervals = .default
            }
            self.remoteEnabled = old?.bool(forKey: remoteEnabledKey) ?? false
            let storedMCPPort = old?.integer(forKey: mcpPortKey) ?? 0
            self.mcpPort = storedMCPPort == 0 ? MCPServerHost.defaultPort : Self.clampPort(storedMCPPort)
            let storedRemotePort = old?.integer(forKey: remotePortKey) ?? 0
            self.remotePort = storedRemotePort == 0 ? RemoteServer.defaultPort : Self.clampPort(storedRemotePort)
            // New with the file: no build wrote it to `UserDefaults`.
            self.scrollbackLines = TerminalScrollback.defaultLines
            self.agents = Self.loadAgents(old, key: agentsKey)
            let storedApprovals = old?.dictionary(forKey: approvedCommandsKey) as? [String: [String]] ?? [:]
            self.approvedCommands = storedApprovals.reduce(into: [UUID: Set<String>]()) {
                guard let id = UUID(uuidString: $1.key) else { return }
                $0[id] = Set($1.value)
            }
            // Groups arrive with the config file: no build wrote them to `UserDefaults`,
            // so a migrating install starts with none.
            self.groups = []
        }

        // Registered before anything can write. The writer's one source.
        settingsWriter.add(self)

        // Loads workspaces (from the file, or by migrating the old bookmarks) and
        // reconciles every one that has a `wietty.json`, which needs the approvals
        // read just above.
        load(cfg: cfg, migrating: migrating, from: old)

        if let readError {
            // Present but unreadable: refuse to write until the next launch reads it
            // cleanly, and say so. A notice is the store's usual channel and is
            // shown as an alert by `ContentView`.
            settingsWriter.isPersistable = false
            notices.raise("Could not read \(configFile.url.path): \(readError.localizedDescription). "
                + "The file was left untouched; fix or remove it, then relaunch.")
        } else if migrating {
            // Seed the file from the migrated values on the first launch, then drop the
            // old keys so nothing reads them again. Done after `load()` so the seed
            // write includes the workspaces it just migrated. The keys are removed only
            // if that write succeeded: a failed seed must stay repeatable, not destroy
            // the only remaining copy.
            if persistSettings(), let old {
                for key in migratedDefaultsKeys { old.removeObject(forKey: key) }
            }
        }

        // Read once now, so a token that cannot be saved is said at launch rather than
        // on the first remote request.
        _ = remoteToken.value
        if remoteToken.saveFailed { notices.raise(Self.tokenSaveFailed) }
    }

    /// The notice for a remote access token whose file could not be written: it then
    /// lives for this run only.
    private static let tokenSaveFailed = "Could not save the remote access token."

    // MARK: - Reading settings from the config file

    private static func intervals(from cfg: [String: String]) -> CheckIntervals {
        guard let f = cfg[SettingsKeys.checkIntervalFast].flatMap(Int.init),
              let n = cfg[SettingsKeys.checkIntervalNormal].flatMap(Int.init),
              let s = cfg[SettingsKeys.checkIntervalSlow].flatMap(Int.init) else { return .default }
        return CheckIntervals(fast: f, normal: n, slow: s).clamped()
    }

    private static func port(_ value: String?, default fallback: Int) -> Int {
        guard let value, let port = Int(value), port != 0 else { return fallback }
        return clampPort(port)
    }

    /// The `agent.N.*` entries, in index order, keeping only the ones that could
    /// actually start something (`isValid`). No seed here: a file that exists is a
    /// full snapshot, so no agents means the list is empty on purpose. Seeding only
    /// happens when migrating, via `loadAgents`.
    /// The scrollback limit a config line holds. A file without the line, which is
    /// every file written before the setting existed, means the default, and so
    /// does a value that is not a number. A number outside the range is brought
    /// into it rather than refused, the way a port is.
    private static func scrollback(_ value: String?) -> Int {
        guard let value, let lines = Int(value) else { return TerminalScrollback.defaultLines }
        return TerminalScrollback.clamped(lines)
    }

    private static func agents(from cfg: [String: String]) -> [AgentDefinition] {
        var result: [AgentDefinition] = []
        var index = 0
        while let name = cfg["\(SettingsKeys.agentPrefix)\(index).name"] {
            let agent = AgentDefinition(
                name: name,
                command: cfg["\(SettingsKeys.agentPrefix)\(index).command"] ?? "",
                defaultArguments: cfg["\(SettingsKeys.agentPrefix)\(index).args"] ?? ""
            )
            if agent.isValid { result.append(agent) }
            index += 1
        }
        return result
    }

    /// The `group.N.*` entries, in index order, keeping only the ones with a name to
    /// show. Like the agents, no seed: a file that exists is a full snapshot, so no
    /// entries means the list is empty on purpose.
    private static func groups(from cfg: [String: String]) -> [WorkspaceGroup] {
        var result: [WorkspaceGroup] = []
        var index = 0
        while let stored = cfg["\(SettingsKeys.groupPrefix)\(index).id"] {
            let name = cfg["\(SettingsKeys.groupPrefix)\(index).name"] ?? ""
            index += 1
            // A group id is a cross-reference target: a workspace (`Project.groupId`)
            // and the active selection (`selected-group`) point at it. Minting a fresh
            // id for an unparseable one would silently detach every workspace filed
            // under it, so a malformed entry is dropped, the way a blank-named one is.
            guard let id = UUID(uuidString: stored) else { continue }
            let group = WorkspaceGroup(id: id, name: name)
            if group.isValid { result.append(group) }
        }
        return result
    }

    /// The `approved.<uuid>.N` entries, grouped back by workspace id. The key after
    /// the prefix is `<uuid>.<n>`, and a uuid has no dots, so the last dot splits the
    /// index off.
    private static func approvals(from cfg: [String: String]) -> [UUID: Set<String>] {
        var result: [UUID: Set<String>] = [:]
        for (key, value) in cfg where key.hasPrefix(SettingsKeys.approvedPrefix) {
            let rest = key.dropFirst(SettingsKeys.approvedPrefix.count)
            guard let dot = rest.lastIndex(of: "."),
                  let id = UUID(uuidString: String(rest[..<dot])) else { continue }
            result[id, default: []].insert(value)
        }
        return result
    }

    /// Adds a folder as a workspace and returns it, or throws why it would not.
    ///
    /// Checked in this order: something is at the path, it is a folder (a symlink to
    /// one is), no workspace is at that folder already, and a bookmark can be made of
    /// it. The workspace keeps the standardized path it was given, as before; the
    /// duplicate check compares folders with their symlinks resolved, because
    /// standardizing a path does not resolve a symlink, and a folder named through
    /// one is still the folder a workspace has.
    @discardableResult
    package func addProject(url: URL) throws -> Project {
        let standardized = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        // `fileExists` follows a symlink, so one to a folder is a folder and one that
        // leads nowhere is missing.
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory) else {
            throw AddWorkspaceError.folderMissing
        }
        guard isDirectory.boolValue else { throw AddWorkspaceError.notAFolder }
        if let existing = workspace(atFolder: standardized) {
            throw AddWorkspaceError.alreadyAWorkspace(existing.id)
        }
        guard (try? standardized.bookmarkData(
            options: [], includingResourceValuesForKeys: nil, relativeTo: nil
        )) != nil else { throw AddWorkspaceError.unbookmarkable }
        let added = Project(url: standardized)
        projects.append(added)
        save()
        if ConfigFile.exists(in: added.url) {
            setConfigSync(true, for: added.id)
            reconcileWithFile(added.id)
            startWatching(added)
        }
        startGitWatching(added)
        // Read back rather than returning `added`: reconciling with a `wietty.json`
        // may have scaffolded its rows already.
        return projects.first(where: { $0.id == added.id }) ?? added
    }

    /// The workspace whose folder this is, by its standardized path or with every
    /// symlink on both sides resolved.
    package func workspace(atFolder url: URL) -> Project? {
        let standardized = url.standardizedFileURL
        let resolved = standardized.resolvingSymlinksInPath().path
        return projects.first {
            let folder = $0.url.standardizedFileURL
            return folder.path == standardized.path || folder.resolvingSymlinksInPath().path == resolved
        }
    }

    /// Every workspace's id by its folder with each symlink resolved, which is how
    /// `workspace(atFolder:)` compares. Resolved once per workspace here, so a caller that
    /// marks many folders (`fs.list`) resolves each folder once and looks it up in this
    /// map. Two workspaces on one folder: the first in sidebar order is the one named.
    package func workspacesByResolvedPath() -> [String: UUID] {
        var map: [String: UUID] = [:]
        for project in projects {
            let key = project.url.standardizedFileURL.resolvingSymlinksInPath().path
            if map[key] == nil { map[key] = project.id }
        }
        return map
    }

    /// Removes a workspace and everything the store keeps for it.
    ///
    /// Its terminals go the same way a row removed on its own does: left alone
    /// where the user can still reach them, closed where this app was the only way
    /// to. See `releaseOrphaned`. Removing a workspace is the worse case of the two,
    /// because it takes every row at once.
    package func remove(_ project: Project) {
        let terminalIds = project.terminals.map(\.id)
        // From the stored copy, not from the argument: a view holding a `Project`
        // from before a terminal opened would name a row with no session id and
        // orphan the terminal that row had by then acquired.
        let rows = projects.first(where: { $0.id == project.id })?.terminals ?? project.terminals
        releaseOrphaned(rows.map(\.sessionId))
        projects.removeAll { $0.id == project.id }
        gitInfo[project.id] = nil
        freshnessPasses.removeValue(forKey: project.id)?.task.cancel()
        freshnessCache[project.id] = nil
        for id in terminalIds {
            jobNames[id] = nil
            forgetProgramStatus(id)
            attention.remove(id)
        }
        stopWatching(project.id)
        stopGitWatching(project.id)
        processes.removeWorkspace(project.id)
        testSupervisor.removeWorkspace(project.id)
        checkSupervisor.removeWorkspace(project.id)
        lastConfigData[project.id] = nil
        configChangedOnDisk.remove(project.id)
        setConfigSync(false, for: project.id)
        setPendingConfigApproval(nil, for: project.id)
        setConfigReadError(nil, for: project.id)
        schedule.forget(projectId: project.id)
        ownerRepo[project.id] = nil
        save()
    }

    package func move(fromOffsets: IndexSet, toOffset: Int) {
        projects.move(fromOffsets: fromOffsets, toOffset: toOffset)
        save()
    }

    package func move(id: UUID, before targetId: UUID) {
        guard id != targetId,
              let from = projects.firstIndex(where: { $0.id == id }),
              projects.contains(where: { $0.id == targetId }) else { return }
        let item = projects.remove(at: from)
        guard let insertAt = projects.firstIndex(where: { $0.id == targetId }) else { return }
        projects.insert(item, at: insertAt)
        save()
    }

    package func moveToEnd(id: UUID) {
        guard let from = projects.firstIndex(where: { $0.id == id }),
              from != projects.count - 1 else { return }
        let item = projects.remove(at: from)
        projects.append(item)
        save()
    }

    /// Moves a workspace in front of another, or to the end when `before` is nil.
    /// False when either id names no workspace. Moved in front of itself it stays
    /// where it is, which is not a failure: two clients dragging at once must not
    /// get an error for a move that already happened.
    package func moveWorkspace(id: UUID, before: UUID?) -> Bool {
        guard projects.contains(where: { $0.id == id }) else { return false }
        if let before {
            guard projects.contains(where: { $0.id == before }) else { return false }
            move(id: id, before: before)
        } else {
            moveToEnd(id: id)
        }
        return true
    }

    package func openTerminal(for project: Project) async {
        await openSession(for: project, kind: .terminal)
    }

    package func openClaude(for project: Project) async {
        await openSession(for: project, kind: .claude)
    }

    /// Opens a row for one of the configured agents and returns it, throwing what
    /// `openSessionThrowing` throws.
    ///
    /// An agent row in every other respect: same kind, same numbering, same glyph.
    /// What it carries of its own is the line to type, because that is the one thing
    /// the kind cannot answer once there is more than one agent.
    ///
    /// - Parameter arguments: what "Add Agent with args" collected, or nil for the
    ///   agent's defaults.
    /// - Parameter show: whether the open asks a frontend to show the new terminal.
    ///   The control channel's dispatcher passes false.
    @discardableResult
    package func openAgentThrowing(_ agent: AgentDefinition, arguments: String? = nil,
                                   for project: Project, show: Bool = true) async throws -> TerminalRef {
        try await openSessionThrowing(for: project, kind: .claude,
                                      agent: (name: agent.displayName,
                                              line: agent.launchCommand(arguments: arguments)),
                                      show: show)
    }

    /// The one way a row is ever started: a plain shell, with the row's command
    /// typed into it.
    ///
    /// Every path goes through here (opening a row, clicking one whose terminal is
    /// gone, restarting one) because they were three copies of the same three
    /// lines and the copies drifted. Fixing only the first left clicking a dead
    /// agent row broken, which is the common case rather than the rare one.
    ///
    /// Never `service.open(command:)`, which makes the command BE the shell, and
    /// that is wrong twice. A shell running `-c` is not interactive, so it never
    /// reads `.zshrc`, which is where a normal setup puts its PATH additions: the
    /// agent was not found, the child exited 127 in milliseconds, the reap unlinked
    /// its relay socket, and the surface's helper reported "this terminal is gone"
    /// with nothing pointing at a PATH. And a command that exits takes its pty with
    /// it, leaving a dead surface; a shell outlives its command, so the row falls
    /// back to a prompt and can be used or restarted.
    ///
    /// The line is the row's own or the kind's, never a caller's, so no caller can
    /// hand one to `open` again.
    ///
    /// The service shows nothing. A client is told to show a terminal by its row's
    /// id, so each caller that was asked to show raises `StoreEvent.showTerminal`
    /// itself, once the row holds the new session.
    ///
    /// - Parameter command: the row's stored line (`TerminalRef.command`), or nil for
    ///   a row that runs whatever its kind runs.
    private func openShell(folder: URL, existingWindowId: String?,
                           kind: TerminalKind, command: String? = nil) async throws -> TerminalHandle {
        let handle = try await service.open(folder: folder, existingWindowId: existingWindowId,
                                            command: nil)
        if let line = command ?? Self.command(for: kind) {
            try await service.send(sessionId: handle.sessionId, text: line + "\n")
        }
        return handle
    }

    /// What a row types into its shell: its own line if it has one, else whatever
    /// its kind runs.
    package static func command(for ref: TerminalRef) -> String? {
        ref.command ?? command(for: ref.kind)
    }

    /// What a row of this kind types into its shell, and nil for a plain terminal,
    /// whose shell is the terminal. Claude rather than an agent from the list: a row
    /// with no line of its own predates the list, or came from a `wietty.json`, and
    /// both of those are Claude rows.
    package static func command(for kind: TerminalKind) -> String? {
        switch kind {
        case .terminal: return nil
        case .claude: return "claude"
        }
    }

    private func openSession(for project: Project, kind: TerminalKind,
                             agent: (name: String, line: String)? = nil) async {
        do {
            _ = try await openSessionThrowing(for: project, kind: kind, agent: agent)
        } catch {
            notices.raise((error as? TerminalError)?.errorDescription
                ?? (error as? StoreError)?.errorDescription
                ?? error.localizedDescription)
        }
    }

    /// Opens a session and returns the new terminal ref, propagating failures
    /// instead of raising them as notices. The UI paths use
    /// `openSession`; the MCP router uses this.
    ///
    /// - Parameter agent: the entry from the agent list this row is for, if it came
    ///   from one: its name, which the label is built from, and the line it types.
    ///   Nil for a plain terminal and for the hardcoded Claude row.
    /// - Parameter show: whether the open asks a frontend to show the new terminal, by
    ///   `StoreEvent.showTerminal` once the row has its session. True by default, and
    ///   MCP, whose open moves the pane, is the only caller left that uses the default.
    ///   The control channel's dispatcher passes false: its client shows the terminal itself.
    @discardableResult
    package func openSessionThrowing(for project: Project, kind: TerminalKind,
                             agent: (name: String, line: String)? = nil,
                             show: Bool = true) async throws -> TerminalRef {
        guard let preIndex = projects.firstIndex(where: { $0.id == project.id }) else {
            throw StoreError.unknownProject
        }
        let folder = projects[preIndex].url
        let existingWindowId = settleWorkspaceId(at: preIndex)
        let handle: TerminalHandle
        do {
            handle = try await openShell(folder: folder, existingWindowId: existingWindowId,
                                          kind: kind, command: agent?.line)
        } catch {
            throw StoreError.terminal((error as? TerminalError)?.errorDescription ?? error.localizedDescription)
        }
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else {
            throw StoreError.unknownProject
        }
        let label: String
        switch kind {
        case .terminal:
            projects[index].terminalSeq += 1
            label = "Terminal \(projects[index].terminalSeq)"
        case .claude:
            // One counter for every agent, so two agents in a workspace are numbered
            // 1 and 2 rather than both 1. The name in front is what tells them apart.
            projects[index].claudeSeq += 1
            label = "\(agent?.name ?? "Claude") \(projects[index].claudeSeq)"
        }
        recordWorkspaceId(handle.windowId, at: index, openedWith: existingWindowId)
        let ref = TerminalRef(label: label, sessionId: handle.sessionId, kind: kind,
                              command: agent?.line)
        projects[index].terminals.append(ref)
        markLaunched(ref.id, kind: kind, command: ref.command)
        save()
        emitConfig(for: projects[index].id)
        // After the row has the session, so whoever is asked to show it finds the row.
        if show { events.emit(.showTerminal(sessionId: ref.sessionId)) }
        return ref
    }

    /// Focuses a tracked session by its session id. Throws
    /// `unknownSession` if no tracked terminal owns that id.
    @discardableResult
    package func focus(sessionId: String) async throws -> FocusResult {
        guard let (p, t) = indexOfSession(sessionId) else { throw StoreError.unknownSession }
        let refId = projects[p].terminals[t].id
        acknowledgeProgramStatus(refId)
        attention.remove(refId)
        do {
            let result = try await service.probe(sessionId: sessionId)
            // Asking is the service's job; showing is the frontend's. With a window
            // open this still moves the pane, synchronously, exactly as the side
            // effect inside `focus` did. With no frontend listening the terminal is
            // still answered for, which is the point.
            events.emit(.showTerminal(sessionId: sessionId))
            return result
        } catch {
            throw StoreError.terminal((error as? TerminalError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Closes a tracked session and drops its ref from the store.
    func closeSession(sessionId: String) async throws {
        guard let (p, t) = indexOfSession(sessionId) else { throw StoreError.unknownSession }
        let refId = projects[p].terminals[t].id
        do {
            try await service.close(sessionId: sessionId)
        } catch {
            throw StoreError.terminal((error as? TerminalError)?.errorDescription ?? error.localizedDescription)
        }
        guard let (np, _) = indexOfSession(sessionId) else { return }
        projects[np].terminals.removeAll { $0.id == refId }
        jobNames[refId] = nil
        forgetProgramStatus(refId)
        localOnlyTerminals.remove(refId)
        attention.remove(refId)
        save()
        emitConfig(for: projects[np].id)
    }

    /// Activation that reports rather than throws. It was the window's entry point.
    /// Nothing in the app has called it since the local section moved to the control
    /// channel, only tests, and with it goes the last caller of `activateThrowing`
    /// that asks to show.
    ///
    /// The same split `restart`/`restartTerminal` has, for the same reason: a click has
    /// nobody to answer, so it raises a notice and the alert shows it, while
    /// the control channel's dispatcher turns the throw into an error for the client
    /// that asked.
    package func activate(_ ref: TerminalRef, in project: Project) async {
        do {
            try await activateThrowing(ref, in: project)
        } catch {
            notices.raise((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// - Parameter show: whether activating asks a frontend to show the terminal, by
    ///   `StoreEvent.showTerminal`: at once for a row that is alive, and once the row
    ///   has its new session for one that is started. False asks for neither, also
    ///   when the row is the one on screen: a pane that shows the row follows the
    ///   row's session by itself. The control channel's dispatcher passes false.
    package func activateThrowing(_ ref: TerminalRef, in project: Project,
                                  show: Bool = true) async throws {
        guard let prePIndex = projects.firstIndex(where: { $0.id == project.id }),
              let preTIndex = projects[prePIndex].terminals.firstIndex(where: { $0.id == ref.id }) else { return }
        let sessionId = projects[prePIndex].terminals[preTIndex].sessionId
        let kind = projects[prePIndex].terminals[preTIndex].kind
        // The row's own line, so a reopen or a restart types what this row runs
        // rather than what its kind runs. Read from the store rather than from the
        // `ref` argument, which is a copy the caller may have been holding for a
        // while.
        let command = Self.command(for: projects[prePIndex].terminals[preTIndex])
        let folder = projects[prePIndex].url
        let existingWindowId = settleWorkspaceId(at: prePIndex)
        // The status first: clearing the flag raises an event from inside this call, and
        // a control session writes the state as it is then, which must show both gone.
        acknowledgeProgramStatus(ref.id)
        attention.remove(ref.id)
        do {
            // A row imported from config carries no session id until it is opened
            // once, and there is nothing to focus in that case. The check is here
            // rather than in the service because the empty id is a property of the
            // stored row, not of any one service.
            let result = sessionId.isEmpty
                ? FocusResult(found: false, jobName: nil)
                : try await service.probe(sessionId: sessionId)
            if result.found {
                // The row is alive, so this is the whole of activating it: show it.
                // The reopen branch below asks for its own once the row has the
                // session it just minted.
                if show { events.emit(.showTerminal(sessionId: sessionId)) }
                // Live session: if it's a Claude row but claude is no longer
                // the foreground job (shell prompt / None jobName), re-run it.
                // `jobKnown` gates this: an unanswered job query is not evidence
                // the agent stopped, and acting on it types `claude` into a
                // running agent, which submits it as a prompt.
                if kind == .claude, let command, result.jobKnown,
                   !claudeIsRunning(jobName: result.jobName) {
                    try await service.send(sessionId: sessionId, text: command + "\n")
                    markLaunched(ref.id, kind: kind, command: command)
                }
            } else {
                // Whatever the service still holds under the old id goes first.
                // On both other substrates that is nothing: the session is gone,
                // which is what `focus` just said. The libghostty substrate keeps a
                // dead terminal's surface so its last screen stays readable, and
                // this reopen is the moment that screen is finished with; without
                // this the row would trade a dead terminal for a leaked surface and
                // NSView on every revival.
                if !sessionId.isEmpty { await service.discard(sessionId: sessionId) }
                let handle = try await openShell(folder: folder, existingWindowId: existingWindowId,
                                                  kind: kind, command: command)
                guard let pIndex = projects.firstIndex(where: { $0.id == project.id }),
                      let tIndex = projects[pIndex].terminals.firstIndex(where: { $0.id == ref.id }) else {
                    // The row went away while its shell was opening, so nothing will
                    // ever point at that shell. Closed here rather than left running
                    // where no one can reach it, as `restart` does for its replacement.
                    // Best effort, and still no error: the row is gone, which is what
                    // whoever removed it asked for.
                    try? await service.close(sessionId: handle.sessionId)
                    return
                }
                let current = projects[pIndex].terminals[tIndex].sessionId
                if current != sessionId, !current.isEmpty {
                    // Somebody else started this row while this shell was opening: two
                    // activations of one row, each of which found it without a session.
                    // The row has one session, the first to arrive, and both callers
                    // read it off the row. This shell would be a second one nothing
                    // points at, so it goes.
                    try? await service.close(sessionId: handle.sessionId)
                    // The caller asked for this row, so the pane ends on it, with the
                    // session the row has.
                    if show { events.emit(.showTerminal(sessionId: current)) }
                    return
                }
                // The pane id is recorded either way: a rename moves a session's
                // name, never its panes, so the row's new pane is real under
                // whatever the session is called now.
                recordWorkspaceId(handle.windowId, at: pIndex, openedWith: existingWindowId)
                projects[pIndex].terminals[tIndex].sessionId = handle.sessionId
                forgetProgramStatus(ref.id)
                // The exited mark is keyed by the row, which survives the reopen.
                // Left in place, only a job report for the new shell would clear
                // it, which a failed query never sends, so the stopped screen could
                // sit over the live shell indefinitely, and Restart on that screen
                // would kill it. `restart` replaces it the same way.
                markLaunched(ref.id, kind: kind, command: command)
                save()
                if show { events.emit(.showTerminal(sessionId: handle.sessionId)) }
            }
        } catch {
            throw StoreError.terminal((error as? TerminalError)?.errorDescription ?? error.localizedDescription)
        }
    }

    package func handle(_ event: MonitorEvent) {
        switch event {
        case .title(let sessionId, let name):
            guard let (p, t) = indexOfSession(sessionId) else { return }
            // Only a Claude row's own reported title is eligible, and the guards below
            // drop the rest without touching any existing override:
            //   - A `fixed_naming` row is pinned to its slot and ignores reported
            //     titles, which is the whole point of the flag.
            //   - A title equal to the workspace name is ignored. The guard was written
            //     for a setting that is gone, which labelled a terminal with its
            //     workspace's name and got that label read straight back as a title.
            //     Nothing sets such a label now. The guard is kept because taking it
            //     out changes what a row shows (a program that reports the folder's
            //     name as its title would rename its row to it), and that is a
            //     decision of its own, not part of removing the setting.
            let ref = projects[p].terminals[t]
            guard ref.kind == .claude, !name.isEmpty, !ref.fixedNaming,
                  name != projects[p].name else { return }
            // The title lands in `liveLabels` (display-only, ephemeral), not in
            // `label`, and never touches the disk. Mutating `projects` here would
            // re-render the whole sidebar and dismiss any open card menu, which an
            // active agent retitling constantly did dozens of times a second; see
            // `liveLabels`. A title equal to the base `label` means "show the
            // configured name", so the override is cleared rather than set: that is
            // how a row recovers to its base once the agent stops retitling, which the
            // old handler got for free by writing `label` directly. The inequality
            // check keeps `@Observable` from notifying on a no-op. Issue #60.
            let resolved: String? = (name == ref.label) ? nil : name
            if liveLabels[ref.id] != resolved { liveLabels[ref.id] = resolved }
        case .bell(let sessionId):
            guard let (p, t) = indexOfSession(sessionId) else { return }
            // Only the transition is reported. `insert` says whether the flag was
            // already up, and a row that is already asking for attention has nothing
            // new to announce: the notification for it is still in Notification
            // Center, and re-posting would replace it with an identical copy for
            // every beep an ambiguous tab completion makes.
            if attention.insert(projects[p].terminals[t].id).inserted {
                events.emit(.bell(project: projects[p], ref: projects[p].terminals[t]))
            }
        case .notification(let sessionId, let title, let body):
            guard let (p, t) = indexOfSession(sessionId) else { return }
            // Under `.programStatus` a terminal that reports its status has already
            // said this through that, and its banner came from there. Dropped whole,
            // flag included: the row is showing the status that raised one.
            if notificationSource == .programStatus, programStatusSessions.contains(sessionId) { return }
            // The flag goes up the same way a bell raises it, so the 🔔 in the
            // sidebar means "this terminal wants you" whichever way it said so, and
            // visiting the row withdraws the banner through the same path. What is
            // reported is every notification rather than only the transition; see
            // `onNotification` for why the two rules differ.
            attention.insert(projects[p].terminals[t].id)
            events.emit(.notification(project: projects[p], ref: projects[p].terminals[t],
                                      title: title, body: body))
        case .job(let sessionId, let jobName):
            guard let (p, t) = indexOfSession(sessionId) else { return }
            // Change-guarded: the poll emits an event for every terminal on every
            // tick (every 15s while a workspace is expanded, 300s when all are
            // collapsed), and `@Observable` notifies on assignment regardless of
            // equality, so an unguarded write re-rendered every expanded card (and
            // dismissed any open menu) even when nothing changed. The sibling `.title`
            // handler already guards; this now matches it. Issue #60.
            let id = projects[p].terminals[t].id
            if jobNames[id] != jobName { jobNames[id] = jobName }
            // The shell back in the foreground is the program having exited, which
            // ends its live records (protocol section 5). The terminal's own process
            // is the shell, which outlives the program, so this is the exit the
            // terminal can see. `done` and `error` are what the user comes back for.
            if isShell(jobName) { updateProgramStatus(id) { $0.remove([.working, .blocked, .idle]) } }
        case .terminated(let sessionId):
            guard let (p, t) = indexOfSession(sessionId) else { return }
            // The job is zeroed so the row reads as not running, but any live title is
            // deliberately kept: an exited row keeps showing the name the agent last
            // reported (as it did when the title lived in `label`), and a restart that
            // reuses the row inherits it until a new reported title supersedes it or a
            // title equal to the base name clears it. `forgetTerminal` drops it when the
            // row itself goes away. Issue #60.
            jobNames[projects[p].terminals[t].id] = ""
            updateProgramStatus(projects[p].terminals[t].id) { $0.remove([.working, .blocked, .idle]) }
            programStatusSessions.remove(sessionId)
        case .programStatus(let sessionId, let event):
            guard let (p, t) = indexOfSession(sessionId) else { return }
            let id = projects[p].terminals[t].id
            let before = programStatus[id]?.summary
            switch event {
            case .report(let report):
                programStatusSessions.insert(sessionId)
                updateProgramStatus(id) { $0.apply(report) }
            case .promptStart:
                updateProgramStatus(id) { $0.remove([.working, .blocked]) }
            case .fullReset:
                updateProgramStatus(id) { $0.removeAll() }
            case .query:
                // Answered on the pty where it was read; it never gets this far.
                return
            }
            announceProgramStatus(from: before, project: p, terminal: t)
        }
    }

    /// The record a row's indicator shows, or nil for a row with no status.
    package func programStatusSummary(for ref: TerminalRef) -> ProgramStatusRecord? {
        programStatus[ref.id]?.summary
    }

    /// Change guarded, because `@Observable` notifies on every assignment and the
    /// sidebar reads this: a report that changes nothing (a program resending its
    /// state) must not re-render it.
    private func updateProgramStatus(_ id: UUID, _ change: (inout ProgramStatusRecords) -> Void) {
        var records = programStatus[id] ?? ProgramStatusRecords()
        change(&records)
        let updated = records.isEmpty ? nil : records
        if programStatus[id] != updated { programStatus[id] = updated }
    }

    /// Posts a banner when what the row shows has just become something to come
    /// back for, under `.programStatus` only.
    ///
    /// The summary, not the record that changed, decides: a child finishing while
    /// another child is blocked changes nothing on the row and is not news either.
    /// Staying in a state is not a transition, so a program resending `blocked` with
    /// a new message does not post again.
    private func announceProgramStatus(from before: ProgramStatusRecord?, project p: Int, terminal t: Int) {
        guard notificationSource == .programStatus else { return }
        let ref = projects[p].terminals[t]
        guard let after = programStatus[ref.id]?.summary, after.state != before?.state,
              [.blocked, .done, .error].contains(after.state) else { return }
        attention.insert(ref.id)
        let now = now()
        if let last = lastProgramStatusBanner[ref.id], now - last < Self.programStatusBannerInterval { return }
        lastProgramStatusBanner[ref.id] = now
        events.emit(.programStatus(project: projects[p], ref: ref, record: after))
    }

    /// The user has looked at this row, so a finished or failed program's result
    /// has been seen. The protocol leaves it to the terminal to decide when `done`
    /// and `error` stop showing (section 5), and this is the same moment a 🔔 stops.
    ///
    /// Cheap when there is nothing to do, because typing calls it per keystroke.
    private func acknowledgeProgramStatus(_ id: UUID) {
        guard programStatus[id] != nil else { return }
        updateProgramStatus(id) { $0.remove([.done, .error]) }
    }

    /// Drops what a row's previous process said about itself, for a row that is
    /// gone or now runs something else. `programStatusSessions` is left alone: a
    /// session id is never minted twice, so a dead one in it matches nothing.
    private func forgetProgramStatus(_ id: UUID) {
        programStatus[id] = nil
        lastProgramStatusBanner[id] = nil
    }

    /// Records the row as running the moment one of the launch paths starts it
    /// (`openSessionThrowing`, both branches of `activateThrowing` that start
    /// something, and `restart`), so its glyph turns green and its Stop button shows
    /// without waiting for the job poll, which runs only every 15s (300s with every
    /// workspace collapsed). The poll replaces the value with the real foreground job
    /// on its next tick, so an agent that failed to start reads as running until then.
    /// Issue #74.
    ///
    /// Written straight into `jobNames` rather than through `handle(.job)`, whose
    /// shell side effect would clear the program status of an agent just started.
    /// Never empty, which `isSessionExited` reads as the terminal having ended.
    ///
    /// - Parameter command: the line the row types, as `command(for:)` resolves it;
    ///   nil for a plain terminal.
    private func markLaunched(_ id: UUID, kind: TerminalKind, command: String?) {
        jobNames[id] = Self.launchedJobName(kind: kind, command: command)
    }

    /// The job a row is assumed to run at launch. An agent row's is its executable's
    /// name (`/opt/bin/codex --foo` is `codex`), with a non-shell stand-in when its
    /// line starts with a shell, which `claudeIsRunning` would read as the agent
    /// having exited. A plain terminal's is the shell `GhosttyService` spawns.
    static func launchedJobName(kind: TerminalKind, command: String?) -> String {
        switch kind {
        case .claude:
            let line = command ?? Self.command(for: kind) ?? ""
            let name = (String(line.split(separator: " ").first ?? "") as NSString).lastPathComponent
            return name.isEmpty || shellJobNames.contains(name) ? "agent" : name
        case .terminal:
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            let name = (shell as NSString).lastPathComponent
            return name.isEmpty ? "zsh" : name
        }
    }

    /// Claude counts as running when the foreground job is a non-empty,
    /// non-shell name.
    ///
    /// The job is the terminal's foreground command, read by the job poll and by
    /// `focus`, so a terminal running an agent reports that process's name and an
    /// idle one reports its shell. An empty string is a terminal that was answered
    /// for but gave no command, which is why it is not "running";
    /// a query that could not be answered at all is a different thing and never
    /// reaches here, see `FocusResult.jobKnown`.
    func claudeIsRunning(jobName: String?) -> Bool {
        guard let job = jobName, !job.isEmpty else { return false }
        return !isShell(job)
    }

    package func runState(for ref: TerminalRef) -> ClaudeRunState {
        // No job info yet (monitor inactive or event not arrived): stay
        // optimistic so rows don't all read "exited" when monitoring is off.
        guard let job = jobNames[ref.id] else { return .running }
        // A plain terminal's shell is the terminal, so only its end is an exit; the
        // same split `isSessionRunning` makes. Without it a terminal started with its
        // shell recorded as the job (`markLaunched`) read as exited from the start.
        if ref.kind == .terminal { return job.isEmpty ? .exited : .running }
        return claudeIsRunning(jobName: job) ? .running : .exited
    }

    /// Whether this row's terminal is running right now, used to tint its sidebar
    /// glyph green. Unlike `runState`, a row with no job info yet counts as not
    /// running rather than optimistically running, so a freshly launched app does
    /// not paint every row as active. A row the app has just started is not in that
    /// state: `markLaunched` records a job for it straight away. A plain terminal is
    /// running whenever its shell is live (any non-empty job); an agent only while its
    /// foreground job is the agent rather than that shell. A terminated row reports an
    /// empty job.
    package func isSessionRunning(_ ref: TerminalRef) -> Bool {
        guard let job = jobNames[ref.id], !job.isEmpty else { return false }
        return ref.kind == .claude ? claudeIsRunning(jobName: job) : true
    }

    /// Whether this session's terminal itself has ended (issue #70), which the server
    /// asks before it acts on a session. The pane's stopped screen reads the same fact
    /// from the state (the row's empty job name). Not the negation of `isSessionRunning`:
    /// an agent that quit back to its shell is not running but its terminal is live,
    /// and a row with no job reported yet is unknown. Only `.terminated` writes the
    /// empty job this reads (`GhosttyService.jobEvents` never reports an empty name),
    /// and both revivals, `restart` and the reopen in `activate`, replace it with the
    /// launched job (`markLaunched`) along with the old session.
    package func isSessionExited(sessionId: String) -> Bool {
        guard let (p, t) = indexOfSession(sessionId) else { return false }
        return jobNames[projects[p].terminals[t].id] == ""
    }

    /// The name a sidebar row shows: its stored `displayName`, overridden by any live
    /// agent-reported title in `liveLabels`. Resolved here rather than on `TerminalRef`
    /// because the override lives on the store, so a caller with a `ref` asks this.
    /// Issue #60.
    package func displayName(for ref: TerminalRef) -> String {
        ref.displayName(liveLabel: liveLabels[ref.id])
    }

    /// The workspace and row with this row id.
    ///
    /// By row id rather than session id because a request names a row, and a row can
    /// outlive the session it had when the client last saw it: a terminal restarted in
    /// the meantime keeps its row and gets a new session.
    package func session(withRefId refId: UUID) -> (project: Project, ref: TerminalRef)? {
        for project in projects {
            if let ref = project.terminals.first(where: { $0.id == refId }) {
                return (project, ref)
            }
        }
        return nil
    }

    package func clearAttention(_ ref: TerminalRef) {
        // The status first, so the event the flag raises follows a state that shows both.
        acknowledgeProgramStatus(ref.id)
        attention.remove(ref.id)
    }

    /// An empty id matches nothing. Rows that have never opened all carry one,
    /// so a lookup by empty id would answer with whichever paneless row happens
    /// to come first.
    private func indexOfSession(_ sessionId: String) -> (Int, Int)? {
        guard !sessionId.isEmpty else { return nil }
        for (p, project) in projects.enumerated() {
            if let t = project.terminals.firstIndex(where: { $0.sessionId == sessionId }) {
                return (p, t)
            }
        }
        return nil
    }

    /// The workspace and row owning a session, for the callers that hold a session
    /// id and nothing else.
    package func terminal(paneId: String) -> (project: Project, ref: TerminalRef)? {
        guard let (p, t) = indexOfSession(paneId) else { return nil }
        return (projects[p], projects[p].terminals[t])
    }

    /// The pane a row points at right now, or nil when it points at none.
    /// `activate` replaces the pane id when the old pane was gone, so a caller
    /// holding a `TerminalRef` from before that call must read the id back
    /// instead of reusing the stale one.
    ///
    /// A row that failed to open keeps its empty id, and the in-app terminal
    /// window is keyed by pane id alone, so returning that empty id opened a
    /// window nothing could ever stream to: an empty grid and a cursor.
    package func currentPaneId(of ref: TerminalRef) -> String? {
        for project in projects {
            if let match = project.terminals.first(where: { $0.id == ref.id }) {
                return match.sessionId.isEmpty ? nil : match.sessionId
            }
        }
        return nil
    }

    /// The workspace id the next terminal opens into.
    ///
    /// Whatever is stored, and nothing else happens. There is no workspace object
    /// anywhere to name: a terminal is a PTY this process spawns, so there is
    /// nothing to derive, nothing to bring up before an open, and nothing that can
    /// belong to something else.
    ///
    /// It stays a stored value rather than being dropped because an id written by
    /// an older build is harmless and `open` ignores it, and because a workspace's
    /// own name is a separate thing that the user can change.
    @discardableResult
    private func settleWorkspaceId(at index: Int) -> String? {
        projects[index].windowId
    }

    /// Stores the workspace id `open` reported, unless the stored one moved while
    /// that call was in flight.
    ///
    /// `TerminalService` is nonisolated and `Sendable`, so `await service.open`
    /// leaves the main actor for the whole of the call, and anything that changed
    /// the stored id in that window would be overwritten by an unconditional write
    /// back. Nothing changes it today, so both sides are the same unchanged value
    /// and a workspace opening its first terminal compares nil against nil. The
    /// guard stays because the hazard is a property of the await, not of who
    /// currently writes.
    private func recordWorkspaceId(_ reported: String?, at index: Int, openedWith expected: String?) {
        guard projects[index].windowId == expected else { return }
        projects[index].windowId = reported
    }

    /// Clears every stored session id that cannot have survived, and reports how
    /// many rows were cleared.
    ///
    /// A terminal is a PTY this process spawned, so quitting ends it. Every id the
    /// app minted therefore names nothing on the next launch, and a row still
    /// carrying one would look running, refuse to reopen on a tap, and offer an
    /// attach that resolves to nothing.
    ///
    /// An id this build could not have minted is left exactly as it is. Those are
    /// leftovers from a launch on a substrate this app no longer has, and they cost
    /// nothing: `activate` asks the service to focus one, is told it is gone, and
    /// opens a real terminal in its place. Rewriting them would be work with no
    /// visible effect.
    ///
    /// The rows themselves survive. A row outliving its terminal is the model
    /// everywhere else in the app, and dropping them instead would empty every
    /// workspace on every launch.
    ///
    /// Not reported to the user. Nothing is lost that they did not choose by
    /// quitting, and it happens on every single launch, so a notice each time would
    /// be noise rather than news.
    ///
    /// Stored `windowId`s are untouched: nothing reads them.
    ///
    /// A no-op after the first call in this process: see
    /// `deadSessionsClearedThisLaunch`.
    @discardableResult
    package func clearDeadSessions() -> Int {
        guard !deadSessionsClearedThisLaunch else { return 0 }
        deadSessionsClearedThisLaunch = true
        var cleared = 0
        for projectIndex in projects.indices {
            for terminalIndex in projects[projectIndex].terminals.indices {
                let sessionId = projects[projectIndex].terminals[terminalIndex].sessionId
                // An empty id is a row that was never opened, and an id without the
                // prefix was minted by a build this one replaced. `GhosttyService`
                // owns the prefix and the `open` that mints it, so this reads the
                // one definition rather than repeating it.
                guard !sessionId.isEmpty,
                      sessionId.hasPrefix(GhosttyService.sessionPrefix) else { continue }
                projects[projectIndex].terminals[terminalIndex].sessionId = ""
                cleared += 1
            }
        }
        if cleared > 0 { save() }
        return cleared
    }

    /// Clears the side tables keyed by a terminal's id.
    private func forgetTerminal(_ refId: UUID) {
        jobNames[refId] = nil
        liveLabels[refId] = nil
        forgetProgramStatus(refId)
        localOnlyTerminals.remove(refId)
        // Last: the flag's event is raised from inside this call.
        attention.remove(refId)
    }

    /// Gives a workspace its own name, or takes that name away again.
    ///
    /// An empty or blank name clears the override rather than storing one, which is
    /// the only way back to whatever the workspace would be called without it: the
    /// `name` in its `wietty.json` if it has one, otherwise its folder. The
    /// alert pre-fills the current name, so clearing the field is the obvious
    /// gesture for "undo this".
    ///
    /// Local only, on purpose. Writing the name into the workspace's committed
    /// config would change a file in the user's git working tree as a side effect
    /// of a rename, and would only work for workspaces that have such a file.
    package func renameWorkspace(_ project: Project, to name: String) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let settled = trimmed.isEmpty ? nil : trimmed
        guard projects[index].displayName != settled else { return }
        projects[index].displayName = settled
        save()
    }

    /// Renames the workspace with this id, or gives it back its folder's name when
    /// `name` is nil. A blank name resets too, as `renameWorkspace(_:to:)` does; the
    /// control channel refuses one before it gets here. False when the id names no
    /// workspace.
    package func renameWorkspace(id: UUID, to name: String?) -> Bool {
        guard let project = projects.first(where: { $0.id == id }) else { return false }
        renameWorkspace(project, to: name ?? "")
        return true
    }

    package func rename(_ ref: TerminalRef, in project: Project, to label: String) {
        guard let pIndex = projects.firstIndex(where: { $0.id == project.id }),
              let tIndex = projects[pIndex].terminals.firstIndex(where: { $0.id == ref.id }) else { return }
        projects[pIndex].terminals[tIndex].label = label
        if projects[pIndex].terminals[tIndex].kind == .terminal {
            projects[pIndex].terminals[tIndex].slot = label
        }
        // Drop any live agent-reported title so the deliberate rename shows at once
        // rather than staying masked by a stale override until the next title event.
        // Issue #60.
        liveLabels[ref.id] = nil
        save()
        emitConfig(for: projects[pIndex].id)
    }

    /// Drops a row and closes the terminal it named, because the row was the only
    /// way to reach it.
    ///
    /// "Remove" reads as "forget this row, leave its terminal alone", and there is
    /// nothing here for that to mean: a terminal is a PTY this process owns, so a
    /// row dropped without a close leaves a live shell, its pty, its socket file,
    /// its helper process and its surface running with nothing able to name any of
    /// them until the server stops. See `releaseOrphaned`.
    package func removeTerminal(_ ref: TerminalRef, in project: Project) {
        guard let pIndex = projects.firstIndex(where: { $0.id == project.id }),
              let tIndex = projects[pIndex].terminals.firstIndex(where: { $0.id == ref.id })
        else { return }
        let sessionId = projects[pIndex].terminals[tIndex].sessionId
        projects[pIndex].terminals.remove(at: tIndex)
        forgetTerminal(ref.id)
        releaseOrphaned([sessionId])
        save()
        emitConfig(for: project.id)
    }

    /// Closes terminals whose rows are being dropped without a close, because the
    /// row was the only way left to reach them.
    ///
    /// The store records a session id nowhere but on its row, so a row removed
    /// without a close leaves a live shell, its pty, its socket file, its helper
    /// process and its libghostty surface running with no UI able to name any of
    /// them until the server stops. Unconditional now: a terminal is a PTY this
    /// process owns, so there is never anywhere else for the user to find it.
    ///
    /// Fire and forget, and it has to be: every caller is a synchronous UI action
    /// and the row is already gone from the sidebar, so there is nothing left for a
    /// failure to be reported against. Logged rather than raised for the same reason
    /// a failed keystroke is.
    private func releaseOrphaned(_ sessionIds: [String]) {
        let orphans = sessionIds.filter { !$0.isEmpty }
        guard !orphans.isEmpty else { return }
        let service = self.service
        Task {
            for sessionId in orphans {
                do {
                    try await service.close(sessionId: sessionId)
                } catch {
                    StoreLog.store.error("""
                        closing removed terminal \(sessionId, privacy: .public) failed: \
                        \(String(describing: error), privacy: .public)
                        """)
                }
            }
        }
    }

    package func toggleCollapsed(_ project: Project) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        _ = setCollapsed(project.id, !projects[index].collapsed)
    }

    /// Collapses or expands the workspace with this id. False when there is none.
    /// Expanding runs its checks at once, as a toggle does, because a collapsed card
    /// is checked on a slower tier and its results may be old.
    package func setCollapsed(_ id: UUID, _ collapsed: Bool) -> Bool {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return false }
        guard projects[index].collapsed != collapsed else { return true }
        projects[index].collapsed = collapsed
        save()
        if !collapsed {
            for kind in CheckKind.allCases { schedule.reset(ScheduleKey(projectId: id, kind: kind)) }
            schedule.reset(JobPoll.key)
            Task { await runDueChecks(now: Date()) }
        }
        return true
    }

    /// The window's entry point to closing a row, reporting rather than throwing: a
    /// click has nobody to answer, so a refusal is raised as a notice.
    package func closeTerminal(_ ref: TerminalRef, in project: Project) async {
        do {
            try await closeTerminalThrowing(ref, in: project)
        } catch {
            notices.raise((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Closes a row's terminal and removes the row, also a row that has no session.
    ///
    /// Throws `StoreError.terminal` with the service's words when the terminal could
    /// not be closed, and the row then stays. A row that is not there is nothing to
    /// close and no error, as it is for `closeTerminal`.
    ///
    /// By row, where `closeSession(sessionId:)` is by session and so cannot name a
    /// row that was never opened. The control channel's dispatcher uses this one.
    package func closeTerminalThrowing(_ ref: TerminalRef, in project: Project) async throws {
        guard let prePIndex = projects.firstIndex(where: { $0.id == project.id }),
              let preTIndex = projects[prePIndex].terminals.firstIndex(where: { $0.id == ref.id }) else { return }
        let sessionId = projects[prePIndex].terminals[preTIndex].sessionId
        // Nothing to close for a row that was never opened; drop it anyway.
        if !sessionId.isEmpty {
            do {
                try await service.close(sessionId: sessionId)
            } catch {
                throw StoreError.terminal((error as? TerminalError)?.errorDescription ?? error.localizedDescription)
            }
        }
        guard let pIndex = projects.firstIndex(where: { $0.id == project.id }) else { return }
        projects[pIndex].terminals.removeAll { $0.id == ref.id }
        // The whole side table, not just `localOnlyTerminals`, which is what this
        // cleared before. Every other path that drops a row calls this
        // (`removeTerminal`, `dropTerminal`, removing a workspace), and the flags
        // left behind here were invisible only because the row they belonged to was
        // gone: a closed row's attention flag kept its bell notification in
        // Notification Center with nothing left to withdraw it.
        forgetTerminal(ref.id)
        save()
        emitConfig(for: project.id)
    }

    /// Stops a row's running session without removing the row. Unlike
    /// `closeTerminal`, the terminal's last screen stays readable and the row remains
    /// so it can be reopened; the child is terminated and the row dims to exited. A
    /// no-op for a row that was never opened.
    ///
    /// Stopping a row is the user dealing with it, so its attention flag and any
    /// `done`/`error` status go the way activating it takes them; the `attention`
    /// observer then withdraws the banner. Left alone, the 🔔 stayed on a row whose
    /// process was gone, with nothing short of a visit to clear it. Issue #80.
    package func stopTerminal(_ ref: TerminalRef, in project: Project) async {
        guard let pIndex = projects.firstIndex(where: { $0.id == project.id }),
              let tIndex = projects[pIndex].terminals.firstIndex(where: { $0.id == ref.id }) else { return }
        let sessionId = projects[pIndex].terminals[tIndex].sessionId
        guard !sessionId.isEmpty else { return }
        await service.stop(sessionId: sessionId)
        acknowledgeProgramStatus(ref.id)
        attention.remove(ref.id)
    }

    // MARK: - MCP helpers

    /// Sends raw text to a known session by its session id. Throws
    /// `unknownSession` if no tracked terminal owns that id.
    package func sendText(_ text: String, toSessionId sessionId: String) async throws {
        guard indexOfSession(sessionId) != nil else { throw StoreError.unknownSession }
        do {
            try await service.send(sessionId: sessionId, text: text)
        } catch {
            throw StoreError.terminal((error as? TerminalError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Reads recent rendered output for a known session.
    package func readOutput(sessionId: String, maxLines: Int) async throws -> String {
        guard indexOfSession(sessionId) != nil else { throw StoreError.unknownSession }
        do {
            return try await service.readOutput(sessionId: sessionId, maxLines: maxLines)
        } catch {
            throw StoreError.terminal((error as? TerminalError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Restarts a tracked session: closes the current session and opens a
    /// fresh one in the same window, re-running the row's line (its own if it has
    /// one, else `claude` for an agent row and nothing for a terminal). The terminal
    /// ref keeps its id, label, kind, and line; its `sessionId` is updated to the new
    /// session. Returns the updated ref.
    ///
    /// - Parameter show: whether the restart asks a frontend to show the replacement,
    ///   by `StoreEvent.showTerminal` once the row has it, as every open does by
    ///   default. False for the control channel's dispatcher: nothing is asked
    ///   then, also when the session is the one on screen. A pane that shows the row
    ///   follows the row's session by itself.
    @discardableResult
    package func restart(sessionId: String, show: Bool = true) async throws -> TerminalRef {
        guard let (p, t) = indexOfSession(sessionId) else { throw StoreError.unknownSession }
        let kind = projects[p].terminals[t].kind
        let command = Self.command(for: projects[p].terminals[t])
        let folder = projects[p].url
        let existingWindowId = settleWorkspaceId(at: p)
        do {
            // Propagated, not swallowed. A restart that could not stop the old
            // session has not restarted anything, and carrying on repoints the row at
            // the replacement, so the previous agent keeps running with its pty and
            // its write access to the folder and nothing left referencing it.
            try await service.close(sessionId: sessionId)
            let handle = try await openShell(folder: folder, existingWindowId: existingWindowId,
                                              kind: kind, command: command)
            guard let (np, nt) = indexOfSession(sessionId) else {
                // The row went away while the replacement was opening, so nothing will
                // ever point at the shell just opened. Closed here rather than left
                // running where no one can reach it. Best effort: the throw below is
                // the more useful thing to report.
                try? await service.close(sessionId: handle.sessionId)
                throw StoreError.unknownSession
            }
            let oldId = projects[np].terminals[nt].id
            recordWorkspaceId(handle.windowId, at: np, openedWith: existingWindowId)
            projects[np].terminals[nt].sessionId = handle.sessionId
            markLaunched(oldId, kind: kind, command: command)
            forgetProgramStatus(oldId)
            // Last of the row's changes: clearing the flag raises `attentionCleared` from
            // inside this call, and a control session handed it writes the state as it
            // is then, which must be the restarted row whole and not a row that has its
            // new session and the old program's job and status.
            attention.remove(oldId)
            save()
            if show { events.emit(.showTerminal(sessionId: handle.sessionId)) }
            return projects[np].terminals[nt]
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.terminal((error as? TerminalError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// The window's entry point to the same restart, reporting rather than throwing.
    ///
    /// `restart(sessionId:)` throws because the MCP server and the control channel's
    /// dispatcher turn its error into a response for whoever asked. A click has
    /// nobody to answer, so it raises a notice and the alert shows it, which is what
    /// `openTerminal`, `activate` and `closeTerminal` already do for the same reason.
    /// Swallowing it instead left a restart that could not open its replacement
    /// looking like a restart that worked.
    package func restartTerminal(sessionId: String) async {
        do {
            _ = try await restart(sessionId: sessionId)
        } catch {
            notices.raise((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// True when a workspace's CI checks have pending/running entries.
    private func ciPending(_ projectId: UUID) -> Bool {
        (gitInfo[projectId]?.checks?.pending ?? 0) > 0
    }

    /// Builds the (key, tier) candidates for one workspace from live context.
    private func candidates(for project: Project) -> [(key: ScheduleKey, tier: CheckTier)] {
        let collapsed = project.collapsed
        let attention = attention.contains(project.id)
        // `.jobNames` is app-wide: one `list-panes -a` serves every workspace,
        // so it is scheduled once in `runDueChecks` rather than per workspace.
        return CheckKind.allCases.filter { $0 != .jobNames }.map { kind in
            let tier = checkTier(for: kind, collapsed: collapsed,
                                 ciPending: ciPending(project.id), needsAttention: attention)
            return (ScheduleKey(projectId: project.id, kind: kind), tier)
        }
    }

    /// The testable core of the scheduler: run every check that is due at `now`.
    package func runDueChecks(now: Date) async {
        var all = projects.flatMap { candidates(for: $0) }
        // Always: libghostty reports a terminal's title and its bell but nothing
        // about its foreground command, so the job name has to be asked for.
        all.append((JobPoll.key,
                    JobPoll.tier(anyExpanded: projects.contains { !$0.collapsed })))
        let due = schedule.due(candidates: all, intervals: checkIntervals, now: now)
        // Record now up front so a slow check does not immediately re-fire next tick.
        for key in due { schedule.record(key, at: now) }
        for key in due { await run(key) }
    }

    /// Runs a single check and merges its slice into gitInfo (or process status).
    private func run(_ key: ScheduleKey) async {
        // The job poll belongs to no workspace, so it runs before the lookup.
        if key.kind == .jobNames {
            for event in jobEvents() { handle(event) }
            return
        }
        guard let url = projects.first(where: { $0.id == key.projectId })?.url else { return }
        switch key.kind {
        case .jobNames: return      // handled above; the switch has to be exhaustive
        case .gitSync:
            guard let sync = await gitProvider.gitSync(for: url) else { gitInfo[key.projectId] = nil; return }
            ownerRepo[key.projectId] = (sync.owner, sync.repo)
            var info = gitInfo[key.projectId] ?? GitInfo(
                branch: "", behind: 0, ahead: 0, hasUpstream: false,
                upstreamRef: nil, baseAhead: 0, baseBehind: 0, hasBase: false, baseRef: nil,
                issueNumber: nil, prNumber: nil, issueURL: nil, prURL: nil, checks: nil
            )
            info.branch = sync.branch
            info.behind = sync.behind; info.ahead = sync.ahead; info.hasUpstream = sync.hasUpstream; info.upstreamRef = sync.upstreamRef
            info.baseAhead = sync.baseAhead; info.baseBehind = sync.baseBehind; info.hasBase = sync.hasBase; info.baseRef = sync.baseRef
            info.issueNumber = sync.issueNumber
            info.issueURL = Self.issueURL(owner: sync.owner, repo: sync.repo, issue: sync.issueNumber)
            info.prURL = Self.prURL(owner: sync.owner, repo: sync.repo, pr: info.prNumber)
            gitInfo[key.projectId] = info
        case .pullRequest:
            guard var info = gitInfo[key.projectId], !info.branch.isEmpty else { return }
            let pr = await gitProvider.pullRequestNumber(for: url, branch: info.branch)
            info.prNumber = pr
            let or = ownerRepo[key.projectId]
            info.prURL = Self.prURL(owner: or?.0, repo: or?.1, pr: pr)
            gitInfo[key.projectId] = info
        case .ciChecks:
            // Sole owner of `info.checks`: a PR sources it from `gh pr checks`,
            // and a PR-less pushed branch sources the same summary from the
            // branch head commit's checks (nil when there is neither).
            guard var info = gitInfo[key.projectId], !info.branch.isEmpty else { return }
            if let pr = info.prNumber {
                info.checks = await gitProvider.ciChecks(for: url, prNumber: pr)
            } else {
                info.checks = await gitProvider.ciChecks(for: url, branch: info.branch)
            }
            gitInfo[key.projectId] = info
        case .processStatus:
            processes.refreshStatusesForWorkspace(key.projectId)
        case .workingTree:
            // Nil for a folder that is not a repository, or when `git status` failed.
            // Either way the last count and fingerprint stand rather than a guess.
            guard let state = await gitProvider.workingTreeState(for: url) else { return }
            forwardWorkingTreeFingerprint(state.fingerprint, projectId: key.projectId)
            // The count joins the entry `.gitSync` created. Checks in a pass run in
            // `CheckKind` order, `.gitSync` first, so on a cold start the entry usually
            // exists. When it does not (`.gitSync` has not filled it yet), the count is
            // skipped and the next pass picks it up.
            // Only write on change, so a steady tree does not churn the observable.
            if var info = gitInfo[key.projectId], info.uncommitted != state.uncommitted {
                info.uncommitted = state.uncommitted
                gitInfo[key.projectId] = info
            }
        case .freshness:
            startFreshnessPass(for: key.projectId, in: url)
        }
    }

    /// Starts the scheduled pass of a workspace's checks in a task of its own and
    /// returns, so nothing the scheduler runs waits on a check. While a pass of the
    /// workspace is in flight no second one starts, so its passes never overlap and a
    /// check that does not end holds up only its own workspace's next passes. No checks
    /// configured clears the cache at once, with no task. Only written on change, so a
    /// workspace with no checks does not churn the store on every tick.
    private func startFreshnessPass(for projectId: UUID, in url: URL) {
        guard freshnessPasses[projectId] == nil else { return }
        guard projects.first(where: { $0.id == projectId })?.configChecks?.isEmpty == false else {
            if freshnessCache[projectId] != nil { freshnessCache[projectId] = nil }
            return
        }
        let token = UUID()
        let task = Task { [weak self] in
            await self?.runFreshnessChecks(for: projectId, in: url)
            if self?.freshnessPasses[projectId]?.token == token { self?.freshnessPasses[projectId] = nil }
        }
        freshnessPasses[projectId] = (token, task)
    }

    /// The scheduled pass of a workspace's checks in flight, if any. For tests, which
    /// await it where they used to await the refresh.
    package func freshnessPass(for projectId: UUID) -> Task<Void, Never>? {
        freshnessPasses[projectId]?.task
    }

    /// The scheduled pass over a workspace's checks, sorted by name. The cache rule
    /// decides first: a remembered pass that still stands runs nothing, and its
    /// result in `CheckSupervisor` stands. Otherwise the check runs through the
    /// supervisor, which records the result; a pass with a watch hash is remembered,
    /// a failure never is. A check already running (a Run now) is skipped:
    /// `runAndWait` answers nil for it.
    private func runFreshnessChecks(for projectId: UUID, in url: URL) async {
        let project = projects.first(where: { $0.id == projectId })
        let checks = project?.configChecks ?? [:]
        let shellInit = project?.configShellInit ?? []
        // Entries of checks no longer defined go, so a check removed from the file and
        // added back is not reused with no result to show.
        if let cache = freshnessCache[projectId], cache.keys.contains(where: { checks[$0] == nil }) {
            freshnessCache[projectId] = cache.filter { checks[$0.key] != nil }
        }
        for name in checks.keys.sorted() {
            guard !Task.isCancelled, let config = checks[name] else { return }
            func decide() -> FreshnessDecision {
                freshnessRule.decision(for: config, name: name, in: url,
                                       cache: freshnessCache[projectId] ?? [:], shellInit: shellInit)
            }
            var decision = decide()
            if decision == .reuse, checkSupervisor.result(projectId: projectId, name: name) == nil {
                // Remembered, but with no result to let stand: run it afresh.
                freshnessCache[projectId]?[name] = nil
                decision = decide()
            }
            guard case .run(let script, let watchHash) = decision,
                  let result = await checkSupervisor.runAndWait(projectId: projectId, name: name) else { continue }
            // The workspace may have gone while the check ran; write nothing for it.
            guard !Task.isCancelled, projects.contains(where: { $0.id == projectId }) else { return }
            if !result.actionNeeded, let watchHash {
                freshnessCache[projectId, default: [:]][name] =
                    FreshnessCacheEntry(watchHash: watchHash, command: script, result: result)
            } else {
                freshnessCache[projectId]?[name] = nil
            }
        }
    }

    /// Run now: past the cache. Forgets the check's cache entry, then starts it.
    @discardableResult
    package func runCheckNow(projectId: UUID, name: String) -> Bool {
        freshnessCache[projectId]?[name] = nil
        return checkSupervisor.run(projectId: projectId, name: name)
    }

    /// Derived from the supervisor; there is no second store of results.
    package func freshness(for projectId: UUID) -> [FreshnessResult] {
        checkSupervisor.results(for: projectId)
    }

    /// Forwards a freshly-computed working-tree fingerprint to the test
    /// supervisor, which stales any passing test whose baseline differs.
    package func forwardWorkingTreeFingerprint(_ fingerprint: String, projectId: UUID) {
        testSupervisor.applyWorkingTreeFingerprint(fingerprint, projectId: projectId)
    }

    /// A local `.git` change (commit, checkout, branch edit) was observed by the
    /// watcher: mark the git-sync check due and run due checks now so branch and
    /// ahead/behind state update immediately instead of on the next poll. Only
    /// git-sync is poked; PR/CI stay on their poll cadence so frequent local
    /// commits do not trigger network lookups. A no-op for unknown workspaces.
    package func gitDirDidChange(_ projectId: UUID, now: Date = Date()) async {
        guard projects.contains(where: { $0.id == projectId }) else { return }
        schedule.reset(ScheduleKey(projectId: projectId, kind: .gitSync))
        await runDueChecks(now: now)
    }

    /// Manual/Instant "run everything now": resets every schedule key so all
    /// checks are due, then runs them.
    package func refreshAllGitInfo() async {
        for project in projects {
            for kind in CheckKind.allCases { schedule.reset(ScheduleKey(projectId: project.id, kind: kind)) }
        }
        schedule.reset(JobPoll.key)
        await runDueChecks(now: Date())
    }

    package static func issueURL(owner: String?, repo: String?, issue: Int?) -> URL? {
        guard let owner, let repo, let issue else { return nil }
        return URL(string: "https://github.com/\(owner)/\(repo)/issues/\(issue)")
    }
    package static func prURL(owner: String?, repo: String?, pr: Int?) -> URL? {
        guard let owner, let repo, let pr else { return nil }
        return URL(string: "https://github.com/\(owner)/\(repo)/pull/\(pr)")
    }

    /// The `WIETTY_*` variables exposed to a workspace's process commands.
    /// Workspace path and name are always present; git-derived values appear
    /// only when known (they lag a refresh and are absent for non-repos), so a
    /// command referencing one is blocked until its value is available (unless
    /// the process opts into `allow_empty_vars`).
    package func processVariables(for projectId: UUID) -> [String: String] {
        guard let project = projects.first(where: { $0.id == projectId }) else { return [:] }
        var vars: [String: String] = [
            "WIETTY_WORKSPACE_PATH": project.url.path,
            "WIETTY_WORKSPACE_NAME": project.name,
        ]
        if let info = gitInfo[projectId] {
            if !info.branch.isEmpty { vars["WIETTY_BRANCH"] = info.branch }
            if let upstream = info.upstreamRef { vars["WIETTY_UPSTREAM"] = upstream }
            if let base = info.baseRef { vars["WIETTY_BASE_BRANCH"] = base }
            if let issue = info.issueNumber { vars["WIETTY_ISSUE_NUMBER"] = String(issue) }
            if let pr = info.prNumber { vars["WIETTY_PR_NUMBER"] = String(pr) }
        }
        if let (owner, repo) = ownerRepo[projectId] {
            if let owner { vars["WIETTY_OWNER"] = owner }
            if let repo { vars["WIETTY_REPO"] = repo }
        }
        return vars
    }

    package func startPeriodicRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.runDueChecks(now: Date())
                let tick = self?.checkIntervals.fast ?? 15
                try? await Task.sleep(nanoseconds: UInt64(tick) * 1_000_000_000)
            }
        }
    }

    // MARK: - Config sync

    package func isSyncEnabled(_ project: Project) -> Bool {
        configSyncEnabled.contains(project.id)
    }

    /// Writes the workspace's current rows to a new `wietty.json`, turning
    /// sync on. Records the written bytes so the watcher ignores this write. A file
    /// found in the folder is adopted instead and this returns normally, as sync is on
    /// as asked: its pending lines or its read error are the workspace's state.
    /// `syncOn` is only for sync that was already on.
    package func enableConfigSync(for projectId: UUID) throws(ConfigEditError) {
        guard let index = projects.firstIndex(where: { $0.id == projectId }) else {
            throw .unknownWorkspace
        }
        guard !configSyncEnabled.contains(projectId) else { throw .syncOn }
        // A file the store has not heard of (made outside, in a workspace that had none)
        // is the user's. It is adopted, never written over: sync is on, and it is read
        // the normal way, so lines nobody agreed to wait and nothing of them is applied.
        if ConfigFile.exists(in: projects[index].url) {
            setConfigSync(true, for: projectId)
            startWatching(projects[index])
            reconcileWithFile(projectId)
            return
        }
        let config = ConfigReconcile.config(
            from: projects[index].terminals,
            name: projects[index].configName,
            processes: projects[index].configProcesses,
            tests: projects[index].configTests,
            checks: projects[index].configChecks,
            shellInit: projects[index].configShellInit
        )
        do {
            lastConfigData[projectId] = try ConfigFile.write(config, in: projects[index].url)
        } catch {
            throw .writeFailed(error.localizedDescription)
        }
        // Written from what this workspace is already running, so there is nothing
        // here the user has not already asked for. Approving it here is what keeps
        // turning sync on from immediately asking about the user's own rows.
        approve(ConfigTrust.commands(in: config), for: projectId)
        setConfigSync(true, for: projectId)
        startWatching(projects[index])
    }

    /// Rewrites the config file to mirror the workspace's current rows, but only
    /// when sync is on and the content actually changed. Clears local-only marks
    /// for the rewritten rows (they are now present in the file again). A file that
    /// could not be written is the alert, for the callers that have nobody to tell.
    private func emitConfig(for projectId: UUID) {
        do {
            try writeConfigFile(for: projectId)
        } catch {
            if case .writeFailed(let words) = error { notices.raise(words) }
            // A file that is gone is the state sync off describes, as the watcher takes it.
            if error == .syncOff { configFileDidChange(projectId) }
        }
    }

    /// The write behind `emitConfig`, for the edits that answer for it. It writes
    /// nothing while the file waits for approval or cannot be read: the rows then
    /// say nothing the file has agreed to, and rewriting it from them would destroy
    /// the lines the user has yet to decide on, or a file they are still fixing.
    private func writeConfigFile(for projectId: UUID) throws(ConfigEditError) {
        guard let index = projects.firstIndex(where: { $0.id == projectId }) else { return }
        let project = projects[index]
        guard pendingConfigApprovals[projectId] == nil, configReadErrors[projectId] == nil else { return }
        guard ConfigFile.exists(in: project.url) else {
            // Sync on and the file gone (deleted outside, the watcher not yet heard): not a good
            // write. Without sync there is no file to keep in step, which is nothing to say.
            if configSyncEnabled.contains(projectId) { throw .syncOff }
            return
        }
        let config = ConfigReconcile.config(
            from: project.terminals, name: project.configName, processes: project.configProcesses,
            tests: project.configTests, checks: project.configChecks, shellInit: project.configShellInit
        )
        guard let data = try? config.encoded() else {
            throw .writeFailed("The workspace's configuration could not be encoded.")
        }
        if lastConfigData[projectId] == data { return }
        do {
            lastConfigData[projectId] = try ConfigFile.write(config, in: project.url)
            localOnlyTerminals.subtract(project.terminals.map(\.id))
        } catch {
            throw .writeFailed(error.localizedDescription)
        }
    }

    /// Wording for a config file that could not be read. It is the workspace's own
    /// state (`configReadErrors`) and may be shown away from the workspace, so the
    /// folder has to be named here rather than left to the surrounding UI.
    private static func configFailure(_ error: Error, in folder: URL) -> String {
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return "\(folder.lastPathComponent): \(detail)"
    }

    /// Reads the workspace config and applies it to the current rows, preserving
    /// live sessions and keeping running rows dropped by the file as local-only.
    /// No-op when the file is absent (sync off). A file that cannot be read is the
    /// workspace's own state (`configReadErrors`), not an alert.
    @discardableResult
    package func reconcileWithFile(_ projectId: UUID) -> Bool {
        readConfigFile(projectId, applying: true)
    }

    /// Reads the file and records what it says about approval and readability; with
    /// `applying` it also lays the file out, when everything in it is agreed to.
    @discardableResult
    private func readConfigFile(_ projectId: UUID, applying: Bool) -> Bool {
        guard let index = projects.firstIndex(where: { $0.id == projectId }) else { return false }
        let url = projects[index].url
        let config: WorkspaceConfig?
        do {
            config = try ConfigFile.read(in: url)
        } catch {
            setConfigReadError(Self.configFailure(error, in: url), for: projectId)
            setPendingConfigApproval(nil, for: projectId)
            return false
        }
        setConfigReadError(nil, for: projectId)
        guard let config else { return false }
        // Nothing from an unapproved file reaches the store: not the rows, not the
        // process definitions, and above all not an `auto_start` the supervisor would
        // run on the spot. Laying the rows out and waiting for a click would not be
        // enough, because a row's whole content is the line it types.
        if case .needed(let commands) = ConfigTrust.approval(
            for: config, approved: approvedCommands[projectId] ?? []
        ) {
            setPendingConfigApproval(commands, for: projectId)
            return false
        }
        setPendingConfigApproval(nil, for: projectId)
        guard applying else { return false }
        let result = ConfigReconcile.apply(config, to: projects[index].terminals)
        projects[index].terminals = result.terminals
        projects[index].configName = config.name
        projects[index].configProcesses = config.processes
        projects[index].configTests = config.tests
        projects[index].configChecks = config.checks
        projects[index].configShellInit = config.shellInit
        processes.apply(config, projectId: projectId, directory: url) { [weak self] in
            self?.processVariables(for: projectId) ?? [:]
        }
        testSupervisor.apply(config, projectId: projectId, directory: url) { [weak self] in
            self?.processVariables(for: projectId) ?? [:]
        }
        checkSupervisor.apply(config, projectId: projectId, directory: url)
        localOnlyTerminals.formUnion(result.localOnly)
        lastConfigData[projectId] = ConfigFile.rawData(in: url)
        save()
        return true
    }

    /// Only a change is written, so the observers of the set hear of changes alone.
    private func setConfigSync(_ on: Bool, for projectId: UUID) {
        guard configSyncEnabled.contains(projectId) != on else { return }
        if on { configSyncEnabled.insert(projectId) } else { configSyncEnabled.remove(projectId) }
    }

    private func setPendingConfigApproval(_ lines: [String]?, for projectId: UUID) {
        guard pendingConfigApprovals[projectId] != lines else { return }
        pendingConfigApprovals[projectId] = lines
    }

    private func setConfigReadError(_ message: String?, for projectId: UUID) {
        guard configReadErrors[projectId] != message else { return }
        configReadErrors[projectId] = message
    }

    private func startWatching(_ project: Project) {
        guard watchers[project.id] == nil, ConfigFile.exists(in: project.url) else { return }
        let id = project.id
        let watcher = ConfigWatcher(folder: project.url) { [weak self] in
            self?.configFileDidChange(id)
        }
        watchers[id] = watcher
        watcher.start()
    }

    private func stopWatching(_ projectId: UUID) {
        watchers[projectId]?.stop()
        watchers[projectId] = nil
    }

    private func startGitWatching(_ project: Project) {
        guard gitWatchers[project.id] == nil else { return }
        let id = project.id
        let watcher = GitDirWatcher(workspace: project.url) { [weak self] in
            Task { await self?.gitDirDidChange(id) }
        }
        gitWatchers[id] = watcher
        watcher.start()
    }

    private func stopGitWatching(_ projectId: UUID) {
        gitWatchers[projectId]?.stop()
        gitWatchers[projectId] = nil
    }

    /// Watcher callback. If the file was deleted, the workspace is no longer in
    /// sync: its last-seen bytes, change signal, pending lines and read error go,
    /// the applied definitions stay, and the folder watcher stays armed so a later
    /// external re-create is still detected. Otherwise the workspace is in sync, a
    /// workspace with pending lines or a read error reads the file again (applying
    /// nothing), and the change signal rises when the on-disk bytes differ from
    /// what we last saw.
    package func configFileDidChange(_ projectId: UUID) {
        guard let index = projects.firstIndex(where: { $0.id == projectId }) else { return }
        let url = projects[index].url
        guard ConfigFile.exists(in: url) else {
            lastConfigData[projectId] = nil
            setConfigSync(false, for: projectId)
            configChangedOnDisk.remove(projectId)
            setPendingConfigApproval(nil, for: projectId)
            setConfigReadError(nil, for: projectId)
            return
        }
        setConfigSync(true, for: projectId)
        if pendingConfigApprovals[projectId] != nil || configReadErrors[projectId] != nil {
            readConfigFile(projectId, applying: false)
        }
        if ConfigFile.rawData(in: url) != lastConfigData[projectId] {
            configChangedOnDisk.insert(projectId)
        }
    }

    /// User applied a detected change: reconcile rows from the file and clear the
    /// signal, but only when the file was applied. A file that brings lines nobody
    /// has agreed to, or cannot be read, leaves it set.
    package func applyConfigChanges(for projectId: UUID) throws(ConfigEditError) {
        guard projects.contains(where: { $0.id == projectId }) else { throw .unknownWorkspace }
        if reconcileWithFile(projectId) {
            configChangedOnDisk.remove(projectId)
        }
    }

    /// Agrees to lines of one workspace's file and applies the file. With nothing
    /// pending it does nothing, so two clients approving at once is no error. Lines
    /// of the file that are still unapproved are the new pending lines.
    package func approveConfig(commands: [String], for projectId: UUID) throws(ConfigEditError) {
        guard projects.contains(where: { $0.id == projectId }) else { throw .unknownWorkspace }
        guard pendingConfigApprovals[projectId] != nil else { return }
        // Only a line that waits is approved: a client cannot agree in advance to a line
        // that a later file brings.
        let pending = Set(pendingConfigApprovals[projectId] ?? [])
        approve(commands.filter(pending.contains), for: projectId)
        if reconcileWithFile(projectId) {
            configChangedOnDisk.remove(projectId)
        }
    }

    /// Records lines as agreed to for one workspace.
    package func approve(_ commands: [String], for projectId: UUID) {
        guard !commands.isEmpty else { return }
        approvedCommands[projectId, default: []].formUnion(commands)
    }

    // MARK: - Editing the workspace config
    //
    // The methods below change what a workspace's `wietty.json` says: its `shell_init`,
    // agents, terminals, processes, tests and checks. Each mutates a copy of the `Project`
    // and goes through `editConfig`, so a change made here behaves
    // exactly like the same change reconciled from disk, minus the approval prompt:
    // whoever asks for it is the consent the prompt would otherwise ask for, the same
    // standing `enableConfigSync` relies on.
    //
    // The store is the guard, not the caller. An edit is refused, and nothing changes
    // in memory or on disk, while sync is off (there is no file to keep in step),
    // while the file's lines wait for approval (an edit would approve them) and while
    // the file cannot be read (it would be written over). The control channel's
    // `config.*` methods are the callers (every section's Edit workspace page reaches
    // them through its store), and they and any later caller are told why by the error
    // they get.

    /// The one check every edit starts with. Returns the workspace's index.
    private func guardConfigEdit(_ projectId: UUID) throws(ConfigEditError) -> Int {
        guard let index = projects.firstIndex(where: { $0.id == projectId }) else {
            throw .unknownWorkspace
        }
        guard configSyncEnabled.contains(projectId) else { throw .syncOff }
        guard configReadErrors[projectId] == nil else { throw .unreadable }
        guard pendingConfigApprovals[projectId] == nil else { throw .approvalPending }
        return index
    }

    /// A name as it is stored: trimmed, and never empty.
    private func settledName(_ name: String) throws(ConfigEditError) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .emptyName }
        return trimmed
    }

    /// The one path every config edit goes through, so that it takes effect everywhere
    /// or nowhere. After the guard, `mutate` changes a copy of the workspace (and throws
    /// its refusal before anything is touched); the copy is put in place, the file is
    /// written from it, and only a write that succeeded goes on: the lines the config
    /// now runs are agreed to, the three supervisors are handed the definitions, the
    /// store is saved and `then` runs (a removed row releases its session). A write that
    /// fails (a file that cannot be written or encoded, which is `writeFailed`, or that is gone
    /// while sync is on, which is `syncOff` and is handled as the watcher handles a deleted file) puts the workspace back exactly as it was, approves nothing, touches no
    /// supervisor and saves nothing, so a retry is a first attempt. It throws `writeFailed`,
    /// or `syncOff` for the file that is gone.
    /// A mutation that changes nothing commits nothing.
    private func editConfig(_ projectId: UUID, then: () -> Void = {},
                            _ mutate: (inout Project) throws(ConfigEditError) -> Void) throws(ConfigEditError) {
        let index = try guardConfigEdit(projectId)
        let snapshot = projects[index]
        var edited = snapshot
        try mutate(&edited)
        guard edited != snapshot else { return }
        projects[index] = edited
        do {
            try writeConfigFile(for: projectId)
        } catch {
            projects[index] = snapshot
            // A file that is gone is the state sync off describes; bring the set in line.
            if error == .syncOff { configFileDidChange(projectId) }
            throw error
        }
        let config = ConfigReconcile.config(
            from: edited.terminals, name: edited.configName, processes: edited.configProcesses,
            tests: edited.configTests, checks: edited.configChecks, shellInit: edited.configShellInit
        )
        // The edit is the user asking for it, so nothing here needs a second question.
        approve(ConfigTrust.commands(in: config), for: projectId)
        processes.apply(config, projectId: projectId, directory: edited.url) { [weak self] in
            self?.processVariables(for: projectId) ?? [:]
        }
        testSupervisor.apply(config, projectId: projectId, directory: edited.url) { [weak self] in
            self?.processVariables(for: projectId) ?? [:]
        }
        checkSupervisor.apply(config, projectId: projectId, directory: edited.url)
        save()
        then()
    }

    /// Replaces the workspace-wide `shell_init` lines. Blank lines are dropped and
    /// an empty result is stored as absent, so the key leaves the file rather than
    /// lingering as `"shell_init": []`.
    package func setShellInit(_ lines: [String], for projectId: UUID) throws(ConfigEditError) {
        let kept = lines.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            p.configShellInit = kept.isEmpty ? nil : kept
        }
    }

    /// Adds a process definition under a new name. An empty name is `emptyName` and a
    /// taken one `nameTaken`, so the add form can keep what the user typed.
    package func addProcess(name: String, config: ProcessConfig, for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            let trimmed = try settledName(name)
            var procs = p.configProcesses ?? [:]
            guard procs[trimmed] == nil else { throw .nameTaken }
            procs[trimmed] = config
            p.configProcesses = procs
        }
    }

    /// Applies an edit to an existing process row, renaming it when the name
    /// changed. `itemGone` when the original is not there (renamed or removed by
    /// someone else meanwhile), `emptyName` for an empty name and `nameTaken` for a
    /// rename onto a different existing process.
    package func updateProcess(originalName: String, name: String, config: ProcessConfig,
                       for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            guard var procs = p.configProcesses, procs[originalName] != nil else { throw .itemGone }
            let trimmed = try settledName(name)
            guard trimmed == originalName || procs[trimmed] == nil else { throw .nameTaken }
            procs[originalName] = nil
            procs[trimmed] = config
            p.configProcesses = procs
        }
    }

    /// Removes a process definition. Clears the section to absent when it empties.
    package func removeProcess(name: String, for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            guard var procs = p.configProcesses, procs[name] != nil else { throw .unknownItem }
            procs[name] = nil
            p.configProcesses = procs.isEmpty ? nil : procs
        }
    }

    /// Adds a test definition under a new name. Same refusals as `addProcess`.
    package func addTest(name: String, config: TestConfig, for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            let trimmed = try settledName(name)
            var tests = p.configTests ?? [:]
            guard tests[trimmed] == nil else { throw .nameTaken }
            tests[trimmed] = config
            p.configTests = tests
        }
    }

    /// Applies an edit to an existing test row, renaming it when the name changed.
    /// Same refusals as `updateProcess`.
    package func updateTest(originalName: String, name: String, config: TestConfig,
                    for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            guard var tests = p.configTests, tests[originalName] != nil else { throw .itemGone }
            let trimmed = try settledName(name)
            guard trimmed == originalName || tests[trimmed] == nil else { throw .nameTaken }
            tests[originalName] = nil
            tests[trimmed] = config
            p.configTests = tests
        }
    }

    /// Removes a test definition. Clears the section to absent when it empties.
    package func removeTest(name: String, for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            guard var tests = p.configTests, tests[name] != nil else { throw .unknownItem }
            tests[name] = nil
            p.configTests = tests.isEmpty ? nil : tests
        }
    }

    /// Adds a freshness-check definition under a new name. Same refusals as
    /// `addTest`.
    package func addCheck(name: String, config: CheckConfig, for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            let trimmed = try settledName(name)
            var checks = p.configChecks ?? [:]
            guard checks[trimmed] == nil else { throw .nameTaken }
            checks[trimmed] = config
            p.configChecks = checks
        }
    }

    /// Applies an edit to an existing check row, renaming it when the name changed.
    /// Same refusals as `updateTest`.
    package func updateCheck(originalName: String, name: String, config: CheckConfig,
                     for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            guard var checks = p.configChecks, checks[originalName] != nil else { throw .itemGone }
            let trimmed = try settledName(name)
            guard trimmed == originalName || checks[trimmed] == nil else { throw .nameTaken }
            checks[originalName] = nil
            checks[trimmed] = config
            p.configChecks = checks
        }
    }

    /// Removes a check definition. Clears the section to absent when it empties, and
    /// drops any stored result for it so the marker does not keep asking for a check
    /// that no longer exists.
    package func removeCheck(name: String, for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId, then: { [self] in freshnessCache[projectId]?[name] = nil }) {
            (p: inout Project) throws(ConfigEditError) in
            guard var checks = p.configChecks, checks[name] != nil else { throw .unknownItem }
            checks[name] = nil
            p.configChecks = checks.isEmpty ? nil : checks
        }
    }

    /// Adds a declared agent row: a row with no session yet, exactly what a
    /// `wietty.json` agent entry is. `type` is the line it runs (`claude` for the
    /// default). `emptySlot` for an empty slot and `slotTaken` for one already used
    /// by another agent row, since the file matches rows to entries by slot.
    package func addAgentRow(slot: String, type: String, prefix: String = "", fixedNaming: Bool = false,
                     for projectId: UUID) throws(ConfigEditError) {
        try addConfigRow(kind: .claude, slot: slot, type: type, prefix: prefix,
                         fixedNaming: fixedNaming, for: projectId)
    }

    /// Adds a declared terminal row (a label). Refuses an empty or duplicate slot.
    package func addTerminalRow(slot: String, for projectId: UUID) throws(ConfigEditError) {
        try addConfigRow(kind: .terminal, slot: slot, type: ConfigReconcile.defaultAgentType,
                         prefix: "", fixedNaming: false, for: projectId)
    }

    private func addConfigRow(kind: TerminalKind, slot: String, type: String, prefix: String,
                              fixedNaming: Bool, for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            let trimmed = slot.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw .emptySlot }
            guard !p.terminals.contains(where: { $0.kind == kind && $0.slot == trimmed }) else {
                throw .slotTaken
            }
            // `claude` carries no line of its own, the way a hand written file means it.
            let command = kind == .claude && type != ConfigReconcile.defaultAgentType ? type : nil
            p.terminals.append(
                TerminalRef(label: trimmed, sessionId: "", kind: kind, slot: trimmed, command: command,
                            fixedNaming: fixedNaming, prefix: prefix)
            )
        }
    }

    /// Edits a declared row in place: it keeps its id and its session. The slot must
    /// stay unique for its kind. For an agent row, `type` is the line it runs; it is
    /// applied only while the row is idle, because a running session keeps the line it was
    /// started with (the same rule `ConfigReconcile.apply` follows). `prefix` and
    /// `fixedNaming` are display and apply even to a running agent row; both are
    /// ignored for a terminal row. `unknownRow`, `emptySlot` or `slotTaken` when it
    /// cannot be applied.
    package func updateConfigRow(_ refId: UUID, slot: String, type: String, prefix: String,
                         fixedNaming: Bool, for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            guard let tIndex = p.terminals.firstIndex(where: { $0.id == refId }) else { throw .unknownRow }
            let kind = p.terminals[tIndex].kind
            let trimmed = slot.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw .emptySlot }
            let collides = p.terminals.contains { $0.id != refId && $0.kind == kind && $0.slot == trimmed }
            guard !collides else { throw .slotTaken }
            p.terminals[tIndex].slot = trimmed
            p.terminals[tIndex].label = trimmed
            if kind == .claude {
                if p.terminals[tIndex].sessionId.isEmpty {
                    p.terminals[tIndex].command = type == ConfigReconcile.defaultAgentType ? nil : type
                }
                p.terminals[tIndex].prefix = prefix
                p.terminals[tIndex].fixedNaming = fixedNaming
            }
        }
    }

    /// Removes a declared row and closes the terminal it named, as `removeTerminal`
    /// does for the window: the row was the only way to reach the session. The file
    /// is rewritten without it first; the session is released only once that worked.
    package func removeConfigRow(_ refId: UUID, for projectId: UUID) throws(ConfigEditError) {
        var sessionId = ""
        try editConfig(projectId, then: { [self] in
            forgetTerminal(refId)
            releaseOrphaned([sessionId])
        }) { (p: inout Project) throws(ConfigEditError) in
            guard let tIndex = p.terminals.firstIndex(where: { $0.id == refId }) else { throw .unknownRow }
            sessionId = p.terminals[tIndex].sessionId
            p.terminals.remove(at: tIndex)
        }
    }

    /// Gives a row index `to` among the rows of its kind. The two kinds stay
    /// contiguous the way the file writes them, agents then terminals; every row
    /// keeps its id and its session. `badPosition` for an index the kind has no row
    /// at, and a move to the row's own index changes nothing and commits nothing.
    package func moveConfigRow(_ refId: UUID, to index: Int, for projectId: UUID) throws(ConfigEditError) {
        try editConfig(projectId) { (p: inout Project) throws(ConfigEditError) in
            guard let row = p.terminals.first(where: { $0.id == refId }) else { throw .unknownRow }
            var ofKind = p.terminals.filter { $0.kind == row.kind }
            let others = p.terminals.filter { $0.kind != row.kind }
            guard index >= 0, index < ofKind.count else { throw .badPosition }
            guard let from = ofKind.firstIndex(where: { $0.id == refId }), from != index else { return }
            ofKind.insert(ofKind.remove(at: from), at: index)
            p.terminals = row.kind == .claude ? ofKind + others : others + ofKind
        }
    }

    private func load(cfg: [String: String], migrating: Bool, from old: UserDefaults?) {
        projects = migrating ? Self.migrateWorkspaces(from: old, key: storageKey)
                             : Self.workspaces(from: cfg)
        for project in projects {
            if ConfigFile.exists(in: project.url) {
                setConfigSync(true, for: project.id)
                reconcileWithFile(project.id)
                startWatching(project)
            }
            startGitWatching(project)
        }
    }

    /// Workspaces as this build wrote them: plain folder paths, no security-scoped
    /// bookmark.
    private static func workspaces(from cfg: [String: String]) -> [Project] {
        var loaded: [Project] = []
        var index = 0
        while let path = cfg["\(SettingsKeys.workspacePrefix)\(index).path"] {
            let base = "\(SettingsKeys.workspacePrefix)\(index)"
            var terminals: [TerminalRef] = []
            var t = 0
            while let label = cfg["\(base).terminal.\(t).label"] {
                let tk = "\(base).terminal.\(t)"
                terminals.append(TerminalRef(
                    id: cfg["\(tk).id"].flatMap { UUID(uuidString: $0) } ?? UUID(),
                    label: label,
                    sessionId: cfg["\(tk).session-id"] ?? "",
                    kind: TerminalKind(rawValue: cfg["\(tk).kind"] ?? "") ?? .terminal,
                    slot: cfg["\(tk).slot"] ?? label,
                    command: cfg["\(tk).command"],
                    fixedNaming: cfg["\(tk).fixed-naming"] == "true",
                    prefix: cfg["\(tk).prefix"] ?? ""
                ))
                t += 1
            }
            loaded.append(Project(
                id: cfg["\(base).id"].flatMap { UUID(uuidString: $0) } ?? UUID(),
                url: URL(fileURLWithPath: path).standardizedFileURL,
                terminals: terminals,
                displayName: cfg["\(base).name"],
                windowId: cfg["\(base).window-id"],
                groupId: cfg["\(base).group-id"].flatMap { UUID(uuidString: $0) },
                terminalSeq: cfg["\(base).terminal-seq"].flatMap(Int.init) ?? 0,
                claudeSeq: cfg["\(base).claude-seq"].flatMap(Int.init) ?? 0,
                collapsed: cfg["\(base).collapsed"] == "true"
            ))
            index += 1
        }
        return loaded
    }

    /// The old `[Data]` of security-scoped bookmarks, resolved to paths once so the
    /// next write is plain text. A bookmark that no longer resolves is dropped, the
    /// same as the previous loader did.
    private static func migrateWorkspaces(from defaults: UserDefaults?, key: String) -> [Project] {
        guard let dataArray = defaults?.array(forKey: key) as? [Data] else { return [] }
        let decoder = JSONDecoder()
        return dataArray.compactMap { data -> Project? in
            guard let record = try? decoder.decode(StoredProject.self, from: data) else { return nil }
            var isStale = false
            guard let url = try? URL(resolvingBookmarkData: record.bookmark, options: [],
                                     relativeTo: nil, bookmarkDataIsStale: &isStale) else { return nil }
            return Project(
                id: record.id, url: url.standardizedFileURL, terminals: record.terminals,
                displayName: record.displayName, windowId: record.windowId,
                terminalSeq: record.terminalSeq, claudeSeq: record.claudeSeq,
                collapsed: record.collapsed
            )
        }
    }

    /// The single write for every user-facing setting: scalars, agents, approvals, and
    /// workspaces, all rebuilt from the store's current state. Called from each
    /// setting's `didSet` and from `save()`, so the file always mirrors what the app
    /// holds. The secret is not here.
    ///
    /// Reported on failure rather than dropped: silence would leave the file and the
    /// screen disagreeing, with the change the user just made gone at the next launch.
    /// Returns whether the write happened, which the first-launch migration uses to
    /// decide whether it is safe to drop the old `UserDefaults` keys.
    @discardableResult
    private func persistSettings() -> Bool {
        if holdsSaves { return true }
        let wrote = writeSettings()
        // Reported here rather than inside the writer, because this is the object
        // with somewhere to put it: a notice is what the UI shows.
        if let failure = settingsWriter.lastError { notices.raise(failure) }
        return wrote
    }

    /// The one call of the writer. A write that succeeded has put a migrating launch's
    /// window pairs in `config`, so they are emitted no more.
    private func writeSettings() -> Bool {
        let wrote = settingsWriter.write()
        if wrote { migratedWindowPairs = [] }
        return wrote
    }

    /// The store's lines of the file, in the order they were always written in. Every
    /// managed scalar except the window's (`UIPreferencesKeys`), which are in
    /// `frontend` now: a line of theirs in `config` is kept, unread and unowned.
    package var ownedKeys: Set<String> {
        SettingsKeys.scalars.subtracting(UIPreferencesKeys.all)
    }

    package var settingsPairs: [(key: String, value: String)] {
        var pairs: [(key: String, value: String)] = [
            (SettingsKeys.notificationSource, notificationSource.stored),
            (SettingsKeys.checkIntervalFast, String(checkIntervals.fast)),
            (SettingsKeys.checkIntervalNormal, String(checkIntervals.normal)),
            (SettingsKeys.checkIntervalSlow, String(checkIntervals.slow)),
            (SettingsKeys.remoteEnabled, remoteEnabled ? "true" : "false"),
            (SettingsKeys.remotePort, String(remotePort)),
            (SettingsKeys.mcpPort, String(mcpPort)),
            (SettingsKeys.scrollbackLines, String(scrollbackLines)),
        ]
        for (i, agent) in agents.enumerated() {
            pairs.append(("\(SettingsKeys.agentPrefix)\(i).name", agent.name))
            pairs.append(("\(SettingsKeys.agentPrefix)\(i).command", agent.command))
            pairs.append(("\(SettingsKeys.agentPrefix)\(i).args", agent.defaultArguments))
        }
        for (i, group) in groups.enumerated() {
            pairs.append(("\(SettingsKeys.groupPrefix)\(i).id", group.id.uuidString))
            pairs.append(("\(SettingsKeys.groupPrefix)\(i).name", group.name))
        }
        // The resolved selection rather than the stored one, so a removed group's id
        // leaves the file on the next write.
        if let selectedGroupId {
            pairs.append((SettingsKeys.selectedGroup, selectedGroupId.uuidString))
        }
        // Sorted so the file is stable: an unordered set would reshuffle the lines on
        // every write and read as a change to anyone diffing the file.
        for (id, commands) in approvedCommands.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            for (i, command) in commands.sorted().enumerated() {
                pairs.append(("\(SettingsKeys.approvedPrefix)\(id.uuidString).\(i)", command))
            }
        }
        for (i, project) in projects.enumerated() {
            pairs.append(contentsOf: Self.workspacePairs(project, index: i))
        }
        // Empty except until a migrating launch's first write that succeeds.
        pairs.append(contentsOf: migratedWindowPairs)
        return pairs
    }

    private static func workspacePairs(_ project: Project, index: Int) -> [(key: String, value: String)] {
        let base = "\(SettingsKeys.workspacePrefix)\(index)"
        var pairs: [(key: String, value: String)] = [
            ("\(base).path", project.url.standardizedFileURL.path),
            ("\(base).id", project.id.uuidString),
            ("\(base).collapsed", project.collapsed ? "true" : "false"),
            ("\(base).terminal-seq", String(project.terminalSeq)),
            ("\(base).claude-seq", String(project.claudeSeq)),
        ]
        if let name = project.displayName { pairs.append(("\(base).name", name)) }
        if let windowId = project.windowId { pairs.append(("\(base).window-id", windowId)) }
        if let groupId = project.groupId { pairs.append(("\(base).group-id", groupId.uuidString)) }
        for (t, ref) in project.terminals.enumerated() {
            let tk = "\(base).terminal.\(t)"
            pairs.append(("\(tk).id", ref.id.uuidString))
            pairs.append(("\(tk).label", ref.label))
            pairs.append(("\(tk).kind", ref.kind.rawValue))
            pairs.append(("\(tk).slot", ref.slot))
            // The app mostly mints ghostty-prefixed ids that `clearDeadSessions` wipes
            // on the next launch, so this is usually empty by the time it is read back.
            // It is still persisted: the clearing reads it to know what to clear, and a
            // non-prefixed id from another substrate is meant to survive.
            if !ref.sessionId.isEmpty { pairs.append(("\(tk).session-id", ref.sessionId)) }
            if let command = ref.command { pairs.append(("\(tk).command", command)) }
            // Written only when set, the way `command` is, so a plain row stays two
            // lines rather than sprouting `fixed-naming = false` and an empty prefix.
            if ref.fixedNaming { pairs.append(("\(tk).fixed-naming", "true")) }
            if !ref.prefix.isEmpty { pairs.append(("\(tk).prefix", ref.prefix)) }
        }
        return pairs
    }

    private func save() { persistSettings() }
}
