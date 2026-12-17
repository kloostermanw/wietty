import Foundation
import WiettyShared

/// One entry of a group picker: "All", then one per group. Values rather than
/// closures, so the picker's shape can be asserted without opening it. The app
/// menu's Group submenu (`GroupCommand`) and a section header's picker
/// (`SectionGroupPicker`) both map each onto the selection it stands for.
struct WorkspaceGroupMenuItem: Identifiable, Equatable {
    /// The group this entry selects, or nil for "All".
    let id: UUID?
    let title: String
    /// Whether this is the group the section is filtered to, drawn with a checkmark.
    let isSelected: Bool
}

/// A group picker's contents and the filter the selected group drives, both from a
/// store's `groups` part: the server's groups and its selection, shared by every
/// viewer of that Mac (D3).
enum WorkspaceGroupMenu {
    /// What the "show everything" entry is called.
    static let allTitle = "All"

    /// "All" first, then the groups in the server's order. Exactly one entry is
    /// selected: a group when its id is selected, "All" when nothing is.
    static func items(groups: [GroupItem], selected: UUID?) -> [WorkspaceGroupMenuItem] {
        var items = [WorkspaceGroupMenuItem(id: nil, title: allTitle, isSelected: selected == nil)]
        for group in groups {
            items.append(WorkspaceGroupMenuItem(id: group.id, title: group.name, isSelected: selected == group.id))
        }
        return items
    }

    /// The ids of the workspaces a selection shows: every one under "All" (nil),
    /// otherwise only the ones filed under that group. An unfiled workspace matches
    /// no group, so it appears only under "All".
    static func visibleIds(_ workspaces: [Workspace], selected: UUID?) -> Set<UUID> {
        guard let selected else { return Set(workspaces.map(\.id)) }
        return Set(workspaces.filter { $0.group == selected }.map(\.id))
    }
}
