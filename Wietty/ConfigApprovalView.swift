import SwiftUI
import WiettyShared

/// Asks whether the commands in a workspace's `wietty.json` may run.
///
/// The commands are shown in full and are the reason the sheet exists, so they get
/// the room: a scrolling monospaced list rather than a sentence summarising them.
/// A user who cannot read the line cannot answer the question.
///
/// Not now is the cancel action (Escape) and closing the sheet any other way is Not
/// now. Allow is deliberately not the default button: the sheet opens by itself right
/// after an Add, often made with Return, so Return must not approve lines nobody read.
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

            ConfigApprovalLines(lines: lines)

            Text("Nothing from the file is applied until you allow it. Not now leaves the workspace as it is, and the marker on its card brings this back.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Not now", role: .cancel, action: onNotNow)
                    .keyboardShortcut(.cancelAction)
                Button("Allow", action: onAllow)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

/// The lines that wait for approval, in full: a scrolling monospaced list that stops
/// growing at 200 points. Drawn by the sheet and by the Edit workspace page, so both show
/// the question the same way.
struct ConfigApprovalLines: View {
    let lines: [String]

    var body: some View {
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

/// Presents the approval sheet for `asked` and keeps `asked` honest. The store is read
/// here, in this modifier's own body, and not in the window's, so the window is not
/// redrawn by a section's state changes (and only reads anything while `asked` is set).
struct ConfigApprovalPresenter: ViewModifier {
    @Binding var asked: WorkspaceAddress?
    /// The section's management (store, requests, whether the store is current), or nil
    /// for a section that is gone.
    let management: (SectionSource) -> WorkspaceManagement?

    private var content: ConfigApprovalContent? {
        guard let asked, let store = management(asked.section)?.store else { return nil }
        return ConfigApproval.content(for: asked, workspaces: store.workspaces, config: store.config)
    }

    func body(content shown: Content) -> some View {
        let current = content
        return shown
            // A sheet rather than an alert: the commands are the whole question, an alert
            // gives a list of shell lines no room. Closing it any way but Allow is Not now.
            .sheet(isPresented: Binding(
                get: { current != nil },
                set: { if !$0 { asked = nil } }
            )) {
                if let address = asked, let management = management(address.section) {
                    ConfigApprovalSheet(address: address, store: management.store,
                                        requests: management.requests, reports: management.storeIsCurrent,
                                        onNotNow: { ConfigApproval.notNow(&asked) })
                }
            }
            // The lines were approved by anyone, the workspace left, or the connection went.
            .onChange(of: current, initial: true) { _, now in
                if now == nil { asked = nil }
            }
            // And an ask set while there is no content already: `current` stays nil then
            // and says nothing, so the ask would wait and open the sheet by itself later.
            .onChange(of: asked) {
                if self.content == nil { asked = nil }
            }
    }
}
