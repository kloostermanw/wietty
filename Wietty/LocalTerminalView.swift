import SwiftUI
import AppKit
import WiettyShared

/// What the terminal half of the main window has to draw.
///
/// Separated from the view so the decision can be asserted without AppKit, a
/// window, or a Metal device. Each answer has a different cause.
///
/// **A selected row never draws the placeholder.** The placeholder says that
/// nothing is selected, and it is drawn for exactly that. A row that is selected
/// and has a session is its terminal, whose pane (`LocalSurfacePane`) says the rest
/// from its link: the surface, or the stopped screen held back once the session
/// went. A row with no session is either on its way to one or has ended, and the
/// two are told apart from what the window knows (see `resolve`).
enum GhosttyPaneState: Equatable {
    /// libghostty or the bundled helper is missing, and no terminal on this
    /// substrate can ever work this launch.
    case unavailable(String)
    /// A selected row with a session that has not exited. The pane shows it through
    /// a pane of its own (`LocalSurfacePane`), whose surface exists while it is shown,
    /// and which draws the stopped screen, held back for `LocalTerminalView.endedDelay`,
    /// when its link to the session ended: a restart or a close by another client or by
    /// MCP on its way, or a restart that closed the session and could not open its
    /// replacement. A refused or failed pane draws its message with Reconnect instead
    /// (`LocalSurfacePaneModel.Drawn.refused`).
    case terminal
    /// A selected row whose terminal has ended, whether stopped from its row or
    /// because its shell exited, and a selected row that has no session at all. A
    /// surface may still exist, but all it can show is libghostty's "Process exited"
    /// line, so the pane offers a restart instead (issue #70). Drawn at once: the
    /// state itself says the terminal ended.
    case stopped
    /// A selected row that no state has and that has no session to show, with nothing
    /// awaited: a row that was just closed, whose selection moves with the next
    /// reading of the state. The pane draws the stopped screen, held back for
    /// `LocalTerminalView.endedDelay`, so in practice it is never seen.
    ///
    /// `canRestart` is whether that screen has its Restart, and it never has here: a
    /// row no state has cannot be named on the channel, as the screen of a row of
    /// another Mac that no state carries has none (`RemoteStoppedContent`). The same
    /// rule gives the stopped screen of a `terminal` pane its Restart only for a row
    /// the state has (`LocalSurfacePane.canRestart`).
    case ended(canRestart: Bool)
    /// The pane draws nothing, for as long as this window's own action on a
    /// selected row with no session is awaited: its start, or a restart or a close
    /// whose state took the session away. The state that settles what the pane shows
    /// arrives before the action's answer does. No other case draws nothing for a
    /// selected row, apart from the moments a stopped screen is held back.
    case transit
    /// Nothing is selected. The pane shows its placeholder.
    case empty

    /// - Parameter setupError: `GhosttyStack.setupError`.
    /// - Parameter selected: whether a row of this Mac is selected. Defaults to
    ///   whether there is a session, for a caller that knows nothing else.
    /// - Parameter session: the session the selected row has
    ///   (`LocalRowContent.session`), or nil when it has none.
    /// - Parameter exited: `ProjectStore.isSessionExited` for that session.
    /// - Parameter rowKnown: whether the local store's state has the selected row.
    /// - Parameter acting: whether an action of this window on the selected row is
    ///   awaited (`SectionBusy.actingOn`). An action on any other row, or on none,
    ///   says nothing about this one.
    static func resolve(setupError: String?, selected: Bool? = nil, session: String?,
                        exited: Bool = false, rowKnown: Bool = true,
                        acting: Bool = false) -> GhosttyPaneState {
        // The setup error wins over everything: a stack that could not be built
        // has no surfaces, so a selection would only ever reach the stopped screen
        // and the user would be offered a restart of a substrate that is broken.
        // The reason has to be the thing on screen.
        if let setupError { return .unavailable(setupError) }
        guard selected ?? (session != nil) else { return .empty }
        // A session: its pane shows it, and says itself when it went.
        if session != nil { return exited ? .stopped : .terminal }
        // From here the row has nothing to show. While this window's own action on
        // it is awaited, the state that settles it is on its way, and arrives
        // before the action's answer does.
        if acting { return .transit }
        // No state has the row, so nothing can restart it.
        guard rowKnown else { return .ended(canRestart: false) }
        // The row has no session at all: nothing is on its way.
        return .stopped
    }
}

/// What the pane is drawn from for the selected row of this Mac, put together from
/// what the window knows. A value made by one pure function, so the composition the
/// window really does is what the tests of the pane's states go through.
struct LocalRowContent: Equatable {
    /// Whether a row of this Mac is selected.
    let selected: Bool
    /// The session the pane shows for it, or nil.
    let session: String?
    /// Whether the local store's state has the row.
    let rowKnown: Bool
    /// Whether an action of this window on the row is awaited.
    let acting: Bool
    /// Whether the row is an agent, which words the stopped screen.
    let isAgent: Bool

    /// - Parameter selected: `PaneSelection.localRow`: the selected row of this Mac
    ///   when it is what the pane shows, or nil.
    /// - Parameter workspaces: the local store's state.
    /// - Parameter last: `TerminalSelection.current`, the session the row last had.
    /// - Parameter actingOn: the row an awaited action of the local section is for
    ///   (`SectionBusy.actingOn`), or nil.
    /// - Parameter agentOfSession: whether a session is an agent's, asked only for a
    ///   row no state has, whose kind the state cannot say.
    static func resolve(selected: UUID?, workspaces: [Workspace], last: String?, actingOn: UUID?,
                        agentOfSession: (String) -> Bool) -> LocalRowContent {
        guard let selected else {
            return LocalRowContent(selected: false, session: nil, rowKnown: false,
                                   acting: false, isAgent: false)
        }
        let row = SelectedRow.find(selected, in: workspaces)?.row
        let session = session(row: row, last: last)
        return LocalRowContent(selected: true, session: session, rowKnown: row != nil,
                               acting: actingOn == selected,
                               isAgent: row.map { $0.kind == RowKind.claude }
                                   ?? session.map(agentOfSession) ?? false)
    }

    /// What the pane draws for this content.
    func state(setupError: String?, exited: Bool) -> GhosttyPaneState {
        .resolve(setupError: setupError, selected: selected, session: session,
                 exited: exited, rowKnown: rowKnown, acting: acting)
    }

    /// The session the row has in the local store's state now, so the pane is on a
    /// restarted row's new session in the same draw the state arrives in. For a row
    /// no state has (it just left), the session it last had, which keeps the pane
    /// where it is. Nil when there is neither. The rule `RemoteRowContent.resolve`
    /// has for a row of another Mac.
    ///
    /// - Parameter row: the selected row in the local store's state, or nil.
    /// - Parameter last: `TerminalSelection.current`.
    static func session(row: TerminalRow?, last: String?) -> String? {
        if let row { return row.session.isEmpty ? nil : row.session }
        if let last, !last.isEmpty { return last }
        return nil
    }
}

/// When something that is held back may be drawn: after a time, and only for the
/// key the wait was started for.
///
/// A model and not a sleep in a view, so the moment is a `HoldTimer`'s and a test
/// fires it. The view that owns one draws its content only while `shows` its key.
@MainActor
@Observable
final class HeldBackModel {
    /// The key whose time has passed, or nil while a wait runs and before any.
    private(set) var shown: String?
    @ObservationIgnored private var waiting: (key: String, token: Int, cancel: @MainActor () -> Void)?
    @ObservationIgnored private var lastToken = 0

    /// Whether the content for `key` may be drawn.
    func shows(_ key: String) -> Bool { shown == key }

    /// Starts the wait for `key`, unless that is the key already waited for or
    /// shown. A wait for another key is withdrawn, and what was shown for another
    /// key is not shown for this one.
    func wait(for key: String, delay: Duration, timer: HoldTimer) {
        guard shown != key, waiting?.key != key else { return }
        end()
        lastToken += 1
        let token = lastToken
        let cancel = timer.schedule(delay) { [weak self] in
            // A timer that fires although it was withdrawn shows nothing.
            guard let self, self.waiting?.token == token else { return }
            self.waiting = nil
            self.shown = key
        }
        waiting = (key: key, token: token, cancel: cancel)
    }

    /// Withdraws the wait and shows nothing: the view went.
    func end() {
        waiting?.cancel()
        waiting = nil
        // Only when something was shown, so a view drawn from this is not told of a
        // change that changed nothing.
        if shown != nil { shown = nil }
    }
}

/// A local terminal in the main window's pane on the libghostty substrate.
///
/// Decides what the pane draws for the selected row of this Mac
/// (`GhosttyPaneState`), and for a row with a session hands the pane to
/// `LocalSurfacePane`, which opens the session's pane in `TerminalPanes` while it is
/// shown. The surface exists only then (D3): selecting another row closes the pane
/// and destroys its surface, and showing the row again makes a new one from the
/// model's snapshot, history included. The terminal keeps running meanwhile, because
/// its pty and its model are the core's, not the surface's.
///
/// A terminal that has ended is not shown: the pane draws a stopped screen with
/// Restart instead (issue #70), since all a surface could show is libghostty's
/// "Process exited" line. A selected row whose session went with nothing awaited
/// gets that screen too, a moment later, from its pane's link, and never the
/// placeholder. `readOutput` and the MCP server read the terminal's screen model,
/// which the reap keeps until the row is closed, so they still get that last screen
/// and the history before it.
struct LocalTerminalView: View {
    /// `TerminalStack.setupError`: what is wrong with the terminal, if anything.
    let setupError: String?
    /// `TerminalStack.panes`: the owner of every pane's surface. Nil only on a stack
    /// with no real host or no helper, which has a `setupError` in the app (a test's
    /// stack on a fake host has neither, and draws nothing for a terminal).
    let panes: TerminalPanes?
    /// The session the selected row has (`LocalRowContent.session`), or nil: for no
    /// selection, and for a selected row that has no session.
    let session: String?
    /// Whether a row of this Mac is selected. Nil says "when there is a session".
    var selected: Bool?
    /// `ProjectStore.isSessionExited` for `session`.
    var exited: Bool = false
    /// Whether the local store's state has the selected row. Also whether the
    /// stopped screen of its pane has its Restart.
    var rowKnown: Bool = true
    /// Whether an action of this window on the selected row is awaited.
    var acting: Bool = false
    /// Whether the selected row is an agent, which only changes the wording of the
    /// stopped screen.
    var isAgent: Bool = false
    /// The stopped screen's Restart button. Wired by `ContentView` to the restart of
    /// the selected row on the control channel (`restartRow`), which reopens the row
    /// with its own command. Nothing selects the replacement: the pane shows the
    /// row, and leaves this screen when the row has its new session.
    var onRestart: () -> Void = {}

    /// How long the stopped screen of a session that went is held back (by
    /// `LocalSurfacePane`, and for `GhosttyPaneState.ended`). Long enough for a state
    /// to cross the local socket and be read, many times over, and short enough that
    /// a row that really ended offers its Restart without a wait anyone would notice
    /// as one.
    static let endedDelay: Duration = .milliseconds(250)
    /// What ends that wait. The app's sleeps; a test passes one it fires itself.
    var endedTimer: HoldTimer = .sleeping

    var body: some View {
        Group {
            switch GhosttyPaneState.resolve(setupError: setupError,
                                            selected: selected,
                                            session: session,
                                            exited: exited,
                                            rowKnown: rowKnown,
                                            acting: acting) {
            case .unavailable(let error):
                ContentUnavailableView {
                    Label("The internal terminal is unavailable", systemImage: "bolt.slash")
                } description: {
                    Text(error)
                }
            case .terminal:
                // `session` is non-nil by construction: `resolve` only answers
                // `.terminal` for one.
                if let panes, let session {
                    LocalSurfacePane(panes: panes, session: session, isAgent: isAgent,
                                     canRestart: rowKnown, acting: acting, onRestart: onRestart,
                                     endedTimer: endedTimer)
                        // Load bearing, as for a remote pane: the pane opens its
                        // session in `onAppear` and closes it in `onDisappear`, so a
                        // row that got another session needs another view.
                        .id(session)
                } else {
                    EmptyView()
                }
            case .stopped:
                TerminalStoppedView(isAgent: isAgent, onRestart: onRestart)
            case .ended(let canRestart):
                // Keyed by the session, so a row that ends twice waits twice.
                HeldBack(key: session ?? "", delay: Self.endedDelay, timer: endedTimer) {
                    TerminalStoppedView(isAgent: isAgent, onRestart: canRestart ? onRestart : nil)
                }
            case .transit:
                Color.clear
            case .empty:
                ContentUnavailableView {
                    Label("No terminal selected", systemImage: "terminal")
                } description: {
                    Text("Open a terminal in a workspace, or click one in the sidebar.")
                }
            }
        }
        // `maxHeight: .infinity` is load bearing, not cosmetic. Only one thing in
        // this window ever asks for the whole height on its own: `SurfaceContainer`
        // is an `NSViewRepresentable`, which has no ideal size and therefore takes
        // whatever it is offered, while both placeholders below ask for their
        // content. Without this the pane was as tall as its placeholder, which under
        // the previous `HSplitView` made the entire split view 240 points tall (this
        // minimum) and put it at the bottom of a window nearly a thousand points
        // high, because an AppKit view laid out short of its superview keeps its
        // bottom left origin. Measured then: `NSSplitView own=(0,0 1369x240)` with no
        // terminal open, `1369x1002` with one. The sidebar cannot carry the greed
        // instead: it sizes itself from its own content, which is what keeps the
        // workspace list from stretching.
        //
        // Both minimums come from `SidebarWidth` because the sidebar's ceiling and
        // the window's own minimum size are derived from them.
        .frame(minWidth: SidebarWidth.paneMinimum, minHeight: SidebarWidth.paneMinimumHeight,
               maxHeight: .infinity)
    }
}

/// Draws nothing for a time and then its content. What `GhosttyPaneState.ended` is
/// drawn with: nothing of the content exists until the time has passed, so a view
/// that goes before then was never seen and its default button never took a Return.
/// When and for which key is `HeldBackModel`'s; this view only starts the wait for
/// its key and ends it when it goes.
private struct HeldBack<Content: View>: View {
    let key: String
    let delay: Duration
    let timer: HoldTimer
    @ViewBuilder let content: () -> Content
    @State private var model = HeldBackModel()

    var body: some View {
        Group {
            if model.shows(key) { content() } else { Color.clear }
        }
        .onChange(of: key, initial: true) { _, key in
            model.wait(for: key, delay: delay, timer: timer)
        }
        .onDisappear { model.end() }
    }
}

/// A surface view that can be given the size of a grid.
///
/// The pane knows nothing about libghostty, so what it needs from a surface view is
/// said here: the size it has to have, if it has one, and the colour of the margin
/// around it. `GhosttySurfaceView` is the one real conformer; a view that does not
/// conform simply fills its container.
@MainActor
protocol GridSizedSurface: AnyObject {
    /// The size in points that shows the grid imposed on this surface, or nil to
    /// fill the pane. Set through `PaneSurfaceHosting.impose(grid:on:)`.
    var imposedSize: CGSize? { get }
    /// The terminal's background colour, which the pane draws around a grid
    /// smaller than itself.
    var marginColor: NSColor { get }
    /// The pane changed size, or the surface was just put in it: the grid that fits
    /// the pane, which is what the pane claims, may have moved.
    func paneSizeDidChange()
    // A conformer calls `SurfaceContainerView.surfaceSizingDidChange()` on its
    // superview whenever either of these changes.
}

/// Puts an existing `NSView` into SwiftUI without owning it.
///
/// The view belongs to `GhosttySurfaceHost`, so this deliberately creates nothing and
/// tears nothing down: it is a window into a view someone else owns. A pane's surface,
/// of a terminal of this Mac or of another, lives only while the pane is shown, and
/// `TerminalPane` destroys it when the pane is hidden. `dismantleNSView` must not free
/// it: SwiftUI rebuilds containers for its own reasons while the pane is still shown,
/// and the surface has to survive that. The Task 1 spike proved a view
/// holding a live surface survives removal and re-addition, including into a
/// different `NSWindow`, with the shell still running and the scrollback intact.
struct SurfaceContainer: NSViewRepresentable {
    let surface: NSView

    func makeNSView(context: Context) -> SurfaceContainerView {
        let container = SurfaceContainerView()
        Self.attach(surface, to: container)
        return container
    }

    func updateNSView(_ container: SurfaceContainerView, context: Context) {
        // Only when the surface is not already where it belongs. SwiftUI calls
        // this for every unrelated redraw of the window, and re-parenting on each
        // one would take the first responder away from whatever the user is
        // typing into and make libghostty resend its metrics for nothing.
        guard surface.superview !== container else { return }
        Self.attach(surface, to: container)
    }

    /// Removes the surface from the container and frees NOTHING.
    ///
    /// The surface and its view outlive every container SwiftUI builds around them
    /// while the pane is shown. The surface's owner frees it: `TerminalPane`, when
    /// the pane is hidden.
    static func dismantleNSView(_ container: SurfaceContainerView, coordinator: ()) {
        container.subviews.forEach { $0.removeFromSuperview() }
    }

    static func attach(_ surface: NSView, to container: SurfaceContainerView) {
        container.hold(surface)
        focus(surface)
    }

    /// Makes the surface first responder, one main queue turn after it was
    /// attached.
    ///
    /// It has to be first responder or keys never reach the shell, and it does
    /// not become one by being added to a view. The hop is required rather than
    /// tidy: `makeNSView` runs before the container is in a window, so there is
    /// no window to make anything the first responder of yet, and doing it
    /// synchronously would silently do nothing on the very first attach.
    ///
    /// Only on an attach, never on every update, so this cannot steal the first
    /// responder from a rename dialog's text field while the user is typing in it.
    private static func focus(_ surface: NSView) {
        DispatchQueue.main.async {
            guard let window = surface.window, window.firstResponder !== surface else { return }
            window.makeFirstResponder(surface)
        }
    }
}

/// The pane's view around a surface: the surface pinned to its top left, either
/// filling it or at the size of an imposed grid.
///
/// The surface's top and leading edges are pinned to the container and it has a
/// width and a height constraint. With no imposed grid those equal the container's
/// own width and height, so the surface fills the pane exactly as four pinned edges
/// did, live resize included, with no lag and no frame of margin. With one they are
/// the constants `GridSizedSurface.imposedSize` gives. Switching between the two
/// swaps two constraints and nothing else: the surface is not re-parented, so it
/// keeps the first responder and libghostty sees one resize.
///
/// The container clips to its bounds, so a grid larger than the pane is cut off at
/// its right and bottom edges and never scrolls. Where an imposed grid leaves part
/// of the pane uncovered, and only there, it paints the terminal's background
/// colour (with the configured `background-opacity`), so a smaller grid sits in a
/// margin of that colour. Behind the surface it paints nothing, and with nothing
/// imposed it paints nothing at all: a translucent terminal blends over the window
/// exactly as it did before the container could size it.
final class SurfaceContainerView: NSView {
    /// The surface this container holds, if any.
    private(set) weak var surface: NSView?
    private var width: NSLayoutConstraint?
    private var height: NSLayoutConstraint?
    /// The size the current width and height constraints were built for: nil when
    /// they follow the container.
    private var appliedSize: CGSize?
    /// The pane size the surface was last told about.
    private var notifiedSize: CGSize?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Puts `surface` in this container, evicting any previous occupant, pinned top
    /// left and sized as it asks.
    func hold(_ surface: NSView) {
        // Any previous occupant first, so a container that is being handed a
        // different terminal does not end up holding two.
        subviews.forEach { $0.removeFromSuperview() }
        surface.removeFromSuperview()
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        self.surface = surface
        width = nil
        height = nil
        appliedSize = nil
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor)
        ])
        applySize(force: true)
        refreshMargin()
        notifiedSize = nil
        notifyPaneSize()
    }

    override func willRemoveSubview(_ subview: NSView) {
        super.willRemoveSubview(subview)
        guard subview === surface else { return }
        // The constraints against this container go with the view; the ones on the
        // view itself (an imposed width and height) are removed here, so a surface
        // shown in another container next arrives with none of this one's.
        if let width, let height, appliedSize != nil { NSLayoutConstraint.deactivate([width, height]) }
        surface = nil
        width = nil
        height = nil
        appliedSize = nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        notifyPaneSize()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        notifyPaneSize()
        needsDisplay = true
    }

    /// The colour of the margin and the parts of the pane it covers: the strip to the
    /// right of the surface and the strip below it, in this view's coordinates. Nil
    /// while nothing is imposed or the surface covers the whole pane.
    var margin: (color: NSColor, rects: [NSRect])? {
        guard appliedSize != nil, let surface, let sized = surface as? GridSizedSurface else { return nil }
        let frame = surface.frame
        var rects: [NSRect] = []
        if frame.maxX < bounds.maxX {
            rects.append(NSRect(x: frame.maxX, y: bounds.minY,
                                width: bounds.maxX - frame.maxX, height: bounds.height))
        }
        // Unflipped: below the surface is from the bottom up to its lower edge.
        if frame.minY > bounds.minY {
            rects.append(NSRect(x: bounds.minX, y: bounds.minY,
                                width: min(frame.maxX, bounds.maxX) - bounds.minX,
                                height: frame.minY - bounds.minY))
        }
        return rects.isEmpty ? nil : (sized.marginColor, rects)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let margin else { return }
        margin.color.setFill()
        margin.rects.forEach { $0.intersection(dirtyRect).fill(using: .copy) }
    }

    /// Tells the surface the pane's size changed: a window resize, the sidebar, full
    /// screen. Once per size, however many passes report it.
    private func notifyPaneSize() {
        guard let sized = surface as? GridSizedSurface, bounds.size != notifiedSize else { return }
        notifiedSize = bounds.size
        sized.paneSizeDidChange()
    }

    /// The surface's imposed size or margin colour changed. Applied at once rather
    /// than through `needsUpdateConstraints`: under SwiftUI's hosting view the
    /// update constraints pass did not reach this container (measured in
    /// `SurfaceContainerSizingTests`), while a constraint changed here is laid out in
    /// the next layout pass, before anything draws.
    func surfaceSizingDidChange() {
        applySize(force: false)
        refreshMargin()
    }

    /// Builds the surface's width and height constraints for what it asks now, or
    /// only moves their constants when it is still imposed and only the size moved.
    private func applySize(force: Bool) {
        guard let surface else { return }
        let wanted = (surface as? GridSizedSurface)?.imposedSize
        guard force || wanted != appliedSize else { return }
        if let wanted, appliedSize != nil, let width, let height {
            width.constant = wanted.width
            height.constant = wanted.height
            appliedSize = wanted
            return
        }
        if let width, let height { NSLayoutConstraint.deactivate([width, height]) }
        let next: [NSLayoutConstraint]
        if let wanted {
            next = [surface.widthAnchor.constraint(equalToConstant: wanted.width),
                    surface.heightAnchor.constraint(equalToConstant: wanted.height)]
        } else {
            next = [surface.widthAnchor.constraint(equalTo: widthAnchor),
                    surface.heightAnchor.constraint(equalTo: heightAnchor)]
        }
        NSLayoutConstraint.activate(next)
        width = next[0]
        height = next[1]
        appliedSize = wanted
    }

    /// The margin is drawn in `draw(_:)` from `margin`; this asks for that draw.
    private func refreshMargin() {
        needsDisplay = true
    }
}
