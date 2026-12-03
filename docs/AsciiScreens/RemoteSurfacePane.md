# RemoteSurfacePane

A terminal that lives on another Mac, in the main window's pane. `RightTerminalView`
shows it for a selected remote row whose connection still exists
(`Wietty/TerminalPaneView.swift`, the one pane for every row).

What is selected is a row (`RowAddress`: the connection and the row's id), and
`TerminalPaneView` is the view of that row, as it is of a row of this Mac. It reads
the row's session from the connection's `WorkspaceStore` each time it is drawn and
shows a pane for that session, which has the surface and the rest of this file.

The terminal is drawn by a libghostty surface, the same kind the own pane uses. Its
`wietty-pty` helper connects to a `TerminalBridge` of its own, and the bridge's link
(`RemoteSocketLink`) is the stream from the other Mac. The view owns none of that:
`TerminalPane` does, one per shown session, and `TerminalPanes` (built by `TerminalStack`)
keeps them.

## Opening and closing

Appearing opens the session's pane in `TerminalPanes`, disappearing closes it, one close
for one open. `TerminalPaneView` keys the pane's view by its session, so a different
session or connection is a different view: the old one closes its pane and the new one opens
another. Showing a session again after a hide makes a new pane, a new surface and a
new attach, and the server paints the current screen. Clicking the row that is already
shown changes nothing, so there is still one pane and one surface. After the session
ended, clicking its row asks the other Mac for a new session (`activate`), which has a
new id, so the ended pane closes and a new one opens. A restart does the same without
a click, see "A session that ended" below.

| the selected row, in the connection's last state | what `TerminalPaneView` shows |
| --- | --- |
| has a session | a pane for that session |
| has no session | the stopped screen, with Restart, and no pane |
| is not there, and had a session the last time it was | a pane for that session |
| is not there, and nothing is known of it | the stopped screen, with no Restart |

The third line is what the pane shows while the connection's store was replaced by an
edit and holds nothing yet. A dropped connection is the first line: its store keeps
the last state. `TerminalPaneContent.resolve` is the rule and `TerminalPaneViewTests`
asserts it.

A connection that is gone before the pane is made shows the "Connection removed"
placeholder instead (see `ContentView.md`). A stack with no surface host or no helper
shows the stack's setup error, as the own pane does.

At quit `TerminalQuitTeardown` closes every remote pane (each stops its link and
bridge and destroys its surface) and then shuts down the stack's own terminals. After
that the registry opens nothing: a view that appears that late gets a pane that is
already closed and makes no surface.

## Layout

The surface fills the pane, in the same `SurfaceContainer` the own pane uses. It is
pinned to the top left, has the size of the grid in force when another viewer holds
it, and sits in a margin painted in the terminal's background colour (see "The local
terminal in the pane" in `ContentView.md`). While the link is down, a bar is drawn
over the top of the surface, in the window status bar's style (caption text on the bar
material, a divider under it). It covers the top of the first row while it shows. A
session that ended gets no bar: the stopped screen replaces the surface.

Over, never above: the container keeps the whole pane whether the bar shows or not.
A bar above it would make the pane shorter, so a pane that owns the grid would claim a
smaller grid when the link came back (the server's resize arrives before its snapshot,
while the bar is still there) and the full one when the bar went, two resizes on the
other Mac for a line of text; a key typed while reconnecting would claim the small grid
too; and for a pane showing a grid another viewer imposed, the bar would cut off its
bottom rows.

```
connecting, live                          reconnecting
┌────────────────────────────────┐        ┌────────────────────────────────┐
│$ ls                            │        │Connection lost. Reconnecting…  │  the bar, over
│README.md  docs/                │        │               [Reconnect now]  │  the first row
│$ _                             │        ├────────────────────────────────┤
│                                │        │README.md  docs/                │
│                                │        │$ _                             │
│                                │        │                                │
└────────────────────────────────┘        └────────────────────────────────┘

waiting                                   ended
┌────────────────────────────────┐        ┌────────────────────────────────┐
│Connection lost.   [Reconnect]  │        │              [>_]              │  the stopped
├────────────────────────────────┤        │        Terminal stopped        │  screen of a
│README.md  docs/                │        │    The process has exited.     │  local terminal,
│$ _                             │        │           [Restart]            │  no surface and
│                                │        │                                │  no bar
└────────────────────────────────┘        └────────────────────────────────┘

refused
┌────────────────────────────────┐
│                                │
│             [ϟ/]               │
│   Cannot show this terminal    │
│ The other Mac runs an older    │  the message, no button
│ Wietty. Update Wietty on that  │
│ Mac.                           │
│                                │
└────────────────────────────────┘
```

(In the window the bar's text and its button are on one line, 23 points high, over
part of the first row; they are drawn on two lines above only for width.)

## What each state draws

`TerminalPaneContent.resolve` derives it from the pane's state, and `TerminalPaneViewTests`
asserts it.

| state | bar, over the surface | button | the pane |
| --- | --- | --- | --- |
| `connecting` | none | none | the surface (none for one main turn, while it is made) |
| `live` | none | none | the surface |
| `reconnecting` | "Connection lost. Reconnecting…" | "Reconnect now" | the surface |
| `waiting` | "Connection lost." | "Reconnect" | the surface |
| `ended` | none | "Restart", on the stopped screen, when a row still carries the session | the stopped screen (`TerminalStoppedView`), in place of the surface |
| `refused(message)` | none | none | a `ContentUnavailableView`, "Cannot show this terminal" and the message |

Both of the bar's buttons call `TerminalPane.reconnectPressed()`: in `reconnecting` it
makes an attempt now, in `waiting` an attempt now and a new two minutes of automatic
attempts. A refusal covers the other Mac refusing, a Wietty too old or newer, a
connection removed while the pane is open, and the two failures of this Mac (no surface
or no bridge, and the helper going away). There is never a button then.

## A session that ended

A session that ended on the other Mac looks and works as a terminal of this Mac that
has ended (see "The local terminal in the pane" in `ContentView.md`). Both panes draw
the one `TerminalStoppedView`: "Terminal stopped" and "The process has exited.", or
"Agent stopped" and "The agent has exited." for an agent row, and a Restart button
that is the window's default (return).

What the screen says and offers comes from the selected row in the connection's last
state (`TerminalPaneContent.stopped`). `TerminalPaneView` reads the store where it is drawn, so
a state that arrives while the screen is up redraws it:

| the selected row | wording | Restart |
| --- | --- | --- |
| an agent row | "Agent stopped", "The agent has exited." | yes |
| a terminal row | "Terminal stopped", "The process has exited." | yes |
| not in the state | "Terminal stopped", "The process has exited." | no button |

A row that is in the state can be restarted whether its session ended or it has none:
a restart names the row, and starts one that has no session. The row is not in the
state for the moment between its being closed on the other Mac and the selection
moving on (below).

The pane still holds its surface, bridge and helper until it is hidden (see "Ends" in
`docs/terminal.md`), but the surface is not shown, as a local terminal's is not. So
the last screen of a remote session that ended is not readable here, as a local one's
is not.

Restart is handed up to `ContentView.restartRow(_:)`, which serves the stopped
screen of a row of this Mac too, and which refuses it while
the sidebar is busy with a local action. Otherwise it looks the selected row up in
the connection's `WorkspaceStore` and restarts that row
(`WorkspaceStore.restart(terminal:)`), through the action the sidebar row's restart
button uses (`ContentView.remoteActions`). The other Mac closes the session and opens
a new one for the same row, so the row keeps its id and gets a new session id.

The restart is awaited. Until it answers, the connection's section is busy
(`SectionBusy`): its cards are disabled, its header shows a spinner, this screen's
button is drawn disabled, and a second press, here or on the sidebar row, is not
started and sends nothing. That is the only guard, and `SectionActionsTests` asserts
it. What it does not cover:

- Another viewer (the iPad, the browser, a second Mac) restarting the same row at
  the same moment is not known here. The second restart is served after the first, as
  any two requests are.

A restart that fails (the other Mac unreachable, no answer in 15 seconds, or the row
unknown there) leaves the stopped screen up, with the reason in the window's alert,
and its button live again.

## The pane follows its row

Nothing follows a restarted row, because nothing has to. The selection names the row,
and the row keeps its id. The state that carries the row's new session draws
`TerminalPaneView` again, which now asks for a pane keyed by the new
session: the view of the ended session disappears and closes its pane, and the view
of the replacement appears and opens one. `TerminalPaneViewRowTests` asserts that on the
package's real store, and `TerminalPaneViewTests` the rule itself.

That holds whoever restarted the row: this stopped screen, the sidebar row's restart
button, another viewer, or the other Mac itself. Between the two sessions the row may
be in a state with none, and the pane then shows the stopped screen for that moment.

## A row that left

A row that is closed, by anyone, is in no workspace of the next state. `TerminalPaneView`
is the view that notices: it exists exactly as long as its row is the selection,
whether or not the row's section is scrolled into view, and it hands every state it
draws to a `SelectedRowTrack`, which remembers the last state that had the row. When a
state of a connected store no longer has it, `SelectionAfterRemoval.next` chooses, from
where the row stood in that remembered state and from the rows as they are now:

1. the nearest row below it in its workspace that has a running session,
2. else the nearest row above it there that has one,
3. else the first such row of the connection, in the sidebar's order,
4. else none.

A row that left is handed on once, however many states follow. What is remembered
of a row belongs to that row: `TerminalPaneView` keys what it draws by the row's address,
so another row selected in the same pane starts with nothing remembered.

A running session means the row's `running` is true and its `session` is not empty,
the same rule that decides whether a tap shows a row at once. `PaneRouter.rowGone`
selects the chosen row, if the pane still shows the row that left. With none, it
clears the override, which puts the local terminal back, or the placeholder when
this Mac has none selected.

What is not a row that left:

- A row missing from a store that is not connected. A dropped connection keeps its
  last state, so the row is still found. An edited connection (name, host, port or
  token) gets a new store under its old id (`WorkspaceStoresController.sync`), which
  holds nothing until it is connected. In both cases the selection stays and the pane
  stays on the session the row last had. The first state after the connection is back
  decides: the row is there and the pane shows the session it has now, or it is not
  and the rule above applies.
- A row no state has carried yet. Nothing is decided until it has been seen once.
- Anything while the pane shows something else (a local terminal, a log, settings).
  There is no remote selection to move then.

`SelectionAfterRemovalTests`, `SelectedRowTrackTests` and `PaneRouterTests` assert
these.
