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
        /// Nothing, while the stopped screen is held back.
        case nothing
        /// The stopped screen, with Restart or without.
        case stopped(restart: Bool)
    }

    let panes: TerminalPanes
    let ref: PaneSessionRef
    /// The pane this model opened, nil before `appear` and after `disappear`. Also what
    /// pairs the two: a close only for an open this model made.
    private(set) var pane: TerminalPane?
    private let held = HeldBackModel()

    init(panes: TerminalPanes, session: String) {
        self.panes = panes
        ref = PaneSessionRef(source: .local, session: session)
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
        guard pane != nil else { return }
        pane = nil
        panes.close(ref)
    }

    /// The pane's surface view, nil until it is made and after the pane closed.
    var surfaceView: NSView? { pane?.surfaceView }

    /// Whether the pane's link ended (the session went) or was refused: either way
    /// the stopped screen is due, after `LocalTerminalView.endedDelay`.
    private var linkIsOver: Bool {
        switch pane?.layout.content {
        case .stopped?, .refused?: true
        case .surface?, nil: false
        }
    }

    /// Starts the wait for the stopped screen when the link is over, and withdraws it
    /// when it is not. Called by the view whenever the pane's state changes; asked
    /// again for the same state it starts no new wait.
    func update(timer: HoldTimer) {
        if linkIsOver {
            held.wait(for: ref.session, delay: LocalTerminalView.endedDelay, timer: timer)
        } else {
            held.end()
        }
    }

    /// What the view draws now. `canRestart` is whether the stopped screen of an ended
    /// session has its Restart (the local store's state has the row). A refused link
    /// has none: nothing says the session went, so a restart could not name what it
    /// replaces.
    func drawn(canRestart: Bool) -> Drawn {
        switch pane?.layout.content ?? .surface {
        case .surface:
            return .surface
        case .stopped:
            return held.shows(ref.session) ? .stopped(restart: canRestart) : .nothing
        case .refused:
            return held.shows(ref.session) ? .stopped(restart: false) : .nothing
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
/// When the link ends (the session went) or is refused, the pane draws the stopped
/// screen, held back for `LocalTerminalView.endedDelay`: a state that gives the row
/// another session, or takes the row away, is on its way and arrives long before, and
/// otherwise (a restart that closed the session and could not open the next) the
/// screen is there. That is what `GhosttyPaneState.ended` was for a session with no
/// surface.
struct LocalSurfacePane: View {
    let panes: TerminalPanes
    let session: String
    /// Whether the row is an agent, which words the stopped screen.
    var isAgent: Bool
    /// Whether the stopped screen of an ended session has its Restart: the local
    /// store's state has the row.
    var canRestart: Bool
    /// The stopped screen's Restart.
    var onRestart: () -> Void
    /// What ends the wait for the stopped screen.
    var endedTimer: HoldTimer

    @State private var model: LocalSurfacePaneModel?

    var body: some View {
        Group {
            switch model?.drawn(canRestart: canRestart) ?? .surface {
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
