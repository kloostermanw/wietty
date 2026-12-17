import Foundation
import Observation
import SwiftUI
import WiettyCore
import WiettyShared

/// What the Settings page's server fields draw, from the local section's store. Pure.
///
/// The server's settings reach this window as the `settings` part, which only the
/// local socket sends. While the store is not connected (not yet, or the server is gone,
/// whatever the store still holds of its last state) and until the part has arrived (the
/// socket could not be bound) the fields are drawn disabled under one line saying so.
enum ServerSettingsContent: Equatable {
    /// The store is not connected, or has no `settings` part (no local socket).
    case unreachable
    case settings(ServerSettings)

    /// The one line at the top of each tab with a server field, and of the Agents tab,
    /// while `unreachable`.
    static let unreachableText = "The local server is not reachable."

    /// What the local store resolves to: its `settings` while it is connected.
    @MainActor static func resolve(of store: WorkspaceStore) -> ServerSettingsContent {
        resolve(store.settings, connected: store.state == .connected)
    }

    /// - Parameter connected: whether the local store is connected. The store keeps its
    ///   last `settings` across a drop, and a server that is gone has none.
    static func resolve(_ settings: ServerSettings?, connected: Bool) -> ServerSettingsContent {
        guard connected, let settings else { return .unreachable }
        return .settings(settings)
    }

    /// The settings the fields are matched with when they arrive: the part while the
    /// store is connected, nil while `unreachable`.
    var arrived: ServerSettings? {
        if case let .settings(settings) = self { settings } else { nil }
    }

    /// The values the fields draw: the state's, or while unreachable the server's
    /// defaults, which the disabled fields show until the part arrives.
    @MainActor var shown: ServerSettings {
        switch self {
        case let .settings(settings): settings
        case .unreachable: Self.defaults
        }
    }

    /// Whether the server's fields and the MCP Restart (the tab's and the status bar's)
    /// take input: not while unreachable, when they are drawn disabled.
    var acceptsChanges: Bool { self != .unreachable }

    /// The line drawn at the top of `tab`: the unreachable line on a tab with a server
    /// field, and on the Agents tab (whose list is the server's), while unreachable,
    /// else none.
    func notice(on tab: SettingsTab) -> String? {
        guard !acceptsChanges else { return nil }
        switch tab {
        case .general, .notifications, .agents, .remote, .mcp: return Self.unreachableText
        case .promptTemplates: return nil
        }
    }

    /// The MCP status the MCP tab and the status bar draw: stopped while unreachable.
    var mcpStatus: MCPServerStatus {
        switch self {
        case let .settings(settings): MCPServerStatus(settings.mcp)
        case .unreachable: .stopped
        }
    }

    /// The default ports are those of the servers' own types, which are main actor's.
    @MainActor private static let defaults = ServerSettings(
        scrollbackLines: TerminalScrollback.defaultLines,
        checkIntervals: CheckIntervalsValue(fast: CheckIntervals.default.fast,
                                            normal: CheckIntervals.default.normal,
                                            slow: CheckIntervals.default.slow),
        notificationSource: NotificationSource.desktopNotifications.rawValue,
        remote: RemoteAccessState(enabled: false, port: RemoteServer.defaultPort),
        mcp: MCPState(port: MCPServerHost.defaultPort, status: MCPState.Status.stopped))
}

/// One server field: where its value is in the `settings` part, and the
/// `settings.update` that carries a new one, with that one key and no other.
struct ServerSettingsField<Value: Equatable> {
    let read: (ServerSettings) -> Value
    let change: (Value) -> SettingsUpdateParams
}

extension ServerSettingsField where Value == Int {
    static var scrollbackLines: Self {
        Self(read: \.scrollbackLines, change: { SettingsUpdateParams(scrollbackLines: $0) })
    }
    static var fastInterval: Self {
        Self(read: \.checkIntervals.fast,
             change: { SettingsUpdateParams(checkIntervals: CheckIntervalsChange(fast: $0)) })
    }
    static var normalInterval: Self {
        Self(read: \.checkIntervals.normal,
             change: { SettingsUpdateParams(checkIntervals: CheckIntervalsChange(normal: $0)) })
    }
    static var slowInterval: Self {
        Self(read: \.checkIntervals.slow,
             change: { SettingsUpdateParams(checkIntervals: CheckIntervalsChange(slow: $0)) })
    }
    static var remotePort: Self {
        Self(read: \.remote.port, change: { SettingsUpdateParams(remotePort: $0) })
    }
    static var mcpPort: Self {
        Self(read: \.mcp.port, change: { SettingsUpdateParams(mcpPort: $0) })
    }
}

extension ServerSettingsField where Value == Bool {
    static var remoteEnabled: Self {
        Self(read: \.remote.enabled, change: { SettingsUpdateParams(remoteEnabled: $0) })
    }
}

extension ServerSettingsField where Value == String {
    /// Kept as the part has it, "osc-9-777" or "osc-7501".
    static var notificationSource: Self {
        Self(read: \.notificationSource, change: { SettingsUpdateParams(notificationSource: $0) })
    }
}

/// A server field's draft: what the control draws, against the state it was last shown.
///
/// The rule of the Edit workspace page's editors (`ConfigDraft.next`): state that
/// arrives replaces a draft that was not edited and leaves an edited one. A send's
/// answer settles it: a refusal puts the state's value back, and so does a success
/// when nothing was edited since, because the server clamps a value out of range and
/// the field must show what it kept rather than what was typed.
struct SettingDraft<Value: Equatable>: Equatable {
    private(set) var value: Value
    /// The state's value the draft was last matched with.
    private(set) var shown: Value

    init(_ value: Value) {
        self.value = value
        shown = value
    }

    /// The control committed `new`. False when that is what the field already draws,
    /// which sends nothing.
    mutating func edit(_ new: Value) -> Bool {
        guard new != value else { return false }
        value = new
        return true
    }

    mutating func arrive(_ state: Value) {
        value = ConfigDraft.next(draft: value, shown: shown, arrived: state)
        shown = state
    }

    /// The answer to the send of `sent`, with the state's value now (nil while there is
    /// no state, which keeps the last one shown).
    mutating func answered(_ succeeded: Bool, sent: Value, state: Value?) {
        let state = state ?? shown
        if !succeeded || value == sent { value = state }
        shown = state
    }
}

/// The drafts of the server fields `SettingsView` draws. The notification source's is
/// `NotificationSettings`' own.
struct ServerFieldDrafts: Equatable {
    var scrollbackLines: SettingDraft<Int>
    var fastInterval: SettingDraft<Int>
    var normalInterval: SettingDraft<Int>
    var slowInterval: SettingDraft<Int>
    var remoteEnabled: SettingDraft<Bool>
    var remotePort: SettingDraft<Int>
    var mcpPort: SettingDraft<Int>

    init(_ settings: ServerSettings) {
        scrollbackLines = SettingDraft(settings.scrollbackLines)
        fastInterval = SettingDraft(settings.checkIntervals.fast)
        normalInterval = SettingDraft(settings.checkIntervals.normal)
        slowInterval = SettingDraft(settings.checkIntervals.slow)
        remoteEnabled = SettingDraft(settings.remote.enabled)
        remotePort = SettingDraft(settings.remote.port)
        mcpPort = SettingDraft(settings.mcp.port)
    }

    /// What the page resolved to arrives: the change from `unreachable` to settings
    /// replaces drafts that were not edited, also when the settings equal the kept ones.
    mutating func arrive(_ content: ServerSettingsContent) {
        if let settings = content.arrived { arrive(settings) }
    }

    mutating func arrive(_ settings: ServerSettings) {
        scrollbackLines.arrive(settings.scrollbackLines)
        fastInterval.arrive(settings.checkIntervals.fast)
        normalInterval.arrive(settings.checkIntervals.normal)
        slowInterval.arrive(settings.checkIntervals.slow)
        remoteEnabled.arrive(settings.remote.enabled)
        remotePort.arrive(settings.remote.port)
        mcpPort.arrive(settings.mcp.port)
    }
}

/// The Settings page's requests on the local section's store, each through the
/// section's `SectionRequests`, so a refusal is the section's banner with the server's
/// words. Nothing is changed ahead of the answer but the field's own draft.
@MainActor
enum ServerSettingsEdits {
    /// Sends one change. True when the server took it; a refusal is the section's banner.
    static func send(_ change: SettingsUpdateParams, on store: WorkspaceStore,
                     requests: SectionRequests) async -> Bool {
        await requests.perform { try await store.updateSettings(change) }
    }

    /// The status bar's and the MCP tab's Restart. The outcome arrives as the part's
    /// `mcp` status.
    static func restartMCP(on store: WorkspaceStore, requests: SectionRequests) {
        requests.run { try await store.restartMCP() }
    }

    /// The binding a server field's control is handed: it draws the draft, and a set is
    /// the moment the control commits, which sends the field's one key and settles the
    /// draft with the answer (`SettingDraft`).
    static func field<Value: Equatable>(_ field: ServerSettingsField<Value>, draft: Binding<SettingDraft<Value>>,
                                        on store: WorkspaceStore, requests: SectionRequests) -> Binding<Value> {
        Binding(
            get: { draft.wrappedValue.value },
            set: { new in
                guard draft.wrappedValue.edit(new) else { return }
                Task { @MainActor in
                    let succeeded = await send(field.change(new), on: store, requests: requests)
                    draft.wrappedValue.answered(succeeded, sent: new, state: store.settings.map(field.read))
                }
            })
    }
}

/// The Agents tab's requests. The list is the local store's `agents` part, so nothing
/// changes in the tab ahead of the answer; the state the server writes before it
/// answers is what the list draws next.
extension ServerSettingsEdits {
    /// Sends `agent.create`. True when the server took it, which is when the add form
    /// clears; a refusal is the section's banner and the form keeps what was typed.
    static func createAgent(name: String, command: String, defaultArguments: String,
                            on store: WorkspaceStore, requests: SectionRequests) async -> Bool {
        await requests.perform {
            _ = try await store.createAgent(name: name, command: command, defaultArguments: defaultArguments)
        }
    }

    /// Sends `agent.update` with all three fields as the row's editor holds them, so a
    /// field cleared there is cleared on the server. True when the server took it,
    /// which is when the row leaves edit mode.
    static func updateAgent(_ agent: Agent, on store: WorkspaceStore, requests: SectionRequests) async -> Bool {
        await requests.perform {
            try await store.updateAgent(agent.id, name: agent.name, command: agent.command,
                                        defaultArguments: agent.defaultArguments)
        }
    }

    /// A drop of a dragged agent, as the one `agent.move` the wire knows: `to` is where
    /// the drop puts it against the store's agents as they are now (`ConfigDraft.drop`).
    /// A drag that ends where it started, or an agent the state no longer has, sends
    /// nothing and answers true. Awaited, so the list keeps the drag's order until the
    /// answer, by which time the state the move produced has arrived.
    static func moveAgent(_ agent: UUID, dropped: [UUID], on store: WorkspaceStore,
                          requests: SectionRequests) async -> Bool {
        guard let to = ConfigDraft.drop(agent, dropped: dropped, state: store.agents.map(\.id)) else { return true }
        return await requests.perform { try await store.moveAgent(agent, to: to) }
    }

    static func deleteAgent(_ agent: UUID, on store: WorkspaceStore, requests: SectionRequests) {
        requests.run { try await store.deleteAgent(agent) }
    }
}

extension MCPServerStatus {
    /// The part's `mcp`, as the status bar and the MCP tab draw it. A status with no
    /// `status_port` speaks of the configured port, and one this build does not know
    /// reads as stopped.
    init(_ state: MCPState) {
        let port = state.statusPort ?? state.port
        switch state.status {
        case MCPState.Status.starting: self = .starting(port: port)
        case MCPState.Status.running: self = .running(port: port)
        case MCPState.Status.failed: self = .failed(port: port, message: state.message ?? "")
        default: self = .stopped
        }
    }
}

/// The Remote tab's URL: asked when shown with remote access on, again when it changes.
///
/// The URL holds the remote access token, so it lives here, in the view's state, and
/// nowhere else: no preference, no log line. `settings.remote_access` is the only
/// message that carries it. A failed ask is the section's banner; the store's and the
/// server's messages never hold the URL.
@MainActor @Observable final class RemoteAccessLink {
    private(set) var url: String?
    /// False until the first answer: until then nothing is drawn, and after it a nil
    /// `url` is "No active network interface found.".
    private(set) var asked = false
    /// Bumped by every refresh, so an answer that arrives after a newer refresh started
    /// is dropped.
    @ObservationIgnored private var generation = 0
    /// The remote access state `url` was answered for, or nil when nothing answered is
    /// drawn.
    @ObservationIgnored private var answered: Key?

    /// What an answer is for: whether remote access is on, and its port.
    private struct Key: Equatable {
        let enabled: Bool
        let port: Int
    }

    /// Asks for the URL when `enabled`, every time. The URL drawn stays while the ask is
    /// on its way only when it was answered for this same `enabled` and `port` (the tab
    /// shown again); otherwise it is cleared first, so that a URL for a port no longer
    /// served is never drawn while the new answer is on its way, and turning remote
    /// access off clears it. A failed ask clears it and is the section's banner
    /// (`requests`), unless a newer refresh started meanwhile.
    func refresh(on store: WorkspaceStore, requests: SectionRequests, enabled: Bool, port: Int) async {
        generation += 1
        let mine = generation
        let key = Key(enabled: enabled, port: port)
        if answered != key { clear() }
        guard enabled else { return }
        let answer = Answer()
        let succeeded = await requests.perform(reports: { [weak self] in self?.generation == mine }) {
            answer.url = try await store.remoteAccessURL()
        }
        guard mine == generation else { return }
        guard succeeded else {
            clear()
            return
        }
        url = answer.url
        asked = true
        answered = key
    }

    private func clear() {
        url = nil
        asked = false
        answered = nil
    }

    /// Where the request puts its answer, held for the one refresh only.
    @MainActor private final class Answer {
        var url: String?
    }
}
