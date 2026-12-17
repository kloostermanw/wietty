import SwiftUI
import WiettyShared

/// A read-only, auto-scrolling view of one job's log, for the pane, drawn from the
/// feed the pane holds (`LogPaneModel`).
///
/// The log is the serving Mac's: this Mac's for a job of this Mac, through its own
/// control channel. The view reads no supervisor; a job that is stopped, restarted or
/// removed from the config while its log is on screen is told by the feed, and a job
/// the serving Mac no longer has is the feed's `gone`.
struct ProcessLogView: View {
    /// Nil while the pane has made none yet, and for a section with no store.
    let feed: LogFeed?

    var body: some View {
        Group {
            if let feed {
                content(of: feed)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        // The pane's own minimums, for the reason `TerminalPaneView` gives: a
        // view that asks only for its content leaves the split as tall as its
        // content, at the bottom of the window.
        .frame(minWidth: SidebarWidth.paneMinimum,
               minHeight: SidebarWidth.paneMinimumHeight,
               maxHeight: .infinity)
    }

    @ViewBuilder
    private func content(of feed: LogFeed) -> some View {
        if feed.gone {
            // Reachable while the log is on screen: removing the workspace, or an
            // edited config that no longer declares this job, takes it away
            // underneath it. The lines it held are not drawn: the job is no more.
            ContentUnavailableView("Process not found", systemImage: "bolt.slash")
        } else if let error = feed.error {
            // The serving Mac's own words, for a subscription it refused (the ninth
            // of one connection).
            ContentUnavailableView(error, systemImage: "exclamationmark.triangle")
        } else if feed.loading && feed.lines.isEmpty {
            ProgressView().controlSize(.small)
        } else {
            lines(of: feed)
        }
    }

    private func lines(of feed: LogFeed) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // One `Text` per line inside a `LazyVStack`, rather than a single
                // `Text` of the whole joined log. A lone selectable `Text` lays out in
                // O(content size) synchronously on the main thread, so a large log (or
                // one runaway line) froze the app; the lazy stack only lays out the
                // rows on screen. The cost is that selection no longer spans lines, it
                // is per row.
                //
                // Rows are keyed by the line's number, which a line keeps for the life
                // of the job on the serving Mac and which goes on counting across a
                // clear, not by array index. When the log reaches its line cap and
                // trims the oldest lines, an index-based id would shift under every
                // surviving row, so SwiftUI would re-diff and re-lay out the whole list
                // on each append (the hang in issue #65).
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(feed.lines) { line in
                        // A blank line renders as a space so it keeps a row's height
                        // instead of collapsing to nothing.
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
                Color.clear.frame(height: 1).id("bottom")
            }
            // Keyed on the number after the last line, not on the count of lines.
            // Once the log reaches its cap, each append adds one line and trims one,
            // so the count holds steady and an `onChange` on it would stop firing
            // exactly when a job is streaming hard. The last number keeps climbing,
            // so the view follows the tail past the cap.
            .onChange(of: feed.lines.last?.id) {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }
}
