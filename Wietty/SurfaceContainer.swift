import SwiftUI
import AppKit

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

/// Draws nothing for a time and then its content. What `TerminalPaneContent.ended` is
/// drawn with: nothing of the content exists until the time has passed, so a view
/// that goes before then was never seen and its default button never took a Return.
/// When and for which key is `HeldBackModel`'s; this view only starts the wait for
/// its key and ends it when it goes.
struct HeldBack<Content: View>: View {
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
