# TerminalRowView

ASCII reference layout for `TerminalRowView`, a single row inside a workspace
card's terminal tree, kept in sync with the SwiftUI view so the intended
structure stays readable without running the app.

## Row

A row is a leading glyph plus a label. The glyph is `terminal` (`>`) for a
terminal session and `sparkle` (`✦`) for a Claude session. When the terminal's
program reports its status (`OSC 7501`, see `../notifications.md`) a status marker is
pushed to the trailing edge; otherwise, when the row needs attention, a `🔔` is. A plain left click still
activates the terminal (the section's `activate` action, applied by the parent `WorkspaceCardView`);
hovering additionally lightens the row background and reveals action buttons on
the trailing edge (after any `🔔`). The right-click context menu (also applied by
the parent) is unchanged.

The `label` this view draws is the row's `label` as its section's state carries it.
The serving Mac composes it: an agent's configured `prefix` before the name and, under
`fixed_naming`, the pinned `slot` rather than a reported title (`wietty.json` agent
fields, see `docs/wietty-json.md`). This view renders the finished string.

```
> Terminal 1                 [◼] [⟳] [🗑]   terminal, running (hovered)
✦ Claude Code                              claude, running
✦ Claude Code             (selected)       claude, the one in the pane
✦ Claude Code (Python")   🔔 [◼] [⟳] [🗑]  claude, needs attention (hovered)
✦ Claude Code                 [▶] [🗑]      claude, exited (dimmed, hovered)
✦ old-agent  (local)                       claude, local only (not in wietty.json)
✦ Claude Code                     ◌        claude, program working
✦ Claude Code                 ◌ 40%        claude, working with progress
✦ Claude Code            ✋ needs you       claude, waiting for permission
✦ Claude Code                     ✓        claude, finished, not yet seen
> Terminal 1                      ✗        terminal, a program failed
```

Legend:

- `>`: terminal glyph, for every kind but Claude's.
- `✦`: Claude glyph (`kind == RowKind.claude`). The kind is the string the model
  carries (`TerminalRow.kind`), so a kind this app does not know is still a row.
- `(local)`: a capsule reading "local" (`isLocalOnly`, the row's `local_only` on the
  channel) for a row tracked here but absent from `wietty.json`.
- `🔔`: trailing attention indicator (`needsAttention`), separated by a spacer.
  Not drawn while a status marker is: a program reporting its status has said more
  than a bell can, and the two would compete for the same narrow edge.
- Status marker (`programStatus`, a `ProgramStatusIndicator` built from the row's
  `status` on the control channel, so every section draws it the same way): a small
  spinner while the program is working (`◌`, or the percentage beside it when it reports progress), a glyph and
  "needs you" in orange while it is blocked on you (the glyph says for what: a hand
  for permission, a speech bubble for a question, a key for a sign in, a pause sign
  otherwise), a green `checkmark.circle.fill` once it is done and a red
  `xmark.octagon.fill` on an error. Nothing for an idle program. Hovering shows the
  program's own message. Done and error stay until the row is visited, typed
  into, or stopped. Fixed at 14 points high, so a spinner appearing does not make the row
  taller. A row of another Mac has one when that Mac sends a status
  for it.
- Glyph colour tracks the session (`isRunning`, the row's `running` in its section's
  state, which the serving side fills from `ProjectStore.isSessionRunning`):
  green while the terminal or agent is actually running, dimmed (tertiary) once an
  agent has exited, and neutral (secondary) otherwise (unspawned, or not started in
  this run of the app and not yet answered by the job poll). A row is green as soon
  as the app starts it, without waiting for the poll. A row is green regardless of whether it is the one selected in the pane,
  so a live session stays identifiable at a glance.
- Exited Claude rows (`isExited`) also render with secondary label text; there is no
  separate marker glyph, only the reduced emphasis.
- Click: activates the terminal (the section's `activate` action), unchanged from before.
- Hover: the background lightens (rounded `.secondary.opacity(0.12)` fill) and
  the trailing action buttons appear. Which buttons is gated on `isRunning`, the
  same positive signal the glyph colour uses, so
  a stopped row shows play rather than a dead stop button. This is deliberately not
  `!isExited`, which is false for every plain terminal.
- Selected (`isSelected`): the row whose terminal the pane is showing, filled
  #292b34 in dark appearance and with the system's unemphasized row selection in
  light. Exactly one row in the window is ever marked, because the pane holds one
  terminal. Both the selected fill and the label colour can be overridden: Settings ›
  General › Colors carries "Active terminal row background" and "foreground", read here
  through `EnvironmentValues.sidebarColors`. When the background is set it replaces the
  #292b34 (`SidebarRowBackground.fill(activeRowBackground:)`); when the foreground is
  set the label uses it while selected. Both keep their defaults until set.

Selection and hover are both backgrounds and can both apply at once, so which
one wins is decided by `SidebarRowBackground` (`Wietty/SidebarRowBackground.swift`,
not a view) rather than inside this view. Selection wins: the pointer rests on
the selected row for most of the time anyone is looking at it, and a row that
gave up its colour to hover would be marked least often exactly when it matters.
Hovering a selected row is still visible, because the action buttons appear
either way. Both fills share one corner radius, so the shape under the pointer
does not change.
- Action buttons (visible on hover only):
  - `[◼]` stop (`stop.fill`) → `onStop`, shown when `isRunning`.
    Stops the running session but leaves the row in place so it can be reopened,
    distinct from the trash button. In every section it is the control channel's
    `terminal.stop` for the row (`WorkspaceStore.stop(terminal:)`, on the local
    store or on a connection's, see `docs/remote-access.md`).
  - `[⟳]` restart (`arrow.clockwise`) → `onRestart` (restart session), shown when
    `isRunning`.
  - `[▶]` play (`play.fill`) → `onPlay` (activate / relaunch), shown instead of stop
    and restart whenever the row is not running (stopped, exited, or not yet spawned).
  - `[🗑]` trash (`trash`) → `onClose` (close terminal), always shown. Removes the
    row and its terminal, so this is the delete action, kept separate from stop.
