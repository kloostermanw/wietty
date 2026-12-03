import Foundation

/// One group a workspace can be filed under: "Work", "Private", whatever the user
/// typed. Selecting a group (`group.select` on the control channel, from a section
/// header's picker or the app menu) filters every client's section of this Mac to the
/// workspaces assigned to it; a workspace with no group shows only under "All".
///
/// A value type carrying the name and a stable id, like `AgentDefinition`. Identity
/// is the id rather than the name so a rename keeps every assignment: a workspace
/// remembers the group's id (`Project.groupId`), and the active-group selection
/// (`ProjectStore.selectedGroupId`, the `selected-group` line, the store's since the
/// control channel can change it) is that id too. Groups persist as
/// `group.<i>.*` lines in `~/.config/wietty/config`, a machine-local list the way
/// the agents are, and never travel into a workspace's `wietty.json`.
package struct WorkspaceGroup: Identifiable, Equatable {
    package let id: UUID
    package var name: String

    package init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }

    /// A group with no name has nothing to label the menu item or the picker row, so
    /// it cannot be saved. The same gate `AgentDefinition.isValid` is.
    package var isValid: Bool { !name.trimmed.isEmpty }

    /// The name as the menu and the picker show it, trimmed because it is typed into
    /// a text field.
    package var displayName: String { name.trimmed }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
