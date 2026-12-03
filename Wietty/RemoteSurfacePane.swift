import SwiftUI
import AppKit
import WiettyShared

/// What the pane of a terminal on another Mac draws for a state of its owner.
///
/// Separated from the view so it can be asserted without a window, a surface or a
/// connection: a bar over the surface or not, its text and its button, and the
/// surface, the stopped screen or a message that fills the pane.
struct RemotePaneLayout: Equatable {
    /// The line over the top of the surface while the link is down. Drawn over it, so
    /// it never changes the surface's size.
    struct Bar: Equatable {
        let text: String
        /// The button's title. Whatever it says, it calls
        /// `TerminalPane.reconnectPressed()`, which knows what it means in each state.
        let button: String
    }

    /// What fills the rest of the pane.
    enum Content: Equatable {
        /// The surface, in the container the own pane uses. In `connecting` it may
        /// not exist yet for a turn, and nothing is drawn in its place.
        case surface
        /// The session ended on the other Mac: the stopped screen a terminal of this
        /// Mac gets (`TerminalStoppedView`), with Restart. The surface is still the
        /// pane's until it is hidden, but it is not shown.
        case stopped
        /// No surface at all: the message, under `refusedTitle`.
        case refused(String)
    }

    static let refusedTitle = "Cannot show this terminal"

    let bar: Bar?
    let content: Content

    /// - Parameter state: the pane's state, nil before the registry has handed the
    ///   view its pane, which is drawn as `connecting`.
    /// - Parameter showsBar: the pane's `TerminalPanePolicy.showsReconnectBar`. False
    ///   (a pane of this Mac's own terminal) draws the surface with no bar while the
    ///   link is made again.
    init(state: RemoteReconnectPolicy.State?, showsBar: Bool = true) {
        switch state ?? .connecting {
        case .connecting, .live:
            bar = nil
            content = .surface
        case .reconnecting:
            bar = showsBar ? Bar(text: "Connection lost. Reconnecting…", button: "Reconnect now") : nil
            content = .surface
        case .waiting:
            bar = showsBar ? Bar(text: "Connection lost.", button: "Reconnect") : nil
            content = .surface
        case .ended:
            bar = nil
            content = .stopped
        case .refused(let message):
            bar = nil
            content = .refused(message)
        }
    }
}

extension TerminalPane {
    /// What the pane's view draws now.
    var layout: RemotePaneLayout { RemotePaneLayout(state: state, showsBar: policy.showsReconnectBar) }
}

/// What the stopped screen of a row on another Mac says and offers.
///
/// A row that is in the connection's state can be restarted, whether it has a
/// session that ended or none at all: a restart names the row, and starts one that
/// has no session. With no row (it was closed there, or no state has carried it) the
/// other Mac would answer `not-found`, so the screen then has no Restart, and the
/// terminal wording, since nothing says what the row was.
struct RemoteStoppedContent: Equatable {
    let isAgent: Bool
    let canRestart: Bool

    init(row: TerminalRow?) {
        isAgent = row?.kind == RowKind.claude
        canRestart = row != nil
    }
}

/// What the pane shows for a selected row of another Mac, from the row as the
/// connection's state has it now.
///
/// This is the whole of how a selection follows a restart: the selection names the
/// row, the row's `session` is read here each time the pane is drawn, and a pane is
/// keyed by its session. A row that got another session therefore gets another pane,
/// and the one of the session that ended is closed, with nothing told to do so.
enum RemoteRowContent: Equatable {
    /// A pane attached to this session of the connection. The pane says the rest
    /// itself: live, reconnecting, or ended, which draws the stopped screen.
    case session(String)
    /// No session to attach to, so the stopped screen at once and no pane.
    case stopped(RemoteStoppedContent)

    /// - Parameter row: the selected row in the connection's state, or nil when no
    ///   workspace there has it.
    /// - Parameter lastSession: the session the row had in the last state that had
    ///   the row (`SelectedRowTrack.session`).
    ///
    /// A row with a session shows that session. A row with none shows the stopped
    /// screen with Restart. A row that cannot be looked up shows the session it last
    /// had, which is what keeps the pane where it is while the connection is down or
    /// its store was replaced by an edit, and with none of that the stopped screen
    /// with no Restart.
    static func resolve(row: TerminalRow?, lastSession: String?) -> RemoteRowContent {
        if let row {
            return row.session.isEmpty ? .stopped(RemoteStoppedContent(row: row)) : .session(row.session)
        }
        if let lastSession, !lastSession.isEmpty { return .session(lastSession) }
        return .stopped(RemoteStoppedContent(row: nil))
    }
}

/// The selected row of another Mac, in the main window's pane.
///
/// The view that turns a row into the session to show. It reads the connection's
/// store where it is drawn, so every state draws it again, and each time it shows the
/// session the row has then (`RemoteRowContent.resolve`). The caller keys this view by
/// the row's address, and this view keys the pane under it by the session.
///
/// It is also where a row that left is noticed. This view exists exactly as long as
/// its row is the selection, wherever the sidebar is scrolled to, so it feeds each
/// state to a `SelectedRowTrack` and hands on what that decides (`onRowGone`).
///
/// What is remembered of a row belongs to that row. The view keys what it draws by
/// the row's address, so another row in the same pane position starts with nothing
/// remembered, whoever built this view and however.
struct RemoteRowPane: View {
    let panes: TerminalPanes
    let connection: UUID
    let terminal: UUID
    /// The connection's store. Nil when the controller has none for it, which draws
    /// the session the row last had, or the stopped screen with no Restart.
    var store: WorkspaceStore?
    /// Whether an action of the connection's section is awaited, which holds the
    /// stopped screen's Restart: a press would not be started. Nil never holds it.
    var busy: SectionBusy?
    /// The stopped screen's Restart.
    var onRestart: () -> Void = {}
    /// The row left its section. Called once, with the row to select in its place,
    /// or nil when none takes it.
    var onRowGone: (UUID?) -> Void = { _ in }

    var body: some View {
        RemoteRowPaneContent(panes: panes, connection: connection, terminal: terminal,
                             store: store, busy: busy, onRestart: onRestart, onRowGone: onRowGone)
            // Load bearing. Without it, selecting row B after row A on one connection
            // keeps this position's view and with it A's `SelectedRowTrack`: a B that
            // cannot be looked up yet would show A's last session, and the state that
            // had A would pass for one that had B, so a B no state has carried would
            // be taken for a row that left.
            .id(RowAddress(source: .connection(connection), terminal: terminal))
    }
}

/// `RemoteRowPane` for one row: what it draws and what it remembers.
private struct RemoteRowPaneContent: View {
    let panes: TerminalPanes
    let connection: UUID
    let terminal: UUID
    /// The connection's store. Nil when the controller has none for it, which draws
    /// the session the row last had, or the stopped screen with no Restart.
    var store: WorkspaceStore?
    /// Whether an action of the connection's section is awaited, which holds the
    /// stopped screen's Restart: a press would not be started. Nil never holds it.
    var busy: SectionBusy?
    /// The stopped screen's Restart.
    var onRestart: () -> Void = {}
    var onRowGone: (UUID?) -> Void = { _ in }

    /// What is remembered of the row between states. A reference, and not observed:
    /// it is written after every state, and read only in a body the state itself has
    /// already caused, so writing it must not cause another.
    @State private var memory = Memory()

    private final class Memory {
        var track = SelectedRowTrack()
    }

    /// One state of the section, as far as the track needs it.
    private struct Seen: Equatable {
        let workspaces: [Workspace]
        let connected: Bool
    }

    var body: some View {
        let seen = Seen(workspaces: store?.workspaces ?? [], connected: store?.state == .connected)
        let row = SelectedRow.find(terminal, in: seen.workspaces)?.row
        Group {
            switch RemoteRowContent.resolve(row: row, lastSession: memory.track.session) {
            case let .session(sessionId):
                let session = PaneSessionRef(source: .connection(connection), session: sessionId)
                RemoteSurfacePane(panes: panes, session: session,
                                  stopped: RemoteStoppedContent(row: row), busy: busy,
                                  onRestart: onRestart)
                    // Load bearing. The pane opens its session in `onAppear` and closes
                    // it in `onDisappear`, and one pane position does not get a new view
                    // for a new session for free: without an id of its own, a row whose
                    // session was replaced would keep this view, and with it the pane of
                    // the session that ended. With the id the old view disappears
                    // (closing its pane) and a new one appears (opening the new
                    // session's).
                    .id(session)
            case let .stopped(content):
                TerminalStoppedView(isAgent: content.isAgent,
                                    onRestart: content.canRestart ? onRestart : nil,
                                    restartDisabled: busy?.isBusy ?? false)
            }
        }
        .onChange(of: seen, initial: true) { _, seen in
            switch memory.track.saw(seen.workspaces, connected: seen.connected, row: terminal) {
            case .keep: break
            case let .select(next): onRowGone(next)
            case .clear: onRowGone(nil)
            }
        }
    }
}

/// A terminal that lives on another Mac, in the main window's pane, on a libghostty
/// surface fed through the app's `TerminalBridge`.
///
/// The view owns nothing. Appearing opens the session's pane in `TerminalPanes` and
/// disappearing closes it, one close for one open, so the registry's count stays
/// right when SwiftUI runs a new view's appear before the old one's disappear. The
/// caller keys this view by its session, so a different session or connection is a
/// different view: the old one's disappear closes its pane, the new one's appear
/// opens another. Showing a session again after a hide is a new pane, a new surface
/// and a new attach.
///
/// The surface goes in the same `SurfaceContainer` the own pane uses: pinned top
/// left, at the size of the grid in force when another viewer holds it, with the
/// margin painted in the terminal's background. The surface view itself is told the
/// pane's size by the container and passes it to the pane's grid, as an own pane's
/// does.
///
/// The bar is drawn over the top of the surface, not above it: the surface's
/// container always has the whole pane, so a bar that comes and goes changes neither
/// the grid this pane claims when it owns it nor what is visible of a grid imposed on
/// it. The bar covers the top of the first row while it shows.
///
/// The bar comes and goes with the state, with no animation: a link that keeps
/// dropping switches between `live` and `reconnecting`, and an animated bar would
/// make that worse to look at.
///
/// A session that ended on the other Mac gets the stopped screen a terminal of this
/// Mac gets, in place of the surface and with no bar. Its Restart asks the other Mac
/// for a restart, which gives the row a new session. The view above this one
/// (`RemoteRowPane`) then shows that session, so this view goes and one for the
/// replacement comes.
struct RemoteSurfacePane: View {
    let panes: TerminalPanes
    let session: PaneSessionRef
    /// What the stopped screen says and offers, from the session's row. Without a row
    /// it has the terminal wording and no Restart.
    var stopped = RemoteStoppedContent(row: nil)
    /// Whether an action of the connection's section is awaited, which holds the
    /// stopped screen's button: a press would not be started. Nil never holds it.
    var busy: SectionBusy?
    /// The stopped screen's Restart.
    var onRestart: () -> Void = {}

    /// The pane this view opened, nil before `onAppear` and after `onDisappear`.
    /// Also what pairs the two: a close only for an open this view made.
    @State private var pane: TerminalPane?

    var body: some View {
        let layout = pane?.layout ?? RemotePaneLayout(state: nil)
        Group {
            switch layout.content {
            case .surface:
                // Nil for one main turn after the open (the owner creates the
                // surface on the next turn), and nothing is drawn meanwhile.
                if let surface = pane?.surfaceView {
                    SurfaceContainer(surface: surface)
                } else {
                    Color.clear
                }
            case .stopped:
                TerminalStoppedView(isAgent: stopped.isAgent,
                                    onRestart: stopped.canRestart ? onRestart : nil,
                                    restartDisabled: busy?.isBusy ?? false)
            case .refused(let message):
                ContentUnavailableView {
                    Label(RemotePaneLayout.refusedTitle, systemImage: "bolt.slash")
                } description: {
                    Text(message)
                }
            }
        }
        // Over the surface, never above it: the container keeps the whole pane, so
        // the bar changes neither the grid this pane would claim nor how much of an
        // imposed grid is visible. It covers the top of the first row while shown.
        .overlay(alignment: .top) {
            if let bar = layout.bar {
                RemotePaneBar(bar: bar) { pane?.reconnectPressed() }
            }
        }
        .transaction { $0.animation = nil }
        .onAppear {
            guard pane == nil else { return }
            pane = panes.open(session)
        }
        .onDisappear {
            guard pane != nil else { return }
            pane = nil
            panes.close(session)
        }
    }
}

/// The line over the top of a remote pane's surface, in the style of the window's status bar:
/// caption text on the bar material, a divider under it.
private struct RemotePaneBar: View {
    let bar: RemotePaneLayout.Bar
    let action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(bar.text)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(bar.button, action: action)
                    .controlSize(.small)
            }
            .font(.caption)
            .padding(.horizontal, 10)
            .frame(minHeight: StatusBarView.height)
            Divider()
        }
        .background(.bar)
    }
}
