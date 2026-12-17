import SwiftUI
import WiettyShared

/// One folder of a listing as the sheet draws it.
struct DirectoryRow: Identifiable, Equatable {
    let name: String
    /// The folder holds a `.git` entry.
    let git: Bool
    /// The folder holds a `wietty.json`.
    let config: Bool
    /// The folder is already a workspace: drawn greyed, and not selectable.
    let isWorkspace: Bool

    var id: String { name }
    var isSelectable: Bool { !isWorkspace }
}

/// The sheet that adds a workspace to a section by browsing the folders of the Mac
/// that serves it, over the channel (`fs.list`), for this Mac as for another. It
/// replaces the system's open panel, which could only show this Mac's own folders.
///
/// The state is the package's `DirectoryBrowserModel`: a path field (Return goes
/// there), Up, a Show hidden switch, the folders with a mark for git and for
/// `wietty.json`, and Add, which sends `workspace.create`. A failure stays in the
/// sheet with the server's words.
struct DirectoryBrowserView: View {
    @Bindable var model: DirectoryBrowserModel
    /// The section's name, for the title.
    let macName: String
    /// Closes the sheet: Cancel, or Add once it succeeded.
    let onClose: () -> Void
    /// Told the server's answer when Add succeeded, just before the sheet closes: the
    /// window opens the approval sheet from it (`needsApproval`).
    var onAdded: (WorkspaceCreateResult) -> Void = { _ in }
    /// Whether this browser is still the one that is presented. An Add whose answer comes
    /// after the user cancelled, or opened another browser, closes and asks nothing.
    var isCurrent: () -> Bool = { true }

    /// The folders of a listing, in the server's order.
    static func rows(of listing: DirectoryListing?) -> [DirectoryRow] {
        (listing?.entries ?? []).map {
            DirectoryRow(name: $0.name, git: $0.git, config: $0.config, isWorkspace: $0.workspace != nil)
        }
    }

    /// Adds the target. The server's answer when the workspace was made, so the sheet
    /// closes; nil leaves the sheet up with the model's `error`.
    static func submit(_ model: DirectoryBrowserModel) async -> WorkspaceCreateResult? {
        guard await model.add() != nil else { return nil }
        return model.lastAdded
    }

    /// What an Add's answer does: tell `onAdded` and close, but only for the browser that
    /// is still presented, so a late answer cannot close the next browser.
    static func finishAdd(_ result: WorkspaceCreateResult?, isCurrent: Bool,
                          onAdded: (WorkspaceCreateResult) -> Void, onClose: () -> Void) {
        guard let result, isCurrent else { return }
        onAdded(result)
        onClose()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add workspace on \(macName)").font(.headline)
            HStack(spacing: 6) {
                Button { Task { await model.up() } } label: { Image(systemName: "arrow.up") }
                    .disabled(model.listing?.parent == nil || model.loading)
                    .help("Up").accessibilityLabel("Up")
                TextField("Path", text: $model.typedPath)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await model.goToTyped() } }
            }
            List(selection: $model.selection) {
                ForEach(Self.rows(of: model.listing)) { row in
                    rowView(row)
                        .tag(row.name)
                        .selectionDisabled(!row.isSelectable)
                }
            }
            .frame(minHeight: 240)
            .overlay {
                if model.loading && model.listing == nil { ProgressView().controlSize(.small) }
            }
            Toggle("Show hidden folders", isOn: $model.showsHidden)
            if model.listing?.truncated == true {
                Text("Only the first folders are listed. Type a path to go further.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Button("Add") {
                    Task {
                        let result = await Self.submit(model)
                        Self.finishAdd(result, isCurrent: isCurrent(), onAdded: onAdded, onClose: onClose)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canAdd)
            }
        }
        .padding(16)
        .frame(width: 480)
        .task { await model.start() }
    }

    private func rowView(_ row: DirectoryRow) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
            Text(row.name)
            Spacer()
            if row.git {
                Image(systemName: "arrow.triangle.branch").help("Git repository")
            }
            if row.config {
                Image(systemName: "doc.badge.gearshape").help("Has a wietty.json")
            }
            if row.isWorkspace {
                Text("workspace").font(.caption)
            }
        }
        .foregroundStyle(row.isWorkspace ? .tertiary : .primary)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard let entry = model.listing?.entries.first(where: { $0.name == row.name }) else { return }
            Task { await model.enter(entry) }
        }
    }
}

/// The browser sheet that is up: the model of the section that opened it, and that
/// section's name for the title.
struct DirectoryBrowserPresentation: Identifiable {
    let model: DirectoryBrowserModel
    let macName: String
    /// The section that opened it: where a workspace it adds is asked about.
    let section: SectionSource
    var id: ObjectIdentifier { ObjectIdentifier(model) }
}
