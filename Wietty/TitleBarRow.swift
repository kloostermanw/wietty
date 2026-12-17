import SwiftUI
import AppKit

/// The sidebar's half of the window's top row, the one the traffic lights sit in.
///
/// The window has no title bar of its own (`.hiddenTitleBar`) and its content runs
/// up under where one would be, so this row and `NavBarView` share that strip: the
/// sidebar's buttons here, beside the traffic lights, and the pane's title and gear
/// across the right column. Drawn over the workspace list by `SidebarList`, so the
/// buttons stay put while the list scrolls under them.
///
/// The row is filled, because the list scrolls under it: with nothing drawn here its
/// rows showed through, under the traffic lights and the buttons (issue #143). The
/// fill is the sidebar's own colour when the user set one, and the window's
/// background otherwise, which is what shows behind a sidebar with no colour.
struct SidebarTopBar: View {
    let buttons: [SidebarSectionHeaderView.ButtonSpec]
    /// The sidebar's own background colour, nil when the user set none.
    var background: Color?

    var body: some View {
        HStack(spacing: 4) {
            // The traffic lights take the leading edge, so the buttons go trailing,
            // which is where they sat in the Local header before they moved here.
            Spacer(minLength: 0)
            ForEach(buttons) { TitleBarButton(spec: $0) }
        }
        .padding(.horizontal, 10)
        .frame(height: NavBarView.height)
        .frame(maxWidth: .infinity)
        .background(WindowDragArea())
        .background(background ?? Color(nsColor: .windowBackgroundColor))
    }
}

/// The sidebar's scrolling list with `SidebarTopBar` over its top.
///
/// The scroll view has no safe area inset, and must not get one. AppKit decides
/// whether the list scrolls from its height less the insets, and SwiftUI decides
/// what width to lay it out at from its height alone. With scroll bars that take
/// room (a mouse attached, or "Show scroll bars: Always"), a list taller than the
/// room between the insets by less than the insets got a scroll bar and was still
/// laid out at the full width, so the cards' right edge was under the scroll bar,
/// and it stayed there while the list grew (issue #146). So the bar is an overlay,
/// the list starts with an empty row of the bar's height, and the status bar is
/// stacked under the window's row (`StatusBarStack`) instead of being its bottom
/// inset. `contentMargins` gave the same fault as the inset. `TitleBarRowTests`
/// measures the list at heights around the one where it starts to scroll.
///
/// The bar is not a row stacked above the scroll view either. A SwiftUI
/// `ScrollView` reaches up to the window's top edge whatever is stacked above it,
/// and in a window whose content runs under the title bar AppKit lays a backdrop
/// over that strip for the scroll edge effect. A bar stacked above the scroll view
/// sat beneath both, and every click on its buttons went to the scroll view
/// instead. An overlay is drawn in front of the scroll view. `TitleBarRowTests`
/// clicks it.
struct SidebarList<Content: View>: View {
    let buttons: [SidebarSectionHeaderView.ButtonSpec]
    /// The sidebar's own background colour, which fills the bar (`SidebarTopBar`).
    var background: Color?
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                // The room the bar covers while the list is at its top.
                Color.clear.frame(height: NavBarView.height)
                content
            }
        }
        .overlay(alignment: .top) {
            SidebarTopBar(buttons: buttons, background: background)
        }
    }
}

/// The window's row with the status bar under it.
///
/// Stacked, not the row's bottom safe area inset: an inset reaches the sidebar's
/// scroll view, which then lays its list out under its own scroll bar (see
/// `SidebarList`).
struct StatusBarStack<Content: View, Bar: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder var statusBar: Bar

    var body: some View {
        VStack(spacing: 0) {
            content
            statusBar
        }
    }
}

/// One icon button in the window's top row, drawn the way the gear always was:
/// plain, secondary, in a 22 point target. A bordered button is taller than the
/// 28 point row, which is why the sidebar's buttons changed style when they moved.
struct TitleBarButton: View {
    let spec: SidebarSectionHeaderView.ButtonSpec
    /// Tinted while what the button opens is on screen. Only the gear uses it.
    var highlighted = false

    var body: some View {
        Button(action: spec.action) {
            Image(systemName: spec.system)
                .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
                // The glyph alone is a roughly 13 point target. The frame and the
                // shape give it the row's height to be clicked in rather than the
                // icon's outline.
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(spec.help)
        .accessibilityLabel(spec.help)
    }
}

/// The empty part of the top row, which moves the window the way a title bar does.
///
/// Needed because the content covers the title bar: what is under the pointer there
/// is this app's view, not AppKit's title bar, so nothing else would drag the window.
/// A double click does what the user set in System Settings › Desktop & Dock, the
/// same as double clicking a real title bar.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            guard event.clickCount == 2 else {
                window.performDrag(with: event)
                return
            }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
        }
    }
}
