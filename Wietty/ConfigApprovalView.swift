import SwiftUI
import WiettyShared

/// Asks whether the commands in a workspace's `wietty.json` may run.
///
/// The commands are shown in full and are the reason the sheet exists, so they get
/// the room: a scrolling monospaced list rather than a sentence summarising them.
/// A user who cannot read the line cannot answer the question.
///
/// Not now is the default and the way out: closing the sheet any other way is Not
/// now, so there is no way to dismiss it into allowing the file by accident.
struct ConfigApprovalView: View {
    let name: String
    let lines: [String]
    let onAllow: () -> Void
    let onNotNow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run commands from \(name)?")
                .font(.headline)
            Text("This folder's wietty.json asks to run the lines below. They run in the folder, as you, and some can start without being clicked. Allow them only if you trust this folder.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
            }
            .frame(minHeight: 80, maxHeight: 200)
            .background(.quinary, in: RoundedRectangle(cornerRadius: 6))

            Text("Nothing from the file is applied until you allow it. Not now leaves the workspace as it is, and the marker on its card brings this back.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Not now", role: .cancel, action: onNotNow)
                    .keyboardShortcut(.cancelAction)
                Button("Allow", action: onAllow)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

/// The sheet's content: reads the section's store in its own body, so the lines follow
/// what still waits while the sheet is open. Allow sends what is drawn at that moment.
struct ConfigApprovalSheet: View {
    let address: WorkspaceAddress
    let store: WorkspaceStore
    let requests: SectionRequests
    let reports: @MainActor () -> Bool
    let onNotNow: () -> Void

    var body: some View {
        // Nil only for the moment before the window closes the sheet.
        if let content = ConfigApproval.content(for: address, workspaces: store.workspaces,
                                                config: store.config) {
            ConfigApprovalView(
                name: content.name, lines: content.lines,
                onAllow: {
                    Task { await ConfigApproval.allow(content, on: store, requests: requests, reports: reports) }
                },
                onNotNow: onNotNow)
        }
    }
}
