import SwiftUI
import WiettyCore
import WiettyShared

/// The bar across the top of the window's right half, above the pane.
///
/// It says where what is in the pane comes from, and carries the buttons that act on
/// the pane rather than on a row: the gear, which is the only way into settings that
/// is inside the window. The app menu's item and ⌘, are the other two.
///
/// It sits in the window's top row, beside the traffic lights: the window has no
/// title bar of its own and its content runs up under where one would be, so this
/// bar and `SidebarTopBar` are that row. See `TitleBarRow.swift`.
///
/// Always present, including when nothing is selected. A bar that appeared and
/// disappeared would move the whole pane height with it, which is a jump for the
/// terminal underneath every time a selection is cleared.
struct NavBarView: View {
    /// `@Observable`, as its stores are, so the bar is drawn again when a remote
    /// workspace's name arrives or changes while one of its rows is on screen.
    let remoteWorkspaces: WorkspaceStoresController
    let selection: PaneSelection
    /// This Mac's section store, which names the workspace of a local row, log or
    /// page. Nil, or a store with no state, names none of them.
    var localWorkspaces: WorkspaceStore?
    let onOpenSettings: () -> Void

    /// The bar's own height, so an empty bar takes the same room as a full one.
    static let height: CGFloat = 28

    /// The bar's trailing buttons.
    ///
    /// A static function taking its actions rather than a computed property, for the
    /// same reason `ContentView.localSectionButtons` is one: which buttons the bar
    /// shows is then asserted in CI rather than only checkable by looking at the
    /// window.
    static func trailingButtons(openSettings: @escaping () -> Void)
        -> [SidebarSectionHeaderView.ButtonSpec] {
        [.init(system: "gearshape", help: "Settings", action: openSettings)]
    }

    private var title: String? {
        NavBarTitle.line(for: selection, local: localWorkspaces?.workspaces ?? [], remote: remoteOrigin,
                         workspace: workspaceOrigin)
    }

    /// The name of a page's workspace, from the store of the page's section. Nil while
    /// that store has no state or lacks the workspace.
    private func workspaceOrigin(_ page: WorkspaceAddress) -> PaneOrigin? {
        switch page.section {
        case .local:
            return localWorkspaces?.workspaces.first { $0.id == page.workspace }
                .map { PaneOrigin(workspace: $0.name) }
        case let .connection(id):
            guard let remoteStore = remoteWorkspaces.stores[id], let connection = remoteStore.connection,
                  let found = remoteStore.workspaces.first(where: { $0.id == page.workspace }) else { return nil }
            return PaneOrigin(workspace: found.name, connection: connection.name)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            if let title {
                Text(title)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    // Not a target, so a drag that starts on the title moves the
                    // window like one on the empty bar beside it.
                    .allowsHitTesting(false)
            }
            Spacer(minLength: 0)
            ForEach(Self.trailingButtons(openSettings: onOpenSettings)) { button in
                // Tinted while its panel is the thing in the pane. The sidebar marks
                // the row whose terminal is on screen with a background fill instead
                // (`SidebarRowBackground`); what is marked is the same idea, how it is
                // drawn is not, because a 28 point bar has no room for a fill that
                // would not read as a second selection.
                TitleBarButton(spec: button, highlighted: selection.showsSettings)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .background(WindowDragArea())
    }

    /// The connection's name and the workspace holding that row, from the live
    /// state. Nil while a connection has no state yet, and for a row that has left
    /// it, which is what leaves the bar empty rather than stale. A restart changes
    /// nothing here: the row keeps its id and its workspace.
    private func remoteOrigin(_ row: RowAddress) -> PaneOrigin? {
        guard let connectionId = row.connection,
              let remoteStore = remoteWorkspaces.stores[connectionId],
              let connection = remoteStore.connection,
              let found = SelectedRow.find(row.terminal, in: remoteStore.workspaces) else { return nil }
        return PaneOrigin(workspace: found.workspace.name, connection: connection.name)
    }
}
