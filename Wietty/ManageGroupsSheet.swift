import SwiftUI
import WiettyShared

/// One reorder of the groups: the group dragged, and the one it lands before, or nil
/// for the end. What `group.move` takes.
struct GroupMove: Equatable {
    let group: UUID
    let before: UUID?
}

/// The groups sheet's state for one section. Every change is one request on the
/// section's store, naming its group by id, and runs through the section's
/// `SectionRequests`, where a failure is kept with the server's words. Nothing is
/// drawn ahead of the answer: the `groups` part that follows draws the change.
///
/// Each change answers the task its request runs in, which only a test awaits, or
/// nil when it sent nothing.
@MainActor
@Observable
final class ManageGroupsModel {
    @ObservationIgnored let store: WorkspaceStore
    @ObservationIgnored let requests: SectionRequests
    /// Whether `store` is still the one the section draws. A failure of a request
    /// made on a store that was replaced since is not shown, as for
    /// `WorkspaceManagement.storeIsCurrent`.
    @ObservationIgnored var storeIsCurrent: @MainActor () -> Bool = { true }

    init(store: WorkspaceStore, requests: SectionRequests) {
        self.store = store
        self.requests = requests
    }

    /// The section's groups in the server's order. None for a store without a
    /// `groups` part, which offers no sheet.
    var groups: [GroupItem] { store.groups?.groups ?? [] }

    private func run(_ request: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        requests.run(reports: storeIsCurrent, request)
    }

    private static func named(_ typed: String) -> String? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Makes a group with the name typed, trimmed. A blank name sends nothing.
    @discardableResult
    func add(named typed: String) -> Task<Void, Never>? {
        guard let name = Self.named(typed) else { return nil }
        return run { [store] in _ = try await store.createGroup(named: name) }
    }

    /// Renames the group to the name typed, trimmed. A blank name sends nothing.
    @discardableResult
    func rename(_ group: UUID, to typed: String) -> Task<Void, Never>? {
        guard let name = Self.named(typed) else { return nil }
        return run { [store] in try await store.renameGroup(group, to: name) }
    }

    /// Deletes the group. The server unfiles its workspaces, and selects All when it
    /// was the selected group.
    @discardableResult
    func delete(_ group: UUID) -> Task<Void, Never> {
        run { [store] in try await store.deleteGroup(group) }
    }

    /// Moves the group in front of `before`, or to the end for nil.
    @discardableResult
    func move(_ group: UUID, before: UUID?) -> Task<Void, Never> {
        run { [store] in try await store.moveGroup(group, before: before) }
    }

    /// A drag of the list, as offsets into `groups`: one `group.move`, or nothing for
    /// a drop where the row already was.
    @discardableResult
    func move(fromOffsets offsets: IndexSet, toOffset: Int) -> Task<Void, Never>? {
        guard let move = Self.move(fromOffsets: offsets, toOffset: toOffset, in: groups.map(\.id)) else {
            return nil
        }
        return self.move(move.group, before: move.before)
    }

    /// The move a list's drag stands for, from the offsets `Array.move` takes: the
    /// dragged group lands in front of the one at `toOffset`, or at the end when
    /// `toOffset` is past the last. Nil for no move (the row dropped where it was) and
    /// for a drag of more than one row, which the sheet's list never makes.
    nonisolated static func move(fromOffsets offsets: IndexSet, toOffset: Int, in ids: [UUID]) -> GroupMove? {
        guard offsets.count == 1, let from = offsets.first, ids.indices.contains(from),
              toOffset >= 0, toOffset <= ids.count,
              toOffset != from, toOffset != from + 1 else { return nil }
        return GroupMove(group: ids[from], before: toOffset < ids.count ? ids[toOffset] : nil)
    }
}

/// Manage groups…, opened from a section header's group picker: the groups of that
/// section's Mac, to make, rename, delete and drag into order. Every change is one
/// request (`ManageGroupsModel`), and the list is the server's state, so a change
/// shows once it is answered, and a change another client makes shows too.
struct ManageGroupsSheet: View {
    let model: ManageGroupsModel
    /// The section's name, for the title: whose groups these are.
    let macName: String
    let onDone: () -> Void

    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Groups").font(.headline)
                Text(macName).font(.caption).foregroundStyle(.secondary)
            }
            if model.groups.isEmpty {
                Text("No groups yet. A group filters the section to the workspaces filed under it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
                    .multilineTextAlignment(.center)
            } else {
                List {
                    ForEach(model.groups) { group in
                        ManageGroupRow(group: group,
                                       onRename: { model.rename(group.id, to: $0) },
                                       onDelete: { model.delete(group.id) })
                    }
                    .onMove { model.move(fromOffsets: $0, toOffset: $1) }
                }
                .frame(minHeight: 160)
            }
            HStack {
                TextField("New group", text: $newName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let message = model.requests.message {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).font(.caption).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button { model.requests.dismiss() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .help("Dismiss")
                }
            }
            HStack {
                Text("Drag a group to reorder it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 360, idealWidth: 400, minHeight: 300)
    }

    private func add() {
        guard model.add(named: newName) != nil else { return }
        newName = ""
    }
}

/// One group in the sheet: its name with rename and delete buttons, or, while it is
/// renamed, a field. Saving sends the rename; the row shows the new name once the
/// server's state has it.
private struct ManageGroupRow: View {
    let group: GroupItem
    let onRename: (String) -> Void
    let onDelete: () -> Void

    @State private var editing = false
    @State private var name = ""

    var body: some View {
        HStack {
            if editing {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button("Cancel") { editing = false }
                Button("Save", action: save)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                Text(group.name)
                Spacer()
                Button {
                    name = group.name
                    editing = true
                } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless)
                    .help("Rename group")
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("Delete group")
            }
        }
    }

    private func save() {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        onRename(name)
        editing = false
    }
}
