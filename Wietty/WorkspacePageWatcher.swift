import SwiftUI
import WiettyShared

/// Tells the router which workspaces every section lists, so a workspace page whose
/// workspace left closes (`PaneRouter.workspacesChanged`).
///
/// The stores are read here, in this modifier's own body, and not in the window's:
/// `workspaces` changes on any git, status or row change of any Mac, and the window's body
/// must not run again for that (a card's open menu would close). Only this modifier
/// observes them, as `ConfigApprovalPresenter` does.
struct WorkspacePageWatcher: ViewModifier {
    let local: WorkspaceStore
    let remote: WorkspaceStoresController
    let router: PaneRouter

    /// The workspace ids every section lists now: this Mac's only while its store is
    /// connected (before that it lists nothing, which is not a removal), and each
    /// connected remote store's under its connection.
    static func listed(local: WorkspaceStore, remotes: [UUID: WorkspaceStore]) -> [SectionSource: [UUID]] {
        var listed: [SectionSource: [UUID]] = [:]
        if local.state == .connected { listed[.local] = local.workspaces.map(\.id) }
        for (id, store) in remotes where store.state == .connected {
            listed[.connection(id)] = store.workspaces.map(\.id)
        }
        return listed
    }

    func body(content: Content) -> some View {
        let listed = Self.listed(local: local, remotes: remote.stores)
        return content.onChange(of: listed) { _, now in router.workspacesChanged(to: now) }
    }
}
