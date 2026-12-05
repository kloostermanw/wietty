import SwiftUI
import WiettyShared

/// A line of test buttons with an `All` button pinned to the top right, drawn from
/// the tests of the section's `jobs` part, for this Mac and for another alike.
/// The per-test buttons flow (and wrap) on the left; each button's border color
/// reflects the last outcome (green passed, red failed, neutral for
/// never-run/stale) and shows a spinner while running. Clicking a button runs
/// that test; `All` runs every test (and never shows a spinner itself). Rendered
/// only when the workspace defines at least one test (the caller guards on
/// `!tests.isEmpty`). Every action is the section's request (`JobActions`).
struct TestProcessesLineView: View {
    let tests: [JobRow]
    /// A test's row as it is now, read in its button's leaf (`LiveJobLeaf`), so a
    /// test that changes state draws only its button. Nil draws the rows as handed.
    var live: ((JobRow) -> JobRow)? = nil
    /// The object the actions act on, compared by each button.
    var owner: ObjectIdentifier? = nil
    let onRun: (JobRow) -> Void
    let onRunAll: () -> Void
    /// Ends a running test (SIGKILL on the serving Mac).
    let onCancel: (JobRow) -> Void
    let onOpenLog: (JobRow) -> Void
    let onClearLog: (JobRow) -> Void
    /// Copies a test's `ManagedProcessID` so a prompt can point an agent at its output
    /// through the MCP tools. Nil offers no item: only this Mac's section has it.
    var onCopyId: ((JobRow) -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            TestFlowLayout(spacing: 6) {
                ForEach(tests) { test in
                    LiveJobLeaf(content: TestJobButton(row: test, owner: owner, onRun: onRun,
                                                       onCancel: onCancel, onOpenLog: onOpenLog,
                                                       onClearLog: onClearLog, onCopyId: onCopyId),
                                live: live)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            TestButton(
                label: "All",
                appearance: TestButtonAppearance(style: .neutral, running: false),
                action: onRunAll
            )
        }
    }
}

/// One test's button with its menu, drawn from the test's row. Compared on what it
/// draws, so its leaf builds it for every `jobs` part and it is drawn again only
/// when the test changed.
struct TestJobButton: LiveJobView {
    var row: JobRow
    let owner: ObjectIdentifier?
    let onRun: (JobRow) -> Void
    let onCancel: (JobRow) -> Void
    let onOpenLog: (JobRow) -> Void
    let onClearLog: (JobRow) -> Void
    let onCopyId: ((JobRow) -> Void)?

    nonisolated static func == (lhs: TestJobButton, rhs: TestJobButton) -> Bool {
        lhs.row.drawn == rhs.row.drawn && lhs.owner == rhs.owner
    }

    /// A click on a running test, or Run in its menu, sends nothing
    /// (`JobRow.whenStartable`).
    private func run() {
        row.whenStartable { onRun(row) }
    }

    var body: some View {
        TestButton(
            label: row.name,
            appearance: testButtonAppearance(for: row.state),
            action: run
        )
        .contextMenu {
            ForEach(Array(JobRowMenus.test(row, copiesId: onCopyId != nil).enumerated()),
                    id: \.offset) { _, item in
                menuItem(item)
            }
        }
    }

    @ViewBuilder private func menuItem(_ item: TestMenuItem) -> some View {
        switch item {
        case .run: Button("Run", action: run)
        case .cancel: Button("Cancel") { onCancel(row) }
        case .separator: Divider()
        case .openLog: Button("Open log") { onOpenLog(row) }
        case .clearLog: Button("Clear log") { onClearLog(row) }
        case .copyId:
            if let onCopyId { Button("Copy ID for agent") { onCopyId(row) } }
        }
    }
}

/// One test button: a rounded, bordered capsule whose border color comes from
/// the appearance style; a spinner overlays the label while running.
private struct TestButton: View {
    let label: String
    let appearance: TestButtonAppearance
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if appearance.running {
                    ProgressView().controlSize(.mini)
                }
                Text(label)
                    .font(.caption)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(borderColor, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    private var borderColor: Color {
        switch appearance.style {
        case .neutral: return .secondary.opacity(0.5)
        case .passed: return .green
        case .failed: return .red
        }
    }

    private var helpText: String {
        if appearance.running { return "Running…" }
        switch appearance.style {
        case .neutral: return "Not run"
        case .passed: return "Passed"
        case .failed: return "Failed"
        }
    }
}

/// A minimal flow layout: lays children left to right, wrapping to a new line
/// when the row width is exceeded. Keeps the button line from clipping when a
/// workspace defines many tests.
private struct TestFlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0, rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0, totalWidth: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if rowWidth + size.width > maxWidth, rowWidth > 0 {
                totalWidth = max(totalWidth, rowWidth - spacing)
                totalHeight += rowHeight + spacing
                rowWidth = 0; rowHeight = 0
            }
            rowWidth += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        totalWidth = max(totalWidth, rowWidth - spacing)
        totalHeight += rowHeight
        return CGSize(width: min(totalWidth, maxWidth), height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > bounds.minX + maxWidth, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
