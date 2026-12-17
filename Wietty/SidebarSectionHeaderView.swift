import SwiftUI

struct SidebarSectionHeaderView: View {
    /// Nil leaves the group picker and the buttons alone in the row, with no chevron
    /// and nothing to click to collapse the section. The Local section asks for that
    /// to hold its group picker and the `+` when no connection gives it a title; with
    /// neither it draws no header at all (`WorkspaceSectionView`, `LocalSectionHeader`).
    let title: String?
    let collapsed: Bool
    let onToggle: () -> Void
    let buttons: [ButtonSpec]
    /// An action of the section is awaited: a small spinner after the title, where it
    /// is seen whichever of the section's cards is on screen.
    var busy = false
    /// The section's group picker, after the title, where the section's store
    /// manages. Nil for a Mac of 2.1.0, which has no groups to pick.
    var groupPicker: SectionGroupPicker? = nil

    /// One icon button in a header or in the bar above the pane.
    ///
    /// The id is the symbol name rather than a `UUID`, and that is load bearing: the
    /// arrays are built inside `body`, so a fresh `UUID` per pass gave `ForEach` a new
    /// identity on every redraw and the `Button` was torn down and rebuilt rather than
    /// updated. A redraw landing between mouse down and mouse up then drops the click,
    /// and the bar above the pane redraws on every selection change and on every git
    /// poll. A symbol name is unique within one row of buttons and stable across
    /// redraws. It cannot be `Equatable` instead, because of the closure.
    struct ButtonSpec: Identifiable {
        var id: String { system }
        let system: String; let help: String; let action: () -> Void
    }

    var body: some View {
        HStack(spacing: 8) {
            if let title {
                Button(action: onToggle) {
                    HStack(spacing: 6) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(title).font(.headline)
                    }
                }
                .buttonStyle(.plain)
            }
            if let groupPicker {
                groupPicker
            }
            if busy {
                ProgressView().controlSize(.small)
            }
            Spacer()
            ForEach(buttons) { b in
                Button(action: b.action) { Image(systemName: b.system).frame(width: 26, height: 26) }
                    .buttonStyle(.bordered).help(b.help).accessibilityLabel(b.help)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}
