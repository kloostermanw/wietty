import Foundation
import os
import WiettyShared

package extension ControlLog {
    static let dispatcher = Logger(subsystem: "eu.kloosterman.wietty", category: "control")
}

/// Maps a control channel method and its params onto `ProjectStore`, and answers a
/// result or an error. It knows no transport: a `ControlSession` hands it what a
/// client asked and writes back what it answers.
///
/// Three rules hold for every method.
///
/// A row is named by its id, never by a session id, because a row keeps its id
/// through a restart and a row that was never opened has no session to name.
///
/// No method moves anybody's pane. The client that asked shows the terminal in its
/// own pane, so the store's open, activate and restart are called with `show:
/// false`, and the service asks for nothing when a terminal is closed. What a pane
/// shows after a restart, a revival or a close is each client's own business, the
/// window of the Mac that serves included: a selection names a row, the pane
/// follows the session the row has, and when the row leaves, the client picks
/// another (`SelectionAfterRemoval` in the app). So a restart by a client leaves
/// that window on the row it showed, with whatever covered it (Settings, a log, a
/// row of another Mac) still in front.
///
/// A request's failure goes back to the client that asked and nowhere else: this type
/// calls only the store's throwing variants and raises no notice of the store (the
/// alerts of the Mac that serves). A save that fails after a request succeeded is the
/// store's to raise, as `docs/remote-access.md` says under "Known limit". What the store itself leaves as state is
/// every client's to read, not a failure of the one that asked: `workspace.create`
/// on a folder that holds a `wietty.json` reconciles with it, as adding the folder in
/// the window does, so a file that cannot be read is that workspace's `error` and
/// lines nobody approved are its `pending` in the `config` part, and the result says
/// `needs_approval`. Any client can then approve them (`config.approve`). The Mac
/// that serves raises no sheet of its own for them: every client marks the card from
/// `pending`, and the sheet opens by itself only on the client that added the workspace.
@MainActor
package final class ControlDispatcher {
    private let store: ProjectStore
    /// The server user's home folder: where `fs.list` starts and what `~` means.
    private let home: String
    /// What `fs.list` reads folders with. A test passes one that records the thread.
    private nonisolated(unsafe) let listingFileManager: FileManager

    /// The refresh of git state that `git.refresh` started and that still runs.
    private var refresh: Task<Void, Never>?
    /// A `git.refresh` arrived while a pass was running, and one more pass is owed.
    private var refreshRequestedAgain = false
    /// How many passes of the refresh `git.refresh` has started. For tests and logs.
    package private(set) var refreshesStarted = 0
    /// Whether a refresh that `git.refresh` started still runs. For tests and logs.
    package var isRefreshing: Bool { refresh != nil }

    package init(store: ProjectStore,
                 home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                 listingFileManager: FileManager = .default,
                 primaryAddress: @escaping @MainActor () -> String? = { LocalNetwork.primaryIPv4() }) {
        self.store = store
        self.home = home
        self.listingFileManager = listingFileManager
        self.primaryAddress = primaryAddress
    }

    /// The seven methods that change the server's settings and agent list, `notice.dismiss`,
    /// `terminal.set_profile` and `server.stop`. Only a session of the local socket may call them: any other
    /// is answered as for a method that does not exist.
    package static let localOnlyMethods: Set<String> = [
        ControlMethod.settingsUpdate, ControlMethod.settingsRestartMCP, ControlMethod.settingsRemoteAccess,
        ControlMethod.agentCreate, ControlMethod.agentUpdate, ControlMethod.agentMove, ControlMethod.agentDelete,
        ControlMethod.noticeDismiss, ControlMethod.terminalSetProfile, ControlMethod.serverStop,
    ]

    /// What `settings.restart_mcp` does. Set by whoever owns the MCP host.
    package var onRestartMCP: @MainActor () -> Void = {}

    /// What `terminal.set_profile` does with a profile it accepted, handed with the
    /// params as they arrived. Set by whoever owns the terminals.
    package var onTerminalProfile: @MainActor (TerminalProfile, TerminalProfileSettings) -> Void = { _, _ in }

    /// What `server.stop` does once it has been answered. Set by whoever owns the
    /// process (`wietty-server` always does); while nil the method is refused, which
    /// today happens only for a `CoreRuntime` nobody gave a handler, such as a test's.
    package var onServerStop: (@MainActor () -> Void)?

    /// How long after the answer the handler runs, so the answer is on its way first.
    package var stopDelay: Duration = .milliseconds(100)

    /// Whether a `server.stop` has been taken. A second one is answered like the first
    /// and schedules nothing, so the handler runs once.
    private var stopScheduled = false

    /// The address `settings.remote_access` builds its URL on.
    private let primaryAddress: @MainActor () -> String?

    /// Starts a refresh of every workspace's git state. `git.refresh` answers at
    /// once and the state carries the result, part by part as the lookups come in. A
    /// session answers its requests one at a time, so a refresh that was awaited
    /// would hold every terminal action of the same connection for as long as the
    /// lookups take, network ones included.
    ///
    /// One pass runs at a time, and it is the dispatcher's, so it is shared by every
    /// client of both transports. A request that arrives while a pass runs starts
    /// none, and is not dropped either: the pass may already be past the workspace
    /// the request was made for (a press right after a push). So one more pass is
    /// owed, and it starts when the running one ends: one, however many requests
    /// arrived meanwhile.
    ///
    /// This is here and not in `ProjectStore.refreshAllGitInfo()`, whose other
    /// callers await a run of their own and would otherwise return before anything
    /// was looked up.
    ///
    /// The task holds the store and nothing of a transport. It ends when the
    /// lookups do, also after the servers were stopped: it then changes a store
    /// nobody is sent, and nothing waits for it. A lookup that never returns keeps
    /// the pass running, and later requests then start nothing.
    private func startRefresh() {
        guard refresh == nil else {
            refreshRequestedAgain = true
            return
        }
        refreshesStarted += 1
        refresh = Task { @MainActor [weak self, store] in
            await store.refreshAllGitInfo()
            guard let self else { return }
            self.refresh = nil
            if self.refreshRequestedAgain {
                self.refreshRequestedAgain = false
                self.startRefresh()
            }
        }
    }

    /// A JSON object on success. Never throws: every failure is a `ControlError`.
    ///
    /// - Parameter local: whether the asking session is one of the local socket. The nine
    ///   methods of `localOnlyMethods` are answered for those only.
    package func handle(method: String, params: Data, local: Bool = false) async -> Result<Data, ControlError> {
        if !local, Self.localOnlyMethods.contains(method) { return .failure(Self.unknownMethod) }
        do {
            switch method {
            case ControlMethod.terminalOpen:
                return .success(try await open(try decode(TerminalOpenParams.self, from: params)))
            case ControlMethod.terminalActivate:
                return .success(try await activate(try decode(TerminalParams.self, from: params)))
            case ControlMethod.terminalRestart:
                return .success(try await restart(try decode(TerminalParams.self, from: params)))
            case ControlMethod.terminalStop:
                return .success(try await stop(try decode(TerminalParams.self, from: params)))
            case ControlMethod.terminalClose:
                return .success(try await close(try decode(TerminalParams.self, from: params)))
            case ControlMethod.terminalRename:
                return .success(try rename(try decode(TerminalRenameParams.self, from: params)))
            case ControlMethod.terminalSend:
                return .success(try await send(try decode(TerminalSendParams.self, from: params)))
            case ControlMethod.terminalClearAttention:
                return .success(try clearAttention(try decode(TerminalParams.self, from: params)))
            case ControlMethod.gitRefresh:
                // No params to read, so whatever came with it is not looked at.
                startRefresh()
                return .success(ControlJSON.emptyObject)
            case ControlMethod.workspaceCreate:
                return .success(try createWorkspace(try decode(WorkspaceCreateParams.self, from: params)))
            case ControlMethod.workspaceDelete:
                return .success(try deleteWorkspace(try decode(WorkspaceParams.self, from: params)))
            case ControlMethod.workspaceRename:
                return .success(try renameWorkspace(try decode(WorkspaceRenameParams.self, from: params)))
            case ControlMethod.workspaceMove:
                return .success(try moveWorkspace(try decode(WorkspaceMoveParams.self, from: params)))
            case ControlMethod.workspaceSetCollapsed:
                return .success(try setCollapsed(try decode(WorkspaceCollapsedParams.self, from: params)))
            case ControlMethod.workspaceSetGroup:
                return .success(try setGroup(try decode(WorkspaceGroupParams.self, from: params)))
            case ControlMethod.groupCreate:
                return .success(try createGroup(try decode(GroupCreateParams.self, from: params)))
            case ControlMethod.groupRename:
                return .success(try renameGroup(try decode(GroupRenameParams.self, from: params)))
            case ControlMethod.groupDelete:
                return .success(try deleteGroup(try decode(GroupParams.self, from: params)))
            case ControlMethod.groupMove:
                return .success(try moveGroup(try decode(GroupMoveParams.self, from: params)))
            case ControlMethod.groupSelect:
                return .success(try selectGroup(try decode(GroupSelectParams.self, from: params)))
            case ControlMethod.jobStart:
                return .success(try startJob(try decode(JobRef.self, from: params)))
            case ControlMethod.jobStop:
                return .success(try resolve(try decode(JobRef.self, from: params)) { $0.stop() })
            case ControlMethod.jobRestart:
                return .success(try restartJob(try decode(JobRef.self, from: params)))
            case ControlMethod.jobKill:
                return .success(try resolve(try decode(JobRef.self, from: params)) { $0.kill() })
            case ControlMethod.jobClearLog:
                return .success(try resolve(try decode(JobRef.self, from: params)) { $0.clearLog() })
            case ControlMethod.jobRunAllTests:
                return .success(try runAllTests(try decode(WorkspaceJobsParams.self, from: params)))
            case ControlMethod.configApprove:
                return .success(try approveConfig(try decode(ConfigApproveParams.self, from: params)))
            case ControlMethod.configEnableSync:
                return .success(try enableConfigSync(try decode(WorkspaceParams.self, from: params)))
            case ControlMethod.configApply:
                return .success(try applyConfig(try decode(WorkspaceParams.self, from: params)))
            case ControlMethod.configItemSet:
                return .success(try setConfigItem(try decode(ConfigItemSetParams.self, from: params)))
            case ControlMethod.configItemRemove:
                return .success(try removeConfigItem(try decode(JobRef.self, from: params)))
            case ControlMethod.configRowAdd:
                return .success(try addConfigRow(try decode(ConfigRowAddParams.self, from: params)))
            case ControlMethod.configRowUpdate:
                return .success(try updateConfigRow(try decode(ConfigRowUpdateParams.self, from: params)))
            case ControlMethod.configRowRemove:
                return .success(try removeConfigRow(try decode(ConfigRowParams.self, from: params)))
            case ControlMethod.configRowMove:
                return .success(try moveConfigRow(try decode(ConfigRowMoveParams.self, from: params)))
            case ControlMethod.configSetShellInit:
                return .success(try setShellInit(try decode(ConfigShellInitParams.self, from: params)))
            case ControlMethod.fsList:
                return .success(try await listDirectory(try decode(DirectoryListParams.self, from: params)))
            case ControlMethod.settingsUpdate:
                return .success(try updateSettings(try decode(SettingsUpdateParams.self, from: params)))
            case ControlMethod.settingsRestartMCP:
                // No params to read, so whatever came with it is not looked at.
                onRestartMCP()
                return .success(ControlJSON.emptyObject)
            case ControlMethod.settingsRemoteAccess:
                return .success(try remoteAccess())
            case ControlMethod.agentCreate:
                return .success(try createAgent(try decode(AgentCreateParams.self, from: params)))
            case ControlMethod.agentUpdate:
                return .success(try updateAgent(try decode(AgentUpdateParams.self, from: params)))
            case ControlMethod.agentMove:
                return .success(try moveAgent(try decode(AgentMoveParams.self, from: params)))
            case ControlMethod.agentDelete:
                return .success(try deleteAgent(try decode(AgentParams.self, from: params)))
            case ControlMethod.noticeDismiss:
                // An id that is not open is answered the same: the notice is gone, as asked.
                store.notices.dismiss(id: try decode(NoticeParams.self, from: params).notice)
                return .success(ControlJSON.emptyObject)
            case ControlMethod.terminalSetProfile:
                let settings = try decode(TerminalProfileSettings.self, from: params)
                let profile: TerminalProfile
                do {
                    profile = try TerminalProfile(settings: settings)
                } catch let refusal as TerminalProfileRefusal {
                    throw ControlError(code: Code.invalid, message: "Invalid \(refusal.field).")
                }
                onTerminalProfile(profile, settings)
                return .success(ControlJSON.emptyObject)
            case ControlMethod.serverStop:
                guard let handler = onServerStop else {
                    throw ControlError(code: Code.failed, message: "This server cannot be stopped by request.")
                }
                guard !stopScheduled else { return .success(ControlJSON.emptyObject) }
                stopScheduled = true
                let delay = stopDelay
                Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    handler()
                }
                return .success(ControlJSON.emptyObject)
            default:
                return .failure(Self.unknownMethod)
            }
        } catch let error as ControlError {
            return .failure(Self.logged(error, method: method))
        } catch {
            return .failure(Self.logged(Self.refusal(error), method: method))
        }
    }

    /// The method's name is not repeated: it is the client's own, and as long as the client
    /// made it. Also the answer to a local only method on any other session.
    private static let unknownMethod = ControlError(code: Code.unknownMethod, message: "Unknown method.")

    /// One line per `failed` answer, on the Mac the terminal is on: the client is
    /// told too, but a revival that fails has already discarded the row's old
    /// screen, and nothing is left on either end to read the reason off afterwards.
    ///
    /// The method is one this type knows by the time anything can fail,
    /// and the words are the store's or this type's own, so nothing a client sent is
    /// written.
    private static func logged(_ error: ControlError, method: String) -> ControlError {
        guard error.code == Code.failed else { return error }
        ControlLog.dispatcher.error("""
            \(method, privacy: .public) failed: \(error.message, privacy: .public)
            """)
        return error
    }

    // MARK: - Methods

    private func updateSettings(_ params: SettingsUpdateParams) throws -> Data {
        var source: NotificationSource?
        if let raw = params.notificationSource {
            guard let known = NotificationSource(rawValue: raw) else {
                throw ControlError(code: Code.invalid,
                                   message: "notification_source must be 'osc-9-777' or 'osc-7501'.")
            }
            source = known
        }
        let intervals = params.checkIntervals
        try applying {
            try store.applySettings(SettingsChange(
                scrollbackLines: params.scrollbackLines, fast: intervals?.fast, normal: intervals?.normal,
                slow: intervals?.slow, notificationSource: source, remoteEnabled: params.remoteEnabled,
                remotePort: params.remotePort, mcpPort: params.mcpPort))
        }
        return ControlJSON.emptyObject
    }

    /// The only message that carries the remote access token. Nothing logs its result.
    private func remoteAccess() throws -> Data {
        let url = RemoteAccessURL.make(address: primaryAddress(), port: store.remotePort,
                                       token: store.remoteToken.value)
        return try encode(RemoteAccessResult(url: url))
    }

    private func createAgent(_ params: AgentCreateParams) throws -> Data {
        let id = try applying {
            try store.createAgent(name: params.name, command: params.command,
                                  defaultArguments: params.defaultArguments)
        }
        return try encode(AgentCreateResult(agent: id))
    }

    private func updateAgent(_ params: AgentUpdateParams) throws -> Data {
        try applying {
            try store.updateAgent(id: params.agent, name: params.name, command: params.command,
                                  defaultArguments: params.defaultArguments)
        }
        return ControlJSON.emptyObject
    }

    private func moveAgent(_ params: AgentMoveParams) throws -> Data {
        try applying { try store.moveAgent(id: params.agent, to: params.to) }
        return ControlJSON.emptyObject
    }

    private func deleteAgent(_ params: AgentParams) throws -> Data {
        try applying { try store.deleteAgent(id: params.agent) }
        return ControlJSON.emptyObject
    }

    /// Runs a store mutator and turns its refusal into the wire's. Raises no notice:
    /// the writer's `lastError` may be stale after a rolled back write.
    private func applying<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch let error as SettingsEditError { throw Self.refusal(error) }
    }

    private static func refusal(_ error: SettingsEditError) -> ControlError {
        switch error {
        case .writeFailed: return ControlError(code: Code.failed, message: "The settings could not be saved.")
        case .unknownAgent: return ControlError(code: Code.notFound, message: "No agent has that id.")
        case .emptyName: return ControlError(code: Code.invalid, message: "The name is empty.")
        case .emptyCommand: return ControlError(code: Code.invalid, message: "The command is empty.")
        case .badPosition: return ControlError(code: Code.invalid, message: "The position is outside the list.")
        }
    }

    private func open(_ params: TerminalOpenParams) async throws -> Data {
        // A kind this Mac cannot open is a malformed request, not a missing thing.
        guard let kind = TerminalKind(rawValue: params.kind) else {
            throw ControlError(code: Code.invalid, message: "kind must be 'terminal' or 'claude'.")
        }
        guard let project = store.projects.first(where: { $0.id == params.workspace }) else {
            throw Self.noWorkspace
        }
        let ref: TerminalRef
        if let agentId = params.agent {
            // An agent is a Claude row with a line of its own.
            guard kind == .claude else {
                throw ControlError(code: Code.invalid, message: "An agent needs kind 'claude'.")
            }
            guard let agent = store.agents.first(where: { $0.id == agentId }) else {
                throw ControlError(code: Code.notFound, message: "No agent has that id.")
            }
            ref = try await store.openAgentThrowing(agent, arguments: params.arguments,
                                                    for: project, show: false)
        } else {
            ref = try await store.openSessionThrowing(for: project, kind: kind, show: false)
        }
        return try encode(TerminalOpenResult(terminal: ref.id, session: ref.sessionId))
    }

    private func activate(_ params: TerminalParams) async throws -> Data {
        let found = try row(params.terminal)
        try await store.activateThrowing(found.ref, in: found.project, show: false)
        return try encode(SessionResult(session: try sessionAfterStart(of: params.terminal)))
    }

    /// A row with a session is restarted by the store. A row with none has nothing
    /// to close, so it is started, which is what its restart can only mean. The
    /// store's own `restart(sessionId:)` cannot name such a row at all.
    private func restart(_ params: TerminalParams) async throws -> Data {
        let found = try row(params.terminal)
        guard !found.ref.sessionId.isEmpty else {
            try await store.activateThrowing(found.ref, in: found.project, show: false)
            return try encode(SessionResult(session: try sessionAfterStart(of: params.terminal)))
        }
        let ref = try await store.restart(sessionId: found.ref.sessionId, show: false)
        return try encode(SessionResult(session: ref.sessionId))
    }

    /// The row stays. A row that is not running answers success: one with no
    /// session, and one whose program has ended, for which the store and the service
    /// do nothing.
    private func stop(_ params: TerminalParams) async throws -> Data {
        let found = try row(params.terminal)
        await store.stopTerminal(found.ref, in: found.project)
        return ControlJSON.emptyObject
    }

    private func close(_ params: TerminalParams) async throws -> Data {
        let found = try row(params.terminal)
        try await store.closeTerminalThrowing(found.ref, in: found.project)
        return ControlJSON.emptyObject
    }

    /// An agent row's label is its agent's name and a number, so it is not the
    /// user's to change. On the channel an empty name is refused too, which the
    /// window's own rename does not do.
    private func rename(_ params: TerminalRenameParams) throws -> Data {
        let name = params.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw ControlError(code: Code.invalid, message: "The name is empty.")
        }
        let found = try row(params.terminal)
        guard found.ref.kind != .claude else {
            throw ControlError(code: Code.invalid, message: "An agent row cannot be renamed.")
        }
        store.rename(found.ref, in: found.project, to: name)
        return ControlJSON.emptyObject
    }

    /// The text is written as it is, no newline added.
    private func send(_ params: TerminalSendParams) async throws -> Data {
        guard !params.text.isEmpty else {
            throw ControlError(code: Code.invalid, message: "The text is empty.")
        }
        let found = try row(params.terminal)
        let session = found.ref.sessionId
        guard !session.isEmpty, !store.isSessionExited(sessionId: session) else {
            throw ControlError(code: Code.failed, message: "The terminal is not running.")
        }
        try await store.sendText(params.text, toSessionId: session)
        return ControlJSON.emptyObject
    }

    /// A row with nothing to clear answers success.
    private func clearAttention(_ params: TerminalParams) throws -> Data {
        store.clearAttention(try row(params.terminal).ref)
        return ControlJSON.emptyObject
    }

    // MARK: - Workspaces and groups

    /// What the store does with a `false`: a workspace or a group that is not there.
    private func found(_ done: Bool, _ error: ControlError) throws {
        if !done { throw error }
    }

    private func createWorkspace(_ params: WorkspaceCreateParams) throws -> Data {
        let expanded = DirectoryLister.expand(params.path, home: home)
        // A relative path would be taken against the app's own working folder.
        guard expanded.hasPrefix("/") else {
            throw ControlError(code: Code.invalid, message: AddWorkspaceError.notAFolder.message)
        }
        do {
            let project = try store.addProject(url: URL(fileURLWithPath: expanded))
            // Lines nobody approved are state every client sees, and any client can
            // approve them, so the client that added the folder is told.
            return try encode(WorkspaceCreateResult(
                workspace: project.id, needsApproval: store.pendingConfigApprovals[project.id] != nil))
        } catch let error as AddWorkspaceError {
            let code: String
            switch error {
            case .folderMissing, .notAFolder, .alreadyAWorkspace: code = Code.invalid
            case .unbookmarkable: code = Code.failed
            }
            throw ControlError(code: code, message: error.message)
        }
    }

    private func deleteWorkspace(_ params: WorkspaceParams) throws -> Data {
        guard let project = store.projects.first(where: { $0.id == params.workspace }) else {
            throw Self.noWorkspaceNamed
        }
        store.remove(project)
        return ControlJSON.emptyObject
    }

    private func renameWorkspace(_ params: WorkspaceRenameParams) throws -> Data {
        if let name = params.name, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw Self.emptyName
        }
        try found(store.renameWorkspace(id: params.workspace, to: params.name), Self.noWorkspaceNamed)
        return ControlJSON.emptyObject
    }

    private func moveWorkspace(_ params: WorkspaceMoveParams) throws -> Data {
        try found(store.moveWorkspace(id: params.workspace, before: params.before), Self.noWorkspaceNamed)
        return ControlJSON.emptyObject
    }

    private func setCollapsed(_ params: WorkspaceCollapsedParams) throws -> Data {
        try found(store.setCollapsed(params.workspace, params.collapsed), Self.noWorkspaceNamed)
        return ControlJSON.emptyObject
    }

    /// The store answers false for either id, so the group is looked up here to say
    /// which of the two is missing.
    private func setGroup(_ params: WorkspaceGroupParams) throws -> Data {
        guard store.projects.contains(where: { $0.id == params.workspace }) else { throw Self.noWorkspaceNamed }
        try found(store.setGroup(of: params.workspace, to: params.group), Self.noGroupNamed)
        return ControlJSON.emptyObject
    }

    private func createGroup(_ params: GroupCreateParams) throws -> Data {
        let name = params.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Self.emptyName }
        return try encode(GroupCreateResult(group: store.createGroup(named: name).id))
    }

    private func renameGroup(_ params: GroupRenameParams) throws -> Data {
        let name = params.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Self.emptyName }
        try found(store.renameGroup(id: params.group, to: name), Self.noGroupNamed)
        return ControlJSON.emptyObject
    }

    private func deleteGroup(_ params: GroupParams) throws -> Data {
        guard store.groups.contains(where: { $0.id == params.group }) else { throw Self.noGroupNamed }
        store.removeGroup(id: params.group)
        return ControlJSON.emptyObject
    }

    private func moveGroup(_ params: GroupMoveParams) throws -> Data {
        try found(store.moveGroup(id: params.group, before: params.before), Self.noGroupNamed)
        return ControlJSON.emptyObject
    }

    private func selectGroup(_ params: GroupSelectParams) throws -> Data {
        if let group = params.group, !store.groups.contains(where: { $0.id == group }) {
            throw Self.noGroupNamed
        }
        store.selectedGroupId = params.group
        return ControlJSON.emptyObject
    }

    /// The inputs are taken here, on the main actor, and the listing runs off it: a
    /// folder on a stalled network mount, or one behind a privacy prompt, blocks the
    /// thread that reads it, and that must not be the one the serving Mac's window
    /// and every other client are served on. Requests of one connection are answered
    /// one at a time, so this connection waits for the listing, the others do not.
    private func listDirectory(_ params: DirectoryListParams) async throws -> Data {
        // Once per call, so an entry is looked up in a map and not by a scan of the workspaces.
        let workspaces = store.workspacesByResolvedPath()
        let home = home
        let fileManager = listingFileManager
        nonisolated(unsafe) let unsafeFileManager = fileManager
        let result: Result<DirectoryListing, ControlError> = await Task.detached {
            do {
                return .success(try DirectoryLister.list(path: params.path, hidden: params.hidden, home: home,
                                                         workspaces: workspaces,
                                                         fileManager: unsafeFileManager))
            } catch let error as ControlError {
                return .failure(error)
            } catch {
                return .failure(ControlError(code: Code.failed, message: "The folder could not be read."))
            }
        }.value
        return try encode(try result.get())
    }

    // MARK: - Jobs

    /// The process, test or check a ref names, or nil. Also what a log subscription
    /// resolves with. The three supervisors are keyed by workspace and name, so a name
    /// of one kind is never found under another.
    package func job(_ ref: JobRef) -> ManagedProcess? {
        switch ref.kind {
        case .process: return store.processes.process(projectId: ref.workspace, name: ref.name)
        case .test: return store.testSupervisor.test(projectId: ref.workspace, name: ref.name)
        case .check: return store.checkSupervisor.check(projectId: ref.workspace, name: ref.name)
        }
    }

    /// The job a ref names, or the `not-found` that says which part is missing.
    /// The sentences are the server's own and repeat nothing the client sent.
    package func resolvedJob(_ ref: JobRef) throws -> ManagedProcess {
        guard store.projects.contains(where: { $0.id == ref.workspace }) else { throw Self.noWorkspaceNamed }
        guard let found = job(ref) else { throw Self.noJobNamed(ref.kind) }
        return found
    }

    private func resolve(_ ref: JobRef, _ action: (ManagedProcess) -> Void) throws -> Data {
        action(try resolvedJob(ref))
        return ControlJSON.emptyObject
    }

    /// A process starts, a test runs, and a check runs now, past its cache. The
    /// supervisors start only what is idle, finished or failed, and answer false for
    /// the rest, which is `invalid`. The command is the definition's: nothing of the
    /// params is run.
    ///
    /// An orphan is refused before anything else: its command is no longer in
    /// `wietty.json`, and nothing that is not in the file runs.
    private func startJob(_ ref: JobRef) throws -> Data {
        let target = try resolvedJob(ref)
        try refuseOrphan(target, ref)
        let started: Bool
        switch ref.kind {
        case .process: started = target.start()
        case .test: started = store.testSupervisor.run(projectId: ref.workspace, name: ref.name)
        case .check: started = store.runCheckNow(projectId: ref.workspace, name: ref.name)
        }
        guard started else { throw ControlError(code: Code.invalid, message: "It is already running.") }
        return ControlJSON.emptyObject
    }

    private func restartJob(_ ref: JobRef) throws -> Data {
        let target = try resolvedJob(ref)
        guard ref.kind == .process else {
            throw ControlError(code: Code.invalid, message: "Only a process can be restarted.")
        }
        // A restart of an orphan would kill it and launch the removed command again,
        // also once a stop it was given settles.
        try refuseOrphan(target, ref)
        target.restart()
        return ControlJSON.emptyObject
    }

    /// `invalid` for a process whose definition left `wietty.json` while it ran. It can
    /// still be stopped, killed and have its log cleared, and it goes once it stops.
    private func refuseOrphan(_ target: ManagedProcess, _ ref: JobRef) throws {
        guard ref.kind == .process, store.processes.isOrphan(target) else { return }
        throw Self.orphaned
    }

    private func runAllTests(_ params: WorkspaceJobsParams) throws -> Data {
        guard store.projects.contains(where: { $0.id == params.workspace }) else { throw Self.noWorkspaceNamed }
        return try encode(RunAllTestsResult(started: store.testSupervisor.runAll(projectId: params.workspace).count))
    }

    // MARK: - Config

    /// Every edit is guarded and written by the store, which throws before anything
    /// takes effect. `kind` names the item for an `unknownItem`.
    private static func refusal(_ error: ConfigEditError, kind: JobKind?) -> ControlError {
        switch error {
        case .unknownWorkspace: return noWorkspaceNamed
        case .unknownRow: return ControlError(code: Code.notFound, message: "No such row.")
        case .unknownItem: return noJobNamed(kind ?? .process)
        case .itemGone: return ControlError(code: Code.invalid, message: "It was renamed or removed meanwhile.")
        case .syncOff: return ControlError(code: Code.invalid, message: "Config sync is off for this workspace.")
        case .syncOn: return ControlError(code: Code.invalid, message: "Config sync is already on.")
        case .approvalPending:
            return ControlError(code: Code.invalid, message: "The workspace's wietty.json waits for approval.")
        case .unreadable:
            return ControlError(code: Code.invalid, message: "The workspace's wietty.json cannot be read.")
        case .emptyName: return emptyName
        case .nameTaken: return ControlError(code: Code.invalid, message: "That name is already in use.")
        case .emptySlot: return ControlError(code: Code.invalid, message: "A slot cannot be empty.")
        case .slotTaken: return ControlError(code: Code.invalid, message: "That slot is already in use.")
        case .badPosition: return ControlError(code: Code.invalid, message: "That position does not exist.")
        case .writeFailed(let words): return ControlError(code: Code.failed, message: words)
        }
    }

    private func approveConfig(_ params: ConfigApproveParams) throws -> Data {
        do throws(ConfigEditError) { try store.approveConfig(commands: params.commands, for: params.workspace) }
        catch { throw Self.refusal(error, kind: nil) }
        return ControlJSON.emptyObject
    }

    private func enableConfigSync(_ params: WorkspaceParams) throws -> Data {
        do throws(ConfigEditError) { try store.enableConfigSync(for: params.workspace) }
        catch { throw Self.refusal(error, kind: nil) }
        return ControlJSON.emptyObject
    }

    private func applyConfig(_ params: WorkspaceParams) throws -> Data {
        do throws(ConfigEditError) { try store.applyConfigChanges(for: params.workspace) }
        catch { throw Self.refusal(error, kind: nil) }
        return ControlJSON.emptyObject
    }

    /// Without an `original_name` the item is added, with one it replaces that item
    /// (a rename when `name` differs).
    private func setConfigItem(_ params: ConfigItemSetParams) throws -> Data {
        let id = params.workspace, name = params.name, original = params.originalName
        do {
            switch params.value {
            case .process(let value):
                guard let kind = ProcessKind(rawValue: value.kind) else {
                    throw ControlError(code: Code.invalid,
                                       message: "kind must be 'long_running', 'daemon' or 'short_running'.")
                }
                let config = ProcessConfig(
                    command: value.command, kind: kind, stop: value.stop, status: value.status,
                    autoStart: value.autoStart, autoRestart: value.autoRestart,
                    restartWhenChanged: value.restartWhenChanged, env: value.env,
                    allowEmptyVars: value.allowEmptyVars, shellInit: value.shellInit)
                if let original { try store.updateProcess(originalName: original, name: name, config: config, for: id) }
                else { try store.addProcess(name: name, config: config, for: id) }
            case .test(let value):
                let config = TestConfig(command: value.command, env: value.env,
                                        allowEmptyVars: value.allowEmptyVars, shellInit: value.shellInit)
                if let original { try store.updateTest(originalName: original, name: name, config: config, for: id) }
                else { try store.addTest(name: name, config: config, for: id) }
            case .check(let value):
                let config = CheckConfig(command: value.command, message: value.message, watch: value.watch)
                if let original { try store.updateCheck(originalName: original, name: name, config: config, for: id) }
                else { try store.addCheck(name: name, config: config, for: id) }
            }
        } catch let error as ConfigEditError {
            throw Self.refusal(error, kind: params.value.kind)
        }
        return ControlJSON.emptyObject
    }

    private func removeConfigItem(_ ref: JobRef) throws -> Data {
        do throws(ConfigEditError) {
            switch ref.kind {
            case .process: try store.removeProcess(name: ref.name, for: ref.workspace)
            case .test: try store.removeTest(name: ref.name, for: ref.workspace)
            case .check: try store.removeCheck(name: ref.name, for: ref.workspace)
            }
        } catch {
            throw Self.refusal(error, kind: ref.kind)
        }
        return ControlJSON.emptyObject
    }

    /// A terminal row has no type, prefix or naming: they are ignored for it.
    private func addConfigRow(_ params: ConfigRowAddParams) throws -> Data {
        do throws(ConfigEditError) {
            switch params.kind {
            case .agent:
                try store.addAgentRow(slot: params.slot, type: params.type ?? ConfigReconcile.defaultAgentType,
                                      prefix: params.prefix ?? "", fixedNaming: params.fixedNaming ?? false,
                                      for: params.workspace)
            case .terminal:
                try store.addTerminalRow(slot: params.slot, for: params.workspace)
            }
        } catch { throw Self.refusal(error, kind: nil) }
        return ControlJSON.emptyObject
    }

    private func updateConfigRow(_ params: ConfigRowUpdateParams) throws -> Data {
        // A field that is not sent keeps the row's value, so renaming a `codex` row by its
        // slot alone does not turn it into a `claude` one.
        let current = store.projects.first { $0.id == params.workspace }?
            .terminals.first { $0.id == params.row }
        do throws(ConfigEditError) {
            try store.updateConfigRow(params.row, slot: params.slot,
                                      type: params.type ?? current?.command ?? ConfigReconcile.defaultAgentType,
                                      prefix: params.prefix ?? current?.prefix ?? "",
                                      fixedNaming: params.fixedNaming ?? current?.fixedNaming ?? false,
                                      for: params.workspace)
        } catch { throw Self.refusal(error, kind: nil) }
        return ControlJSON.emptyObject
    }

    /// Not `terminal.close`: that closes the session and leaves the definition, this
    /// removes the definition from `wietty.json` and releases the session after the write.
    private func removeConfigRow(_ params: ConfigRowParams) throws -> Data {
        do throws(ConfigEditError) { try store.removeConfigRow(params.row, for: params.workspace) }
        catch { throw Self.refusal(error, kind: nil) }
        return ControlJSON.emptyObject
    }

    private func moveConfigRow(_ params: ConfigRowMoveParams) throws -> Data {
        do throws(ConfigEditError) { try store.moveConfigRow(params.row, to: params.to, for: params.workspace) }
        catch { throw Self.refusal(error, kind: nil) }
        return ControlJSON.emptyObject
    }

    private func setShellInit(_ params: ConfigShellInitParams) throws -> Data {
        do throws(ConfigEditError) { try store.setShellInit(params.lines, for: params.workspace) }
        catch { throw Self.refusal(error, kind: nil) }
        return ControlJSON.emptyObject
    }

    // MARK: - Rows

    private func row(_ id: UUID) throws -> (project: Project, ref: TerminalRef) {
        guard let found = store.session(withRefId: id) else { throw Self.noRow }
        return found
    }

    /// The session of a row the store has just activated. Read again, because
    /// starting a row gives it a new session id, and that id is what the client
    /// waits for.
    private func sessionAfterStart(of id: UUID) throws -> String {
        // Removed while its shell was opening: by now it really is not there.
        let refreshed = try row(id)
        guard !refreshed.ref.sessionId.isEmpty else {
            throw ControlError(code: Code.failed, message: "The row was activated but has no session.")
        }
        return refreshed.ref.sessionId
    }

    // MARK: - Params, results and errors

    /// Also how `ControlSession` decodes the params of the methods it answers itself.
    package func decode<T: Decodable>(_ type: T.Type, from params: Data) throws -> T {
        do {
            return try ControlJSON.decode(type, from: params)
        } catch {
            // Not the decoder's own text, which names Swift types and repeats what
            // the client sent.
            throw ControlError(code: Code.invalid, message: "The parameters are missing or malformed.")
        }
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try ControlJSON.encode(value)
        } catch {
            throw ControlError(code: Code.failed, message: "The result could not be encoded.")
        }
    }

    /// What a throw of the store becomes. Its own "not there" (a workspace or a row
    /// that went away while the work was awaited) is `not-found`. Anything else is a
    /// refusal, in the store's words.
    private static func refusal(_ error: Error) -> ControlError {
        let words = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        switch error as? StoreError {
        case .unknownProject: return noWorkspace
        case .unknownSession: return noRow
        case .terminal, nil: return ControlError(code: Code.failed, message: words)
        }
    }

    private static let noWorkspace = ControlError(code: Code.notFound, message: "No workspace has that id.")
    private static let noRow = ControlError(code: Code.notFound, message: "No terminal has that id.")

    private static let noWorkspaceNamed = ControlError(code: Code.notFound, message: "No such workspace.")
    /// Also `LogSubscriptions`' answer to a ref that resolves to nothing.
    package static func noJobNamed(_ kind: JobKind) -> ControlError {
        ControlError(code: Code.notFound, message: "No such \(kind.rawValue).")
    }
    private static let orphaned = ControlError(code: Code.invalid, message: "It is no longer in wietty.json.")
    private static let noGroupNamed = ControlError(code: Code.notFound, message: "No such group.")
    private static let emptyName = ControlError(code: Code.invalid, message: "A name cannot be empty.")

    /// The codes a server answers with, shared with `ControlSession`.
    private typealias Code = ControlErrorCode
}
