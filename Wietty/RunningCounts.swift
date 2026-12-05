import Foundation
import WiettyShared

/// How much is running across every workspace of this Mac, by kind: terminals, agents,
/// and the managed processes and tests that workspaces declare in `wietty.json`. Shown
/// by `StatusBarView`.
struct RunningProcessCounts: Equatable, Sendable {
    var terminals: Int
    var agents: Int
    var processes: Int
    var tests: Int

    var total: Int { terminals + agents + processes + tests }

    /// The status bar's text.
    var summary: String { "\(total) running" }

    /// The status bar's tooltip, which tells the kinds apart.
    var detail: String {
        "\(Self.plural(terminals, "terminal", "terminals")), "
            + "\(Self.plural(agents, "agent", "agents")), "
            + "\(Self.plural(processes, "process", "processes")) and "
            + "\(Self.plural(tests, "test", "tests")) running"
    }

    private static func plural(_ count: Int, _ one: String, _ many: String) -> String {
        "\(count) \(count == 1 ? one : many)"
    }
}

extension RunningProcessCounts {
    /// This Mac's count, from its own store's channel state.
    ///
    /// Terminals and agents are the rows the channel says are `running`, the rule that
    /// tints a row's glyph green in the sidebar (an agent only while it is the foreground
    /// job), split by the row's `kind` (`terminal` or `claude`). Processes and tests are
    /// the `jobs` rows that are `isRunning`: starting and stopping count, and so does an
    /// orphan that is still alive. Checks are not counted. A store with no `jobs` part
    /// passes `[]` and counts no processes or tests.
    static func make(workspaces: [Workspace], jobs: [JobWorkspace]) -> RunningProcessCounts {
        var counts = RunningProcessCounts(terminals: 0, agents: 0, processes: 0, tests: 0)
        for row in workspaces.flatMap(\.terminals) where row.running {
            if row.kind == RowKind.claude {
                counts.agents += 1
            } else {
                counts.terminals += 1
            }
        }
        for entry in jobs {
            counts.processes += entry.processes.filter(\.isRunning).count
            counts.tests += entry.tests.filter(\.isRunning).count
        }
        return counts
    }
}
