import SwiftUI
import AppKit
import Observation
import WiettyShared

/// The line over the top of a pane's surface while its link is down. Drawn over it, so
/// it never changes the surface's size. Only a pane whose policy shows it has one
/// (`TerminalPanePolicy.showsReconnectBar`): a pane of this Mac's terminal makes its
/// link again with no bar.
struct PaneBar: Equatable {
    let text: String
    /// The button's title. Whatever it says, it calls `TerminalPane.reconnectPressed()`,
    /// which knows what it means in each state.
    let button: String

    static let reconnecting = PaneBar(text: "Connection lost. Reconnecting…", button: "Reconnect now")
    static let waiting = PaneBar(text: "Connection lost.", button: "Reconnect")
}

/// What the main window's pane draws for the selected row, of this Mac or of another.
///
/// Separated from the view so the decision can be asserted without AppKit, a window,
/// a surface or a connection. Each answer has a different cause, and what differs by
/// the row's source is its pane's policy's (`TerminalPanePolicy`), never a check of
/// the source here.
///
/// **A selected row never draws the placeholder.** The placeholder says that nothing
/// is selected, and it is drawn for exactly that. A row with a session is its pane,
/// which says the rest from its link: the surface, a bar over it, the stopped screen,
/// or a refusal. A row with no session is either on its way to one or has ended, and
/// the two are told apart from what the window knows.
enum TerminalPaneContent: Equatable {
    /// libghostty or the bundled helper is missing, and no terminal, of this Mac or of
    /// another, can be shown this launch.
    case unavailable(String)
    /// The pane's surface, in a `SurfaceContainer`, with the bar over it while the link
    /// is down. Nil for a pane whose policy has no bar, and while the link is made or
    /// live. Nothing is drawn for the turn before the surface exists.
    case surface(bar: PaneBar?)
    /// The stopped screen, at once: the row's terminal ended and the state says so
    /// (issue #70), the row has no session, or the pane of a row of another Mac was
    /// told its session ended. `canRestart` is whether the screen has its Restart:
    /// only a row a state has can be named on the channel.
    case stopped(isAgent: Bool, canRestart: Bool)
    /// The stopped screen, held back for `TerminalPaneView.endedDelay`, for a pane
    /// whose policy holds it back (`TerminalPanePolicy.holdsBackStoppedScreen`): its
    /// link ended (a restart or a close by another client or by MCP on its way, or a
    /// restart that closed the session and could not open its replacement), or the row
    /// is in no state and has no session to show (just closed, its selection moving
    /// with the next reading of the state). In transit it is never seen.
    case ended(isAgent: Bool, canRestart: Bool)
    /// Nothing, for as long as this window's own action on the selected row is awaited
    /// and the row has nothing to show: its start, or a restart or a close whose state
    /// took the session away. The state that settles the pane arrives before the
    /// action's answer does. Only for a pane whose policy holds the stopped screen back.
    case transit
    /// The pane could not be made, or its link was refused: the message, under
    /// `refusedTitle`. The session may well run. A pane whose policy reopens a refused
    /// one offers Reconnect (`TerminalPanePolicy.reopensRefused`).
    case refused(String)
    /// Nothing is selected. The pane shows its placeholder.
    case empty
    /// A row of this Mac while the local store is not connected: the server is gone or
    /// not reached, and what the surface last drew is of a terminal that may not exist.
    /// The pane's link goes on reconnecting underneath.
    case serverGone

    static let unavailableTitle = "The internal terminal is unavailable"
    static let serverGoneTitle = "The server is not reachable."
    static let refusedTitle = "Cannot show this terminal"
    static let reconnectTitle = "Reconnect"

    /// The session the selected row has in its section's state now, so the pane is on
    /// a restarted row's new session in the same draw the state arrives in. For a row
    /// no state has (it just left, or its store was replaced by an edit and holds
    /// nothing yet), the session it last had (`SelectedRowTrack.session`), which keeps
    /// the pane where it is. Nil when there is neither.
    static func session(state: TerminalRow?, lastSession: String?) -> String? {
        if let state { return state.session.isEmpty ? nil : state.session }
        if let lastSession, !lastSession.isEmpty { return lastSession }
        return nil
    }

    /// - Parameter setupError: `TerminalStack.setupError`.
    /// - Parameter row: the selected row, or nil when nothing is selected.
    /// - Parameter state: the row in its section's state, or nil when no state has it.
    /// - Parameter lastSession: the session the row had in the last state that had it.
    /// - Parameter exited: whether the row's session ended, as its section's state says
    ///   for a row of this Mac (`TerminalPaneInputs.ended`); false for a row of another
    ///   Mac.
    /// - Parameter acting: whether an action of this window on the selected row is
    ///   awaited (`SectionBusy.actingOn`). An action on any other row, or on none, says
    ///   nothing about this one.
    /// - Parameter pane: the state of the pane of the row's session, nil while there is
    ///   none (before the registry has handed the view its pane), which is drawn as
    ///   `connecting`.
    /// - Parameter sectionConnected: whether the row's section's store is connected. A row
    ///   of this Mac is `serverGone` while it is not: its state is the last of a server
    ///   that may be gone.
    static func resolve(setupError: String?, row: RowAddress?, state: TerminalRow?,
                        lastSession: String?, exited: Bool, acting: Bool,
                        pane: RemoteReconnectPolicy.State?,
                        sectionConnected: Bool) -> TerminalPaneContent {
        // The setup error wins over everything: a stack that could not be built has no
        // surfaces, so a selection would only ever reach the stopped screen and the user
        // would be offered a restart of a substrate that is broken.
        if let setupError { return .unavailable(setupError) }
        guard let row else { return .empty }
        // A row of this Mac with no server: said before anything the stale state says.
        if case .local = row.source, !sectionConnected { return .serverGone }
        let policy = TerminalPanePolicy.of(row.source)
        let session = session(state: state, lastSession: lastSession)
        // The row's kind, from its state. A row no state has has none to say, for a
        // row of this Mac as for one of another, and is worded as a terminal.
        let isAgent = state.map { $0.kind == RowKind.claude } ?? false
        // A row no state has cannot be named on the channel, so nothing can restart it.
        let canRestart = state != nil
        // The stopped screen of a row with nothing to show, by its pane's policy.
        let stoppedScreen: TerminalPaneContent
        if !policy.holdsBackStoppedScreen {
            stoppedScreen = .stopped(isAgent: isAgent, canRestart: canRestart)
        } else if acting {
            stoppedScreen = .transit
        } else {
            stoppedScreen = .ended(isAgent: isAgent, canRestart: canRestart)
        }
        if session != nil {
            // An ended terminal still has its model, but all a surface could show is
            // libghostty's "Process exited" line: the stopped screen, at once, also
            // while this window's own restart of it is awaited.
            if exited { return .stopped(isAgent: isAgent, canRestart: canRestart) }
            switch pane ?? .connecting {
            case .connecting, .live:
                return .surface(bar: nil)
            case .reconnecting:
                return .surface(bar: policy.showsReconnectBar ? .reconnecting : nil)
            case .waiting:
                return .surface(bar: policy.showsReconnectBar ? .waiting : nil)
            case .ended:
                return stoppedScreen
            case .refused(let message):
                return .refused(message)
            }
        }
        // A row with no session, in a state: nothing is on its way unless this window
        // started something for it. Started from here, the state that settles it comes
        // first.
        if state != nil {
            return policy.holdsBackStoppedScreen && acting
                ? .transit : .stopped(isAgent: isAgent, canRestart: true)
        }
        // A row no state has and no session it last had.
        return stoppedScreen
    }
}

/// What the window knows of the selected row, turned into what the pane is drawn from:
/// the row in its section's state, the session it shows, whether this window acts on
/// it, whether that session exited, and the session whose pane opens.
///
/// A value made by one pure function, so the composition the view really does is what
/// the tests of the pane's states go through (`TerminalPaneView` and the tests call
/// the same `make`).
struct TerminalPaneInputs: Equatable {
    let setupError: String?
    let row: RowAddress?
    /// The row in its section's state, or nil when no state has it.
    let state: TerminalRow?
    /// The session the row last had (`SelectedRowTrack.session`).
    let lastSession: String?
    /// The session the pane shows (`TerminalPaneContent.session`), or nil.
    let session: String?
    /// Whether an awaited action of this window is for this row. An action for another
    /// row, or for none (an open, a tapped notification), is not.
    let acting: Bool
    /// Whether the session shown ended, as the state of this Mac's section says
    /// (`ended`). Never for a row of another Mac.
    let exited: Bool
    /// Whether the row's section's store is connected.
    let sectionConnected: Bool
    /// The session whose pane is opened, or nil: none for a setup error, no row, no
    /// session, or a session that exited, which the stopped screen replaces.
    let opens: PaneSessionRef?

    /// - Parameter workspaces: the row's section's state.
    /// - Parameter actingOn: the row an awaited action of the row's section is for
    ///   (`SectionBusy.actingOn`), or nil.
    /// - Parameter connected: whether the row's section's store is connected.
    static func make(setupError: String?, row: RowAddress?, workspaces: [Workspace],
                     lastSession: String?, actingOn: UUID?, connected: Bool) -> TerminalPaneInputs {
        let state = row.flatMap { SelectedRow.find($0.terminal, in: workspaces)?.row }
        let session = TerminalPaneContent.session(state: state, lastSession: lastSession)
        var hasExited = false
        if let row, let session { hasExited = ended(session, of: row.source, in: workspaces) }
        let acting = row.map { actingOn == $0.terminal } ?? false
        var opens: PaneSessionRef?
        if setupError == nil, !hasExited, let row, let session {
            opens = PaneSessionRef(source: row.source, session: session)
        }
        return TerminalPaneInputs(setupError: setupError, row: row, state: state, lastSession: lastSession,
                                  session: session, acting: acting, exited: hasExited,
                                  sectionConnected: connected, opens: opens)
    }

    /// Whether a session ended, as the state of the row's section says: for a row of
    /// this Mac, a row of that state has the session and is `ended` (the empty job
    /// name, which the core sends once the terminal is gone). Not `exited`, which is
    /// also true for an agent back at its shell while the terminal lives. A session no
    /// row has is not taken for ended. A row of another Mac never: its pane learns the
    /// end from its link, and draws the stopped screen at once then.
    ///
    /// The state follows the link's end by a few milliseconds when a terminal ends by
    /// itself (the core ends the stream first, `GhosttyService.reap`), so a pane of this
    /// Mac draws its held back screen, empty, for that moment before the stopped one.
    static func ended(_ session: String, of source: SectionSource, in workspaces: [Workspace]) -> Bool {
        guard case .local = source else { return false }
        return LocalRows.find(session: session, in: workspaces)?.row.ended ?? false
    }

    /// What the pane draws, with `pane` the state of the session's pane (nil while
    /// there is none).
    func content(pane: RemoteReconnectPolicy.State?) -> TerminalPaneContent {
        TerminalPaneContent.resolve(setupError: setupError, row: row, state: state, lastSession: lastSession,
                                    exited: exited, acting: acting, pane: pane,
                                    sectionConnected: sectionConnected)
    }
}

/// What the pane of one session draws from: the session's pane in `TerminalPanes`,
/// opened while the view is shown, and the one rebuild of a pane whose helper went.
///
/// A model rather than state in the view, so its steps can be asserted with the app's
/// own panes and turns the test runs.
@MainActor
@Observable
final class PaneSessionModel {
    let panes: TerminalPanes
    let ref: PaneSessionRef
    /// The pane this model opened, nil before `appear` and after `disappear`. Also what
    /// pairs the two: a close only for an open this model made.
    private(set) var pane: TerminalPane?
    /// Whether the pane was made again by itself after its helper went, which happens
    /// once for this view.
    @ObservationIgnored private var helperRetried = false
    /// Set while that is waiting for its turn.
    private var helperRetryPending = false
    @ObservationIgnored private let nextTurn: @MainActor (@escaping @MainActor () -> Void) -> Void

    /// - Parameter nextTurn: on a later main turn. The main queue in the app.
    init(panes: TerminalPanes, ref: PaneSessionRef,
         nextTurn: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
             DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
         }) {
        self.panes = panes
        self.ref = ref
        self.nextTurn = nextTurn
    }

    /// The view appeared: the session's pane is opened, which makes its surface on the
    /// next turn and its link to the stream.
    func appear() {
        guard pane == nil else { return }
        pane = panes.open(ref)
    }

    /// The view went: the pane is closed, which destroys its surface (D3).
    func disappear() {
        helperRetryPending = false
        guard pane != nil else { return }
        pane = nil
        panes.close(ref)
    }

    /// The refused screen's Reconnect: the pane is made again from nothing, a new
    /// surface, bridge and link (`TerminalPanes.reopen`). Nothing while not shown.
    func reconnect() {
        guard pane != nil else { return }
        helperRetryPending = false
        pane = panes.reopen(ref)
    }

    /// The bar's button (`TerminalPane.reconnectPressed()`).
    func reconnectPressed() {
        pane?.reconnectPressed()
    }

    /// The pane's surface view, nil until it is made and after the pane closed.
    var surfaceView: NSView? { pane?.surfaceView }

    /// Called by the view whenever the pane's state changes; asked again for the same
    /// state it does nothing more. A pane whose policy reopens a refused one, failed
    /// because its helper went away, is made again, once, on the next turn: the session
    /// runs, and a helper is the pane's to bring back (spec section 5). Any other
    /// refusal waits for Reconnect.
    func update() {
        guard let pane, pane.policy.reopensRefused, !helperRetried,
              pane.state == .refused(TerminalPane.helperGoneText) else { return }
        helperRetried = true
        helperRetryPending = true
        nextTurn { [weak self] in
            guard let self, self.helperRetryPending else { return }
            self.reconnect()
        }
    }

    /// What the view draws for `content`: nothing in place of the refusal while the
    /// pane is about to be made again by itself.
    func drawn(_ content: TerminalPaneContent) -> TerminalPaneContent {
        if helperRetryPending, case .refused = content { return .transit }
        return content
    }
}

/// The main window's pane for the selected row of any section.
///
/// Decides what the pane draws for the row (`TerminalPaneContent`), and for a row with
/// a session that has not exited opens that session's pane in `TerminalPanes` while it
/// is shown. The surface exists only then (D3): selecting another row closes the pane
/// and destroys its surface, and showing the row again makes a new one from the model's
/// snapshot, history included. The terminal keeps running meanwhile, because its pty
/// and its model are the serving Mac's core's, not the surface's.
///
/// **The row, not a session.** The view reads the row's section where it is drawn, so
/// every state draws it again, and each time it shows the session the row has then. It
/// keys what it draws by the row's address, so another row in the same position starts
/// with nothing remembered, and keys the pane under it by the session
/// (`PaneSessionRef`): a row that got another session gets another pane, and the one of
/// the session that ended is closed, with nothing told to do so.
///
/// **A row that left** is noticed here for every section: this view exists exactly as
/// long as its row is the selection, so it feeds each state to a `SelectedRowTrack` and
/// hands on what that decides (`onRowGone`). For a row of this Mac the caller lets
/// `TerminalSelection` decide, by the same rule.
///
/// **The bar** is drawn over the top of the surface, not above it, and only for a pane
/// whose policy shows it: the surface's container keeps the whole pane, so a bar that
/// comes and goes changes neither the grid the pane claims nor what is visible of a
/// grid imposed on it. It comes and goes with no animation.
///
/// **A terminal that has ended** is not shown: the pane draws a stopped screen with
/// Restart instead (issue #70). `readOutput` and the MCP server read the terminal's
/// screen model, which the reap keeps until the row is closed.
struct TerminalPaneView: View {
    /// `TerminalStack.panes`: the owner of every pane's surface. Nil only on a stack
    /// with no real host or no helper, which has a `setupError` in the app (a test's
    /// stack on a fake host has neither, and draws nothing for a terminal).
    let panes: TerminalPanes?
    /// `TerminalStack.setupError`: what is wrong with the terminal, if anything.
    let setupError: String?
    /// The selected row, or nil for the placeholder.
    let row: RowAddress?
    /// The row's section's store. Nil when there is none for it, which draws the
    /// session the row last had, or the stopped screen with no Restart.
    var store: WorkspaceStore?
    /// The row's section's busy state: an action on the row (`actingOn`) holds back a
    /// stopped screen of a pane whose policy does so, and any action holds the stopped
    /// screen's Restart, since a press would not be started. Nil holds nothing.
    var busy: SectionBusy?
    /// The stopped screen's Restart. Handed up rather than calling a store here, so it
    /// goes through the section's own awaited restart, which refuses a second press
    /// while the first is not answered (`SectionBusy`).
    var onRestart: () -> Void = {}
    /// The row left its section. Called once, with the row to select in its place, or
    /// nil when none takes it.
    var onRowGone: (UUID?) -> Void = { _ in }

    /// How long a held back stopped screen waits (`TerminalPaneContent.ended`). Long
    /// enough for a state to cross the local socket and be read, many times over, and
    /// short enough that a row that really ended offers its Restart without a wait
    /// anyone would notice as one.
    static let endedDelay: Duration = .milliseconds(250)
    /// What ends that wait. The app's sleeps; a test passes one it fires itself.
    var endedTimer: HoldTimer = .sleeping

    var body: some View {
        TerminalPaneRow(view: self)
            // Load bearing. Without it, selecting row B after row A keeps this
            // position's view and with it A's `SelectedRowTrack`: a B that cannot be
            // looked up yet would show A's last session, and the state that had A
            // would pass for one that had B, so a B no state has carried would be
            // taken for a row that left.
            .id(row)
            // `maxHeight: .infinity` is load bearing, not cosmetic. `SurfaceContainer`
            // is an `NSViewRepresentable`, which has no ideal size and takes whatever
            // it is offered, while the placeholders ask for their content. Without this
            // the pane was as tall as its placeholder, which under the previous
            // `HSplitView` made the whole split view 240 points tall and put it at the
            // bottom of a window nearly a thousand points high (measured then:
            // `NSSplitView own=(0,0 1369x240)` with no terminal open, `1369x1002` with
            // one). Both minimums come from `SidebarWidth`, because the sidebar's
            // ceiling and the window's own minimum size are derived from them.
            .frame(minWidth: SidebarWidth.paneMinimum, minHeight: SidebarWidth.paneMinimumHeight,
                   maxHeight: .infinity)
    }
}

/// `TerminalPaneView` for one row: what it draws and what it remembers.
private struct TerminalPaneRow: View {
    let view: TerminalPaneView

    /// What is remembered of the row between states. A reference, and not observed: it
    /// is written after every state, and read only in a body the state itself has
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
        let seen = Seen(workspaces: view.store?.workspaces ?? [], connected: view.store?.state == .connected)
        let inputs = TerminalPaneInputs.make(setupError: view.setupError, row: view.row,
                                             workspaces: seen.workspaces, lastSession: memory.track.session,
                                             actingOn: view.busy?.actingOn,
                                             connected: seen.connected)
        let content = { (pane: RemoteReconnectPolicy.State?) in
            inputs.content(pane: pane)
        }
        Group {
            if let ref = inputs.opens, let panes = view.panes {
                TerminalSessionPane(panes: panes, ref: ref, content: content, view: view)
                    // Load bearing. The pane opens its session in `onAppear` and closes
                    // it in `onDisappear`, and one pane position does not get a new view
                    // for a new session for free: without an id of its own, a row whose
                    // session was replaced would keep this view, and with it the pane of
                    // the session that ended.
                    .id(ref)
            } else {
                PaneContentView(content: content(nil), key: inputs.session ?? "", surface: nil, view: view)
            }
        }
        .onChange(of: seen, initial: true) { _, seen in
            guard let row = view.row else { return }
            switch memory.track.saw(seen.workspaces, connected: seen.connected, row: row.terminal) {
            case .keep: break
            case let .select(next): view.onRowGone(next)
            case .clear: view.onRowGone(nil)
            }
        }
    }
}

/// The pane of one session, opened in `onAppear` and closed in `onDisappear`, keyed by
/// its session. One close for one open, so the registry's count stays right when
/// SwiftUI runs a new view's appear before the old one's disappear.
private struct TerminalSessionPane: View {
    let panes: TerminalPanes
    let ref: PaneSessionRef
    /// What the pane draws for a state of its pane.
    let content: (RemoteReconnectPolicy.State?) -> TerminalPaneContent
    let view: TerminalPaneView

    @State private var model: PaneSessionModel?

    var body: some View {
        let drawn = model.map { $0.drawn(content($0.pane?.state)) } ?? content(nil)
        PaneContentView(content: drawn, key: ref.session, surface: model?.surfaceView, view: view,
                        onReconnect: TerminalPanePolicy.of(ref.source).reopensRefused
                            ? { model?.reconnect() } : nil,
                        onBarButton: { model?.reconnectPressed() })
            .transaction { $0.animation = nil }
            .onChange(of: model?.pane?.state) {
                model?.update()
            }
            .onAppear {
                let model = model ?? PaneSessionModel(panes: panes, ref: ref)
                self.model = model
                model.appear()
                model.update()
            }
            .onDisappear {
                model?.disappear()
            }
    }
}

/// Draws one `TerminalPaneContent`.
private struct PaneContentView: View {
    let content: TerminalPaneContent
    /// What a held back stopped screen waits for: a row that ends twice waits twice.
    let key: String
    let surface: NSView?
    let view: TerminalPaneView
    /// The refused screen's Reconnect, or nil for none.
    var onReconnect: (() -> Void)?
    var onBarButton: () -> Void = {}

    var body: some View {
        switch content {
        case .unavailable(let error):
            ContentUnavailableView {
                Label(TerminalPaneContent.unavailableTitle, systemImage: "bolt.slash")
            } description: {
                Text(error)
            }
        case .serverGone:
            ContentUnavailableView {
                Label(TerminalPaneContent.serverGoneTitle, systemImage: "bolt.slash")
            }
        case .surface(let bar):
            Group {
                // Nil for one main turn after the open (the owner creates the surface on
                // the next turn), and nothing is drawn meanwhile.
                if let surface {
                    SurfaceContainer(surface: surface)
                } else {
                    Color.clear
                }
            }
            // Over the surface, never above it: the container keeps the whole pane, so
            // the bar changes neither the grid this pane would claim nor how much of an
            // imposed grid is visible. It covers the top of the first row while shown.
            .overlay(alignment: .top) {
                if let bar {
                    PaneBarView(bar: bar, action: onBarButton)
                }
            }
        case let .stopped(isAgent, canRestart):
            stoppedScreen(isAgent: isAgent, canRestart: canRestart)
        case let .ended(isAgent, canRestart):
            HeldBack(key: key, delay: TerminalPaneView.endedDelay, timer: view.endedTimer) {
                stoppedScreen(isAgent: isAgent, canRestart: canRestart)
            }
        case .transit:
            Color.clear
        case .refused(let message):
            ContentUnavailableView {
                Label(TerminalPaneContent.refusedTitle, systemImage: "bolt.slash")
            } description: {
                Text(message)
            } actions: {
                if let onReconnect {
                    Button(TerminalPaneContent.reconnectTitle, action: onReconnect)
                }
            }
        case .empty:
            ContentUnavailableView {
                Label("No terminal selected", systemImage: "terminal")
            } description: {
                Text("Open a terminal in a workspace, or click one in the sidebar.")
            }
        }
    }

    private func stoppedScreen(isAgent: Bool, canRestart: Bool) -> some View {
        TerminalStoppedView(isAgent: isAgent, onRestart: canRestart ? view.onRestart : nil,
                            restartDisabled: view.busy?.isBusy ?? false)
    }
}

/// The line over the top of a pane's surface, in the style of the window's status bar:
/// caption text on the bar material, a divider under it.
private struct PaneBarView: View {
    let bar: PaneBar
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
