import SwiftUI
import WiettyCore
import WiettyShared

/// A view of one job's row that a `LiveJobLeaf` hands the row as it is now, and that
/// compares what it draws, so the leaf can read the store on every `jobs` part and
/// this view (and its open context menu) is drawn again only when its row changed.
///
/// The rule for every conformer: `==` ignores the view's closures, which is safe only
/// while each closure captures nothing but what is fixed per store, workspace and job
/// name (`ProcessRowView.==`, `TestJobButton.==`). A closure that captured anything
/// else would go stale unseen.
protocol LiveJobView: View, Equatable {
    var row: JobRow { get set }
}

/// The leaf that reads one process's or test's live row, and hosts nothing that a
/// redraw could close. The store resends the `jobs` part whenever any log moves, so
/// this body runs often; the view it builds is compared (`.equatable()`) and is drawn
/// again only for a change it draws. The counterpart of `TerminalRowContent` for a
/// job, issue #60.
struct LiveJobLeaf<Content: LiveJobView>: View {
    let content: Content
    /// Nil draws the row as the card handed it.
    let live: ((JobRow) -> JobRow)?

    var body: some View {
        var shown = content
        if let live { shown.row = live(content.row) }
        return shown.equatable()
    }
}

/// One managed process of a workspace, drawn from its row in the section's `jobs`
/// part, for this Mac and for another alike. Every action is the section's request
/// (`JobActions`), handed in as a closure.
///
/// Compared on what it draws (the row without where its log ends, the mark and the
/// object the actions act on), so a `LiveJobLeaf` builds it again for every `jobs`
/// part and it is drawn again only when it changed.
struct ProcessRowView: LiveJobView {
    var row: JobRow
    /// The object its actions act on (`WorkspaceCardView.owner`). Compared: a view
    /// that compares equal keeps the closures it has.
    var owner: ObjectIdentifier? = nil
    /// Whether this row's log is the one the pane is showing. A process row has no
    /// activate action, so this is the only thing that says a log came from here.
    var isSelected: Bool = false
    let onStart: () -> Void
    let onStop: () -> Void
    let onRestart: () -> Void
    let onKill: () -> Void
    let onOpenLog: () -> Void
    /// Empties this process's log on the serving Mac. Defaulted so a caller that
    /// never wires it (a preview, a render test) can leave it out.
    var onClearLog: () -> Void = {}
    /// Copies this process's `ManagedProcessID` so a prompt can point an agent at its
    /// output through the MCP tools. Nil offers no item: only this Mac's section has
    /// it, since the handle means something only to the serving Mac's MCP.
    var onCopyId: (() -> Void)?

    @State private var isHovered = false

    nonisolated static func == (lhs: ProcessRowView, rhs: ProcessRowView) -> Bool {
        lhs.row.drawn == rhs.row.drawn && lhs.isSelected == rhs.isSelected && lhs.owner == rhs.owner
    }

    /// Start sends nothing for a row that runs (`JobRow.whenStartable`).
    private func start() {
        row.whenStartable(onStart)
    }

    var body: some View {
        HStack(spacing: 6) {
            dotView
            Text(row.name)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            if row.isOrphaned {
                Text("(orphan)").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if isHovered {
                actionButtons
            }
        }
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .background(highlight)
        .onHover { isHovered = $0 }
        .help(helpText)
        .contextMenu {
            ForEach(Array(JobRowMenus.process(row, copiesId: onCopyId != nil).enumerated()),
                    id: \.offset) { _, item in
                menuItem(item)
            }
        }
    }

    @ViewBuilder private func menuItem(_ item: ProcessRowMenuItem) -> some View {
        switch item {
        case .start: Button("Start", action: start)
        case .stop: Button("Stop", action: onStop)
        case .restart: Button("Restart", action: onRestart)
        case .kill: Button("Kill", action: onKill)
        case .separator: Divider()
        case .openLog: Button("Open log", action: onOpenLog)
        case .clearLog: Button("Clear log", action: onClearLog)
        case .copyId:
            if let onCopyId { Button("Copy ID for agent", action: onCopyId) }
        }
    }

    // Not running shows a single play button; running shows stop + restart (stop
    // alone for an orphan, which the serving Mac will not restart). A process row
    // always offers the log button.
    @ViewBuilder private var actionButtons: some View {
        HStack(spacing: 8) {
            ForEach(JobRowMenus.processButtons(row), id: \.self) { button in
                switch button {
                case .stop: RowActionButton(systemName: "stop.fill", help: "Stop", action: onStop)
                case .restart:
                    RowActionButton(systemName: "arrow.clockwise", help: "Restart", action: onRestart)
                case .start: RowActionButton(systemName: "play.fill", help: "Start", action: start)
                case .openLog:
                    RowActionButton(systemName: "doc.plaintext", help: "Open log", action: onOpenLog)
                }
            }
        }
    }

    /// Selected wins over hovered, and which is which is `SidebarRowBackground`'s
    /// to say rather than this view's. The same fill a terminal row uses, because a
    /// marked row means the same thing in both: this is what the pane is showing.
    @ViewBuilder private var highlight: some View {
        if let fill = SidebarRowBackground.resolve(isSelected: isSelected,
                                                  isHovered: isHovered).fill {
            RoundedRectangle(cornerRadius: SidebarRowBackground.cornerRadius)
                .fill(fill)
        }
    }

    private var dotView: some View {
        Image(systemName: row.dot.fill == .filled ? "circle.fill" : "circle")
            .font(.system(size: 9))
            .foregroundStyle(color)
            // A fixed slot the width of the header chevron, so the dot sits in the
            // same left gutter and the process name lines up with the project name.
            .frame(width: 12, alignment: .center)
    }

    private var color: Color {
        switch row.dot.color {
        case .green: return .green
        case .red: return .red
        case .gray: return .secondary
        }
    }

    private var helpText: String {
        switch row.state {
        case .idle: return "Not running"
        case .starting: return "Starting…"
        case .running: return "Running"
        case .finished: return "Finished (exit 0)"
        case .failed: return row.failureText ?? "Failed"
        case .stopping: return "Stopping…"
        case .orphaned: return "Running, but removed from wietty.json"
        }
    }
}
