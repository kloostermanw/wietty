import Foundation
import WiettyShared

/// What the approval sheet shows: the workspace and the lines that wait for a yes.
struct ConfigApprovalContent: Equatable {
    let address: WorkspaceAddress
    /// The workspace's name.
    let name: String
    let lines: [String]
}

/// The approval of a workspace's `wietty.json` lines, for every section: read from
/// the section's state, answered with a request on its store.
///
/// Nothing here is remembered. Not now clears the window's ask and sends nothing, so
/// the card's marker stays and brings the sheet back.
@MainActor
enum ConfigApproval {
    /// What to ask, or nil when nothing is asked, the workspace left, or its entry has
    /// nothing pending. Read again on every change of the state, so the sheet follows
    /// the lines that still wait. A section with no `config` part (`config` nil) asks
    /// nothing.
    static func content(for asked: WorkspaceAddress?, workspaces: [Workspace],
                        config: [WorkspaceConfigState]?) -> ConfigApprovalContent? {
        guard let asked,
              let workspace = workspaces.first(where: { $0.id == asked.workspace }),
              let entry = config?.first(where: { $0.workspace == asked.workspace }),
              !entry.pending.isEmpty else { return nil }
        return ConfigApprovalContent(address: asked, name: workspace.name, lines: entry.pending)
    }

    /// What opens by itself after an add: the new workspace, when the answer says its
    /// file needs approval. Nothing else is asked unasked.
    static func askedAfterAdd(_ result: WorkspaceCreateResult?, in section: SectionSource) -> WorkspaceAddress? {
        guard let result, result.needsApproval else { return nil }
        return WorkspaceAddress(section: section, workspace: result.workspace)
    }

    /// `askedAfterAdd` for the add of one browser, counted only while that browser is
    /// still the one that is up: an add that finishes after its browser was cancelled
    /// (or after another was opened) asks nothing, so it cannot open the sheet later.
    static func askedAfterAdd(_ result: WorkspaceCreateResult?, in section: SectionSource,
                              by browser: ObjectIdentifier, current: ObjectIdentifier?) -> WorkspaceAddress? {
        guard browser == current else { return nil }
        return askedAfterAdd(result, in: section)
    }

    /// Whether `address` may be asked about now: only when there is something to ask,
    /// and then the address itself, so `approvalAsked` is never set while its content
    /// is nil. Used for a card's marker and for what is kept past the browser's
    /// dismissal, read from the state at that moment.
    static func asking(_ address: WorkspaceAddress?, workspaces: [Workspace],
                       config: [WorkspaceConfigState]?) -> WorkspaceAddress? {
        content(for: address, workspaces: workspaces, config: config) == nil ? nil : address
    }

    /// Allow: `config.approve` with exactly the lines `content` shows, as they were
    /// drawn, through the section's requests. True when the server agreed. The sheet is
    /// left as it is: the state says what still waits.
    @discardableResult
    static func allow(_ content: ConfigApprovalContent, on store: WorkspaceStore, requests: SectionRequests,
                      reports: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        await allow(content.lines, of: content.address.workspace, on: store, requests: requests, reports: reports)
    }

    /// `config.approve` with exactly `lines`, the ones drawn, through the section's
    /// requests: what the sheet's Allow and the Edit workspace page's send. True when the
    /// server agreed.
    @discardableResult
    static func allow(_ lines: [String], of workspace: UUID, on store: WorkspaceStore, requests: SectionRequests,
                      reports: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        await requests.perform(reports: reports) {
            try await store.approveConfig(of: workspace, commands: lines)
        }
    }

    /// What is asked after an ask that the window did not open itself (a card's marker,
    /// and the answer to this client's ⟳ or Enable config sync, which can come at any
    /// moment up to the request's timeout): `asking`, the address with something to ask or
    /// nil, is taken only when nothing is asked and no other sheet or alert of the window
    /// is up. Otherwise what is asked stays as it is, so an open sheet is never swapped
    /// to another workspace's lines or closed under the person, and no sheet is stacked
    /// over another. An ask that is dropped leaves the card's marker, which asks again.
    static func asked(after asking: WorkspaceAddress?, asked: WorkspaceAddress?, otherSheetUp: Bool) -> WorkspaceAddress? {
        guard asked == nil, !otherSheetUp else { return asked }
        return asking
    }

    /// Not now: asks no more, and sends nothing.
    static func notNow(_ asked: inout WorkspaceAddress?) {
        asked = nil
    }
}
