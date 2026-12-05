# ProcessRowView

ASCII reference layout for `ProcessRowView`, a single row inside a workspace
card's Processes group, kept in sync with the SwiftUI view so the intended
structure stays readable without running the app.

## Row

A row is one entry of the processes of its workspace in the section's `jobs`
part (a `JobRow`), drawn the same in this Mac's section and in a section of
another Mac. A section whose store has no `jobs` part (a Mac of 2.2.0) draws no
process rows. A row is a status dot plus the process name. When the process is
`.orphaned` (still running but removed from `wietty.json`) an `(orphan)` tag is
appended. A plain left click is a no-op; hovering lightens the row background
and reveals action buttons on the trailing edge. Right clicking opens a context
menu with Start, Stop, Restart, Kill, Open log, Clear log, and (in this Mac's
section only) Copy ID for agent. An orphaned row offers neither Start nor
Restart, and Start on a row that runs sends nothing (`JobRow.whenStartable`), as
before this row was drawn from the channel.

The row reads its own live row in a leaf (`LiveJobLeaf`, through the card's
`liveJob`, from the section's store), and the view itself compares what it draws
(the row without `logEnd`, the mark, the store its actions act on). So the leaf
runs for every `jobs` part the store gets, a line written to a log draws nothing,
and a change of state draws this row again and not its card, whose open menus
stay open (issue #60).

```
● queue                        [◼] [⟳] [▤]    running (hovered)
○ phpunit                                      finished (exit 0)
○ npm                          [▶]  [▤]        failed (exit 1, hovered)
● migrate            (orphan)  [◼] [▤]         orphaned, still running
```

Legend:

- `●` / `○`: status dot from `row.dot` (`JobRowRules`), which is what the core's
  `processDot(for:)` gives for the same state: filled (`circle.fill`) when the
  process is live, open (`circle`) when it is not. Color follows the dot's
  outcome: green for success/healthy (`.running`, `.orphaned`, `.stopping`,
  `.finished`), red for `.failed`, gray/secondary for neutral (`.idle`,
  `.starting`).
- Process name: `row.name`, single line, middle truncated.
- `(orphan)`: shown only when `row.isOrphaned`. The row goes once the orphan
  stops: `ProcessSupervisor` drops it then, without waiting for the next read of
  `wietty.json`. An orphan cannot be started or restarted over the control
  channel (`job.start` and `job.restart` answer `invalid`), so its row offers
  neither, as a button or in the menu.
- Click: no-op. Opening the log is `[▤]` and the context menu, and nothing else,
  so a click cannot take the pane from a terminal by accident.
- Selected (`isSelected`): the row whose log the pane is showing, of this
  card's section, filled the same way a terminal row is. The fill and the
  precedence over hover are `SidebarRowBackground`'s, so a marked process row
  and a marked terminal row cannot look like different things. See
  `ContentView.md`.
- Hover: the background lightens and a tooltip (`.help`) shows a human readable
  state description (e.g. "Running", "Failed (exit 1)" from `row.failureText`,
  "Running, but removed from wietty.json").
- Action buttons (visible on hover only), `JobRowMenus.processButtons`, driven
  by `row.isRunning`, which is true for `.running`/`.starting`/`.stopping`/`.orphaned`:
  - `[▶]` play (`play.fill`) → `onStart`, shown when not running (`row.canStart`).
  - `[◼]` stop (`stop.fill`) → `onStop`, shown when running.
  - `[⟳]` refresh (`arrow.clockwise`) → `onRestart`, shown when running, and
    not for an orphan.
  - `[▤]` log (`doc.plaintext`) → `onOpenLog`, always shown.
- Context menu (`JobRowMenus.process`): Start / Stop / Restart / Kill / Open log /
  Clear log / Copy ID for agent, Start and Restart left out for an orphan. Each
  action is a request on the section's store through its `SectionRequests`
  (`JobActions`: `job.start`, `job.stop`, `job.restart`, `job.kill`,
  `job.clear_log`), naming the process by its `JobRef`; a refusal is said in the
  section's banner in the serving Mac's words, and a `not-found` shows nothing.
  "Open log" puts the log in the pane, which subscribes to it. "Clear log"
  empties the process's log on the serving Mac while it keeps running, so an
  open log pane redraws from empty. "Copy ID for agent" is offered on this Mac's
  section only, and copies the process's `ManagedProcessID`
  (`<workspace-id>:process:<name>`), which the MCP `get_managed_process_*` tools
  resolve, so a prompt can point an agent at this process's output. See
  `docs/mcp.md`.
