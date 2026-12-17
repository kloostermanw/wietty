import Testing
import AppKit
import SwiftUI
@testable import Wietty

/// The window's top row holds buttons in the strip AppKit keeps for a title bar.
/// Whether a click there reaches a button is decided by AppKit (the scroll view's
/// own views and the title bar's), not by the order the SwiftUI views are declared,
/// so it is asserted by clicking a real window shaped like the app's.
@MainActor
@Suite struct TitleBarRowTests {
    final class Flag { var fired = false }

    /// A window the way `.hiddenTitleBar` builds one, holding content that runs up
    /// under the title bar the way `ContentView` does.
    private func window<V: View>(_ view: V, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable,
                                          .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.ignoresSafeArea(.container, edges: .top))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func click(_ window: NSWindow, at point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 1, pressure: 1)!
            window.sendEvent(event)
        }
    }

    /// The regression: stacked above the workspace list, the buttons were covered by
    /// the scroll view, which reaches up into the title bar strip, and no click got
    /// through. The trailing button sits in the last 22 points before the 10 point
    /// inset, in the top 28 points of the window.
    @Test func aSidebarButtonOverTheWorkspaceListTakesTheClick() {
        let flag = Flag()
        let buttons = [SidebarSectionHeaderView.ButtonSpec(system: "plus", help: "Add",
                                                           action: { flag.fired = true })]
        let size = NSSize(width: 320, height: 200)
        let sidebar = SidebarList(buttons: buttons) { ForEach(0..<40) { Text("row \($0)") } }
        let window = window(sidebar, size: size)
        window.orderFront(nil)
        defer { window.close() }
        click(window, at: NSPoint(x: size.width - 10 - 11, y: size.height - NavBarView.height / 2))
        #expect(flag.fired)
    }

    /// Finds the AppKit scroll view SwiftUI made for the list.
    private func scrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let found = view as? NSScrollView { return found }
        for child in view.subviews {
            if let found = scrollView(in: child) { return found }
        }
        return nil
    }

    /// The colour of the frontmost opaque layer at a point of the window's content,
    /// in points from its top left corner, or nil where no layer has an opaque fill.
    ///
    /// Read from the layer tree in the order it is painted, because a window of the
    /// test host cannot be captured: `cacheDisplay` and `CALayer.render(in:)` both
    /// come back empty for SwiftUI's layers.
    private func frontmostFill(in window: NSWindow, at point: CGPoint) -> [CGFloat]? {
        guard let root = window.contentView?.layer else { return nil }
        var found: [CGFloat]?
        func walk(_ layer: CALayer) {
            guard !layer.isHidden, layer.opacity > 0 else { return }
            if layer.contains(root.convert(point, to: layer)),
               let fill = layer.backgroundColor?.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                           intent: .defaultIntent, options: nil),
               fill.alpha > 0.99, let parts = fill.components {
                found = parts
            }
            for child in layer.sublayers ?? [] { walk(child) }
        }
        walk(root)
        return found
    }

    private func isRed(_ fill: [CGFloat]?) -> Bool {
        guard let fill, fill.count >= 3 else { return false }
        return fill[0] > 0.7 && fill[1] < 0.4 && fill[2] < 0.4
    }

    /// A list of nothing but red, under the top bar, scrolled down by 100 points.
    private func scrolledRedList(background: Color? = nil) -> NSWindow? {
        let size = NSSize(width: 320, height: 200)
        let list = SidebarList(buttons: [], background: background) {
            ForEach(0..<40) { _ in Color.red.frame(height: 30) }
        }
        let window = window(list, size: size)
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        guard let scroll = scrollView(in: window.contentView) else { return nil }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 100))
        scroll.reflectScrolledClipView(scroll.contentView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        return window
    }

    /// Issue #143: the list scrolls under the top bar, and with nothing drawn in the
    /// bar its rows showed through, under the traffic lights and the buttons.
    @Test func theScrolledListDoesNotShowThroughTheTopBar() throws {
        let window = try #require(scrolledRedList())
        defer { window.close() }
        // The list is drawn at all, so an empty strip is not an empty capture.
        // The list is there and scrolled, so a strip without red is not an empty list.
        #expect(isRed(frontmostFill(in: window, at: CGPoint(x: 150, y: 100))))
        let strip = frontmostFill(in: window, at: CGPoint(x: 150, y: NavBarView.height / 2))
        #expect(strip != nil)
        #expect(!isRed(strip))
    }

    /// With a sidebar colour of the user's own the bar is filled with that colour,
    /// so it stays one surface with the list below it.
    @Test func theTopBarIsFilledWithTheSidebarsOwnColour() throws {
        let window = try #require(scrolledRedList(background: Color(red: 0, green: 0, blue: 1)))
        defer { window.close() }
        let strip = try #require(frontmostFill(in: window, at: CGPoint(x: 150, y: NavBarView.height / 2)))
        #expect(strip[0] < 0.1 && strip[1] < 0.1 && strip[2] > 0.9)
    }

    // MARK: - The scroll bar and the list's width (issue #146)

    /// One row of a height the test sets, which reports the width it was given.
    @Observable final class Row {
        var height: CGFloat
        var width: CGFloat = 0
        init(height: CGFloat) { self.height = height }
    }

    private struct RowView: View {
        let row: Row
        var body: some View {
            Color.red.frame(height: row.height)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { row.width = $0 }
        }
    }

    private static let listSize = NSSize(width: 320, height: 400)
    /// Heights around the one at which the list starts to scroll, whatever insets the
    /// list has: well under, a few points either side of each bar's height, well over.
    private static let heights: [CGFloat] = [100, 300, 330, 340, 350, 365, 380, 395, 410, 600]
    /// The same, in an order that crosses the edge in both directions.
    private static let liveHeights: [CGFloat] = [100, 350, 365, 380, 395, 410, 600, 380, 100, 600,
                                                 340, 100, 365, 410, 380]

    private struct Measured { var rowWidth: CGFloat; var visibleWidth: CGFloat; var scrollBarShown: Bool }

    /// A window on `view` whose scroll view has scroll bars that take room, as they
    /// do with a mouse attached or "Show scroll bars: Always".
    private func windowWithLegacyScrollBars<V: View>(_ view: V) throws -> (NSWindow, NSScrollView) {
        let window = window(view, size: Self.listSize)
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let scroll = try #require(scrollView(in: window.contentView))
        scroll.scrollerStyle = .legacy
        return (window, scroll)
    }

    private func measure(_ row: Row, in scroll: NSScrollView) -> Measured {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        return Measured(rowWidth: row.width, visibleWidth: scroll.contentView.bounds.width,
                        scrollBarShown: scroll.verticalScroller?.isHidden == false)
    }

    /// Lays `content(row)` out at every height, in a window of its own each time and
    /// then in one window whose row changes height, and expects the row never to be
    /// wider than what the scroll view shows beside its scroll bar.
    private func expectTheRowBesideTheScrollBar<V: View>(_ content: (Row) -> V) throws {
        var shown = 0, hidden = 0
        func check(_ measured: Measured, _ label: String, _ height: CGFloat) {
            #expect(measured.rowWidth > 0)
            #expect(measured.rowWidth <= measured.visibleWidth,
                    "\(label) height \(height): the row is \(measured.rowWidth) wide in \(measured.visibleWidth)")
            if measured.scrollBarShown { shown += 1 } else { hidden += 1 }
        }
        for height in Self.heights {
            let row = Row(height: height)
            let (window, scroll) = try windowWithLegacyScrollBars(content(row))
            defer { window.close() }
            check(measure(row, in: scroll), "fresh", height)
        }
        let row = Row(height: 100)
        let (window, scroll) = try windowWithLegacyScrollBars(content(row))
        defer { window.close() }
        for height in Self.liveHeights {
            row.height = height
            check(measure(row, in: scroll), "live", height)
        }
        // Both states were seen, so a scroll bar that never came proves nothing.
        #expect(shown > 0)
        #expect(hidden > 0)
    }

    /// Issue #146: as the list's top safe area inset, the top bar made AppKit show the
    /// scroll bar for a list that SwiftUI still laid out at the full width, whenever
    /// the list was taller than the room under the bar by less than the bar's height.
    /// The cards' right edge was then under the scroll bar.
    @Test func theListIsNeverWiderThanTheRoomBesideItsScrollBar() throws {
        try expectTheRowBesideTheScrollBar { row in
            SidebarList(buttons: []) { RowView(row: row) }
        }
    }

    /// The same for the status bar: as the window's bottom safe area inset it reached
    /// the list too, and widened the range of heights at which the list overlapped.
    @Test func theListBesideItsScrollBarOverTheStatusBar() throws {
        try expectTheRowBesideTheScrollBar { row in
            StatusBarStack {
                GeometryReader { _ in
                    HStack(spacing: 0) {
                        SidebarList(buttons: []) { RowView(row: row) }.frame(width: 240)
                        Color.blue
                    }
                }
            } statusBar: {
                Color.green.frame(height: 24)
            }
        }
    }
}
