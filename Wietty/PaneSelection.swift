import Foundation
import WiettyShared

/// Which section a row belongs to.
///
/// `local` is this Mac's own section, drawn from a store as every other is.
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

    /// A row of this Mac.
    static func local(_ terminal: UUID) -> RowAddress {
        RowAddress(source: .local, terminal: terminal)
    }

    /// The connection the row lives on, or nil for a row of this Mac.
    var connection: UUID? {
        if case let .connection(id) = source { return id }
        return nil
    }
}

/// One session of one section, this Mac's or another's, by the section and the
/// session's id there.
///
/// What a pane is keyed by (`TerminalPanes`): a pane attaches to one session and ends
/// with it. It is not what is selected. A selection names a row (`RowAddress`), and
/// the pane's view asks which session that row has each time it is drawn.
struct PaneSessionRef: Equatable, Hashable {
    let source: SectionSource
    let session: String
}

/// One job's log, by the section that serves it and the job.
///
/// The section is part of the identity because a workspace id is only unique on the
/// Mac that owns it, and the job (`JobRef`) carries the workspace and the kind because
/// two workspaces routinely declare a process under the same name, and processes,
/// tests and checks are separate namespaces that may share one: a test called `npm` is
/// not the process called `npm`, nor the check.
struct ProcessLogRef: Equatable, Hashable {
    let section: SectionSource
    let job: JobRef
}

/// One workspace of one section: what the approval sheet and the Edit page are
/// addressed by.
///
/// The section is part of it because a workspace id is only unique on the Mac that
/// owns it, as for `ProcessLogRef`.
struct WorkspaceAddress: Equatable, Hashable {
    let section: SectionSource
    let workspace: UUID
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
    ///
    /// Never a row of this Mac, which covers nothing: it is the local selection
    /// (`TerminalSelection.row`). `PaneRouter.show(_:local:)` is the way in for a
    /// row and sends each kind to its place.
    case remote(RowAddress)
    case log(ProcessLogRef)
    case settings
    /// One workspace's own page, by section and workspace id. Reached from "Edit
    /// workspace…" in the card's menu, and covering the terminal for the same reason
    /// `settings` does: it is a page rather than a window, so it goes where every
    /// other page goes. A page of another Mac leaves with its connection
    /// (`PaneRouter.connectionsChanged`), as a log does.
    case workspaceSettings(WorkspaceAddress)
}

/// What the main window's pane is showing, and therefore which sidebar row is
/// marked.
///
/// The pane holds one thing at a time, three of which the sidebar lists and one of
/// which (settings) belongs to no workspace, so this is the one place that says which
/// won. It is derived rather than stored: `TerminalSelection` holds the selected row
/// of this Mac and `PaneRouter` holds the override, and neither has to know about
/// the other.
///
/// An override covers the local selection instead of replacing it. Nothing about
/// the local terminal changes while a remote session, a log or settings is on screen,
/// so clearing the override puts the local terminal back rather than leaving an empty
/// pane. It is also why leaving settings cannot rely on the selection *changing*: the
/// covered terminal is still the selected one. See `PaneRouter`.
enum PaneSelection: Equatable {
    /// Nothing selected. The pane shows its placeholder.
    case none
    /// A terminal row, of this Mac (`SectionSource.local`) or of another. The pane
    /// shows the session the row has at that moment, so a restart by anyone is
    /// followed with the selection unchanged.
    case row(RowAddress)
    /// A job's log, drawn from its feed (`LogPaneModel`).
    case processLog(ProcessLogRef)
    /// The app's own settings. The one thing here that belongs to no workspace, so
    /// it marks no row in the sidebar and the bar above the pane names it directly.
    case settings
    /// One workspace's own page, by section and workspace id.
    case workspaceSettings(WorkspaceAddress)

    /// A row of this Mac.
    static func local(_ terminal: UUID) -> PaneSelection {
        .row(.local(terminal))
    }

    /// - Parameter local: the selected row of this Mac (`TerminalSelection.row`).
    /// - Parameter override: whatever a sidebar row put in front of it, if any.
    static func resolve(local: UUID?, override: PaneOverride?) -> PaneSelection {
        switch override {
        case let .remote(row): return .row(row)
        case let .log(process): return .processLog(process)
        case .settings: return .settings
        case let .workspaceSettings(address): return .workspaceSettings(address)
        case nil: break
        }
        if let local { return .local(local) }
        return .none
    }

    /// The row of this Mac the pane shows, which is nil for everything else: for a
    /// row of another Mac too, and while something covers the local terminal.
    var localRow: UUID? {
        row(in: .local)
    }

    /// Whether a row is the one on screen. The section is part of the question: two
    /// Macs can have a row with the same id, and matching on the id alone would mark
    /// a row of the wrong section.
    func selects(_ row: RowAddress) -> Bool {
        self == .row(row)
    }

    /// The row of a section the pane is showing, or nil: what marks a row in that
    /// section.
    func row(in source: SectionSource) -> UUID? {
        guard case let .row(row) = self, row.source == source else { return nil }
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
