import Foundation

/// Which section a row belongs to.
///
/// `local` is this Mac's own section. Nothing makes a local `RowAddress` yet: a local
/// terminal is still selected by its session (`PaneSelection.local`), although its
/// section is drawn from a store as every other is.
enum SectionSource: Equatable, Hashable {
    case local
    /// A connection to another Mac, by the connection's id.
    case connection(UUID)
}

/// A terminal row, wherever it lives: its section and the row's own id.
///
/// The row's id and not its session, because the row keeps its id for its whole life
/// and its session is replaced by every restart and every revival. A selection that
/// names the row needs nothing to follow it through those. The section is part of the
/// address because a row id is only unique on the Mac that owns it: the same folder
/// cloned onto two Macs gives both a row with one id.
///
/// Deliberately excludes the row's label, which follows the foreground job on the
/// other Mac and changes while the row is on screen.
struct RowAddress: Equatable, Hashable {
    let source: SectionSource
    let terminal: UUID

    /// The connection the row lives on, or nil for a row of this Mac.
    var connection: UUID? {
        if case let .connection(id) = source { return id }
        return nil
    }
}

/// One session of another Mac, by the connection it lives on and its id there.
///
/// What a pane is keyed by (`RemotePanes`): a pane attaches to one session and ends
/// with it. It is not what is selected. A selection names a row (`RowAddress`), and
/// the pane's view asks which session that row has each time it is drawn.
struct RemoteSessionRef: Equatable, Hashable {
    let connectionId: UUID
    let sessionId: String
}

/// One process's log, by the workspace it belongs to and its name there.
///
/// The workspace is part of the identity because two workspaces routinely declare
/// a process under the same name. `isTest` and `isCheck` are too: processes, tests
/// and checks are separate namespaces that may share a name, so a test called `npm`
/// is not the process called `npm`, nor the check. At most one of the two flags is
/// set; both false is a process.
struct ProcessLogRef: Equatable, Hashable {
    let projectId: UUID
    let name: String
    var isTest: Bool = false
    var isCheck: Bool = false
}

/// What is covering the local terminal, if anything.
///
/// One value rather than three, because these are the things that can take the
/// pane from a local terminal and no two of them can be on screen at once. Held
/// apart, every place that set one would have to remember to clear the others, and
/// the one that forgot would leave the sidebar marking a row the pane is not
/// showing.
///
/// Settings is one of them rather than a window of its own, which is also why the
/// panel has no close button: activating a terminal row clears the override, and the
/// gear toggles it. `PaneRouter` owns both rules.
enum PaneOverride: Equatable {
    /// A row of another Mac. By row, so the override stays what it is when the row is
    /// restarted and gets another session.
    case remote(RowAddress)
    case log(ProcessLogRef)
    case settings
    /// One workspace's own page, by workspace id. Reached from "Edit workspace…" in
    /// the card's menu, and covering the terminal for the same reason `settings`
    /// does: it is a page rather than a window, so it goes where every other page
    /// goes.
    case workspaceSettings(UUID)
}

/// What the main window's pane is showing, and therefore which sidebar row is
/// marked.
///
/// The pane holds one thing at a time, three of which the sidebar lists and one of
/// which (settings) belongs to no workspace, so this is the one place that says which
/// won. It is derived rather than stored: `GhosttyService` owns the local selection
/// and `PaneRouter` holds the override, and neither has to know about the other.
///
/// An override covers the local selection instead of replacing it. Nothing about
/// the local terminal changes while a remote session, a log or settings is on screen,
/// so clearing the override puts the local terminal back rather than leaving an empty
/// pane. It is also why leaving settings cannot rely on the selection *changing*: the
/// covered terminal is still the selected one. See `PaneRouter`.
enum PaneSelection: Equatable {
    /// Nothing selected. The pane shows its placeholder.
    case none
    /// A local terminal on this Mac, by session id.
    case local(String)
    /// A row of another Mac. The pane shows the session the row has at that moment.
    case remote(RowAddress)
    /// A supervised process's output.
    case processLog(ProcessLogRef)
    /// The app's own settings. The one thing here that belongs to no workspace, so
    /// it marks no row in the sidebar and the bar above the pane names it directly.
    case settings
    /// One workspace's own page, by workspace id.
    case workspaceSettings(UUID)

    /// - Parameter local: `GhosttyService.selected`, mirrored into SwiftUI state.
    /// - Parameter override: whatever a sidebar row put in front of it, if any.
    static func resolve(local: String?, override: PaneOverride?) -> PaneSelection {
        switch override {
        case let .remote(row): return .remote(row)
        case let .log(process): return .processLog(process)
        case .settings: return .settings
        case let .workspaceSettings(project): return .workspaceSettings(project)
        case nil: break
        }
        if let local { return .local(local) }
        return .none
    }

    /// The local session the pane should show, which is nil for everything else.
    /// A covered local terminal and no terminal at all put the same view on screen,
    /// so the pane has one branch for them rather than two: switching between them
    /// must not re-parent a live surface.
    var localSession: String? {
        if case let .local(session) = self { return session }
        return nil
    }

    /// Whether a local sidebar row is the one on screen.
    func selects(localSession sessionId: String) -> Bool {
        self == .local(sessionId)
    }

    /// Whether a row of another Mac is the one on screen. The connection is part of
    /// the question: two Macs can have a row with the same id, and matching on the id
    /// alone would mark a row on the wrong connection.
    func selects(remoteRow terminal: UUID, on connectionId: UUID) -> Bool {
        self == .remote(RowAddress(source: .connection(connectionId), terminal: terminal))
    }

    /// The row of a connection the pane is showing, or nil: what marks a row in that
    /// connection's section.
    func remoteRow(on connectionId: UUID) -> UUID? {
        guard case let .remote(row) = self, row.source == .connection(connectionId) else { return nil }
        return row.terminal
    }

    /// Whether a process row's log is the one on screen.
    func selects(processLog process: ProcessLogRef) -> Bool {
        self == .processLog(process)
    }

    /// Whether the settings panel is the one on screen, which is what marks the gear
    /// in the bar the way the sidebar marks a row.
    var showsSettings: Bool {
        self == .settings
    }
}
