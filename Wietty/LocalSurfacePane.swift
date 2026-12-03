import SwiftUI
import AppKit
import Observation

/// What `LocalSurfacePane` draws from: the pane of one session of this Mac, opened
/// while the view is shown, and the wait that holds its stopped screen back.
///
/// A model rather than state in the view, so what the pane draws, and when its stopped
/// screen comes, can be asserted with the app's own panes and a timer the test fires.
@MainActor
@Observable
final class LocalSurfacePaneModel {
    /// What the view draws.
    enum Drawn: Equatable {
        /// The pane's surface, while its link is being made, is live, or is made again
        /// (no bar: a local pane's policy has none). Nothing for the turn before the
        /// surface exists.
        case surface
        /// Nothing: while the stopped screen is held back, while this window acts on
        /// the row, and for the turn before a pane whose helper went is made again.
        case nothing
        /// The stopped screen, with Restart or without: the session ended.
        case stopped(restart: Bool)
        /// The link was refused, or the pane failed (its helper went away, its surface
        /// could not be made): the message, with Reconnect (`reconnect()`). The session
        /// may well run; nothing says it ended.
        case refused(String)
    }

    let panes: TerminalPanes
    let ref: PaneSessionRef
    /// The pane this model opened, nil before `appear` and after `disappear`. Also what
    /// pairs the two: a close only for an open this model made.
    private(set) var pane: TerminalPane?
    private let held = HeldBackModel()
    /// Whether the pane was made again by itself after its helper went, which happens
    /// once for this view.
    @ObservationIgnored private var helperRetried = false
    /// Set while that is waiting for its turn.
    private var helperRetryPending = false
    @ObservationIgnored private let nextTurn: @MainActor (@escaping @MainActor () -> Void) -> Void

    /// - Parameter nextTurn: on a later main turn. The main queue in the app.
    init(panes: TerminalPanes, session: String,
         nextTurn: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
             DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
         }) {
        self.panes = panes
        ref = PaneSessionRef(source: .local, session: session)
        self.nextTurn = nextTurn
    }

    /// The view appeared: the session's pane is opened, which makes its surface on the
    /// next turn and its link to `LocalStreamServer`.
    func appear() {
        guard pane == nil else { return }
        pane = panes.open(ref)
    }

    /// The view went: the pane is closed, which destroys its surface (D3), and a held
    /// back stopped screen is withdrawn.
    func disappear() {
        held.end()
        helperRetryPending = false
        guard pane != nil else { return }
        pane = nil
        panes.close(ref)
    }

    /// The refused screen's Reconnect: the pane is made again from nothing, a new
    /// surface, bridge and link (`TerminalPanes.reopen`). Nothing while not shown.
    func reconnect() {
        guard pane != nil else { return }
        held.end()
        pane = panes.reopen(ref)
    }

    /// The pane's surface view, nil until it is made and after the pane closed.
    var surfaceView: NSView? { pane?.surfaceView }

    /// Called by the view whenever the pane's state changes; asked again for the same
    /// state it does nothing more. An ended session starts the wait for the stopped
    /// screen (`LocalTerminalView.endedDelay`). A pane that failed because its helper
    /// went away is made again, once, on the next turn: the session runs, and a
    /// helper is the pane's to bring back (spec section 5). Any other refusal waits
    /// for Reconnect.
    func update(timer: HoldTimer) {
        switch pane?.layout.content {
        case .stopped?:
            held.wait(for: ref.session, delay: LocalTerminalView.endedDelay, timer: timer)
        case .refused(let message)? where message == TerminalPane.helperGoneText && !helperRetried:
            held.end()
            helperRetried = true
            helperRetryPending = true
            nextTurn { [weak self] in
                guard let self, self.helperRetryPending else { return }
                self.helperRetryPending = false
                self.reconnect()
            }
        case .refused?, .surface?, nil:
            held.end()
        }
    }

    /// What the view draws now. `canRestart` is whether the stopped screen of an ended
    /// session has its Restart (the local store's state has the row). `acting` is
    /// whether this window's own action on the row is awaited (`SectionBusy.actingOn`):
    /// its restart or close ended the session and the state that settles the pane is
    /// on its way, so the stopped screen, whose Restart the section would refuse, is
    /// not drawn meanwhile, however long the action takes.
    func drawn(canRestart: Bool, acting: Bool = false) -> Drawn {
        switch pane?.layout.content ?? .surface {
        case .surface:
            return .surface
        case .stopped:
            return held.shows(ref.session) && !acting ? .stopped(restart: canRestart) : .nothing
        case .refused(let message):
            return helperRetryPending ? .nothing : .refused(message)
        }
    }
}

/// The surface of one local session, opened in `onAppear` and closed in
/// `onDisappear`, keyed by its session as `RemoteSurfacePane` is.
///
/// The surface exists while this view does (D3). It is fed from the stream through a
/// bridge and a `LocalSocketLink` to the stack's `LocalStreamServer`, as every other
/// client of the stream is, and its first snapshot carries the terminal's history from
/// the model. It claims the grid as it comes on display (D4). A lost link is made
/// again with no bar, for as long as it takes.
///
/// When the link ends (the session went), the pane draws the stopped screen, held
/// back for `LocalTerminalView.endedDelay` and not at all while this window's action
/// on the row is awaited: a state that gives the row another session, or takes the
/// row away, is on its way and arrives long before, and otherwise (a restart that
/// closed the session and could not open the next) the screen is there. That is what
/// `GhosttyPaneState.ended` was for a session with no surface. When the link is
/// refused, or the pane fails, it draws the message with Reconnect, which makes the
/// pane again; a helper that went away is made again once by itself.
struct LocalSurfacePane: View {
    let panes: TerminalPanes
    let session: String
    /// Whether the row is an agent, which words the stopped screen.
    var isAgent: Bool
    /// Whether the stopped screen of an ended session has its Restart: the local
    /// store's state has the row.
    var canRestart: Bool
    /// Whether this window's own action on the row is awaited, which keeps the
    /// stopped screen off.
    var acting: Bool = false
    /// The stopped screen's Restart.
    var onRestart: () -> Void
    /// What ends the wait for the stopped screen.
    var endedTimer: HoldTimer

    @State private var model: LocalSurfacePaneModel?

    static let reconnectTitle = "Reconnect"

    var body: some View {
        Group {
            switch model?.drawn(canRestart: canRestart, acting: acting) ?? .surface {
            case .surface:
                if let surface = model?.surfaceView {
                    SurfaceContainer(surface: surface)
                } else {
                    Color.clear
                }
            case .nothing:
                Color.clear
            case .stopped(let restart):
                TerminalStoppedView(isAgent: isAgent, onRestart: restart ? onRestart : nil)
            case .refused(let message):
                // As a refused pane of another Mac (`RemoteSurfacePane`), with the button
                // a local pane's policy keeps off its (absent) bar.
                ContentUnavailableView {
                    Label(RemotePaneLayout.refusedTitle, systemImage: "bolt.slash")
                } description: {
                    Text(message)
                } actions: {
                    Button(Self.reconnectTitle) { model?.reconnect() }
                }
            }
        }
        .onChange(of: model?.pane?.layout.content) {
            model?.update(timer: endedTimer)
        }
        .onAppear {
            let model = model ?? LocalSurfacePaneModel(panes: panes, session: session)
            self.model = model
            model.appear()
            model.update(timer: endedTimer)
        }
        .onDisappear {
            model?.disappear()
        }
    }
}
