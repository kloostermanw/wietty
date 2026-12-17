# TerminalPaneView

The main window's pane for the selected terminal row, of this Mac or of another
(`Wietty/TerminalPaneView.swift`). `RightTerminalView` shows it for a selected row of any
section and, with no row, for the placeholder; it chooses only where the row's store, its
busy state and its Restart come from. Whether
the stopped screen speaks of an agent is the kind of the row in its section's state, for a
row of either Mac; a row no state has is worded as a terminal. There is
one pane view for every terminal: what differs by the row's source is its pane's policy
(`TerminalPanePolicy`), never a second view.

What is selected is a row (`RowAddress`: its section and the row's id), never a session.
`TerminalPaneView` reads the row's session from its section's `WorkspaceStore` each time it
is drawn and shows a pane for that session, which has the surface and the rest of this file.
What it draws is one value, `TerminalPaneContent`, put together by one pure function
(`TerminalPaneInputs.make`, then `TerminalPaneContent.resolve`), so the states below are
asserted without a window (`TerminalPaneViewTests`, `PaneSessionModelTests`).

The terminal is drawn by a libghostty surface. Its `wietty-pty` helper connects to a
`TerminalBridge` of its own, and the bridge's link is the stream from the serving Mac:
`LocalSocketLink` to `LocalStreamServer` for a terminal of this Mac, `RemoteSocketLink` over
`WS /attach` for one of another. The view owns none of that: `TerminalPane` does, one per
shown session, and `TerminalPanes` (built by `TerminalStack`) keeps them, keyed by
`PaneSessionRef`. `PaneSessionModel` is the view's side of one session's pane: it opens and
closes it, and carries the refused screen's Reconnect and the bar's button.

## Every state

```
nothing selected                          unavailable, whatever is selected
┌────────────────────────────────┐        ┌────────────────────────────────┐
│                                │        │                                │
│              [>_]              │        │              [ϟ/]              │
│      No terminal selected      │        │    The internal terminal is    │
│Open a terminal in a workspace, │        │          unavailable           │
│  or click one in the sidebar.  │        │    the stack's setup error     │
│                                │        │                                │
└────────────────────────────────┘        └────────────────────────────────┘

the terminal: connecting, live            stopped, and ended once shown
┌────────────────────────────────┐        ┌────────────────────────────────┐
│$ ls                            │        │                                │
│README.md  docs/                │        │              [>_]              │
│$ _                             │        │        Terminal stopped        │
│                                │        │    The process has exited.     │
│                                │        │           [Restart]            │  no button for a row
│                                │        │                                │  no state has
└────────────────────────────────┘        └────────────────────────────────┘

refused, a row of this Mac                refused, a row of another Mac
┌────────────────────────────────┐        ┌────────────────────────────────┐
│                                │        │                                │
│              [ϟ/]              │        │              [ϟ/]              │
│   Cannot show this terminal    │        │   Cannot show this terminal    │
│  The terminal's view on this   │        │  The other Mac runs an older   │  the message,
│          Mac stopped.          │        │ Wietty. Update Wietty on that  │  no button
│          [Reconnect]           │        │              Mac.              │
└────────────────────────────────┘        └────────────────────────────────┘

reconnecting, a row of another Mac        waiting, a row of another Mac
┌────────────────────────────────┐        ┌────────────────────────────────┐
│Connection lost. Reconnecting…  │        │Connection lost.   [Reconnect]  │  the bar, over
│               [Reconnect now]  │        ├────────────────────────────────┤  the first row
├────────────────────────────────┤        │README.md  docs/                │
│README.md  docs/                │        │$ _                             │
│$ _                             │        │                                │
│                                │        │                                │
└────────────────────────────────┘        └────────────────────────────────┘

server gone, a row of this Mac only
┌────────────────────────────────┐
│                                │
│              [ϟ/]              │
│  The server is not reachable.  │  while the local store is not connected,
│                                │  before any stopped screen
└────────────────────────────────┘

transit, and ended while held back
┌────────────────────────────────┐
│                                │
│                                │
│                                │  nothing, a row of
│                                │  this Mac only
│                                │
│                                │
└────────────────────────────────┘
```

(In the window the bar's text and its button are on one line, 23 points high, over part
of the first row; they are drawn on two lines above only for width. "Agent stopped" and
"The agent has exited." replace the stopped screen's two lines for an agent row.)

| `TerminalPaneContent` | drawn | when |
| --- | --- | --- |
| `empty` | "No terminal selected", the placeholder | nothing is selected, and only then |
| `unavailable(error)` | "The internal terminal is unavailable" and the stack's setup error | the terminal cannot be shown (`TerminalStack.setupError`: libghostty, the bundled helper, or the server's stream socket as the local store's `settings` report it, in that order); it wins over every other state |
| `surface(bar: nil)` | the surface, in a `SurfaceContainer` (nothing for the one main turn before it exists) | the session's pane is connecting or live, and for a pane of this Mac also while its link is made again |
| `surface(bar:)` | the surface with the bar over its top | a pane of another Mac whose link is down: `reconnecting` or `waiting` |
| `stopped(isAgent:canRestart:)` | `TerminalStoppedView`, at once | the row has no session; the state of this Mac's section says the session ended; a pane of another Mac whose link ended, or a row of another Mac no state has and no session it last had |
| `ended(isAgent:canRestart:)` | the same stopped screen, held back for `TerminalPaneView.endedDelay` (250 ms) by `HeldBack` | a pane of this Mac whose link ended, or a row of this Mac no state has and no session it last had |
| `serverGone` | "The server is not reachable." | a row of this Mac while the local store is not connected, before any other state but `unavailable`; the pane and its link stay open underneath |
| `transit` | nothing | a pane of this Mac while this window's own action on its row is awaited and the row has nothing to show, or while a pane whose helper went is made again |
| `refused(message)` | "Cannot show this terminal" and the message, with Reconnect for a pane of this Mac | the pane could not be made, its link was refused, or its helper went |

The Restart of every stopped screen is drawn disabled while an action of the row's section
is awaited (`SectionBusy.isBusy`), for a row of either Mac, since a second press would not
be started. It is missing (`canRestart` false) for a row no state has: nothing can name it
on the channel.

## What differs by source

| | a row of this Mac | a row of another Mac |
| --- | --- | --- |
| a lost link (`retriesForever`, `showsReconnectBar`) | made again for ever, with no bar | the bar, two minutes of attempts, then its button |
| an ended link (`holdsBackStoppedScreen`) | the stopped screen held back 250 ms, and nothing while this window acts on the row | the stopped screen at once |
| a refusal (`reopensRefused`) | Reconnect, and the pane is made again once by itself after its helper went | the message only |
| exited sessions | the local store's state (`TerminalPaneInputs.ended`: a row has the session and is `ended`, the empty job name): an ended session is stopped at once and opens no pane. A terminal that ends by itself can show an empty pane for a moment first, since the stream ends a few milliseconds before that state arrives | never known here: the link's end, and the stopped screen at once |
| a row that left | `TerminalSelection` chooses its replacement | `PaneRouter.rowGone` selects the row `SelectionAfterRemoval` chose |

A row of this Mac holds its stopped screen back because the state that settles the pane (a
restart's new session, a close) crosses the local socket long before 250 ms, so a restart or
a close in transit never shows the screen. What a row of this Mac draws in each case is the
table in `ContentView.md`, under "The local terminal in the pane".

## Opening and closing

Appearing opens the session's pane in `TerminalPanes`, disappearing closes it, one close for
one open. `TerminalPaneView` keys what it draws by the row's address and the pane under it by
the session (`PaneSessionRef`), so a different session or row is a different view: the old
one closes its pane and the new one opens another. Showing a session again after a hide makes
a new pane, a new surface and a new link, and the serving Mac paints its history and the
current screen from its model. Clicking the row that is already shown changes nothing, so
there is still one pane and one surface. No pane is opened for a setup error, a row with no
session, or a session that exited (`TerminalPaneInputs.opens`).

| the selected row, in its section's last state | what `TerminalPaneView` shows |
| --- | --- |
| has a session | a pane for that session |
| has no session | the stopped screen, with Restart, and no pane |
| is not there, and had a session the last time it was | a pane for that session |
| is not there, and nothing is known of it | the stopped screen with no Restart (held back for a row of this Mac) |

The third line is what the pane shows while a connection's store was replaced by an edit and
holds nothing yet. A dropped connection is the first line: its store keeps the last state.

A connection that is gone before the pane is made shows the "Connection removed"
placeholder instead, drawn by `RightTerminalView` and not by this view (see
`ContentView.md`).

At quit `TerminalQuitTeardown` closes every pane (each stops its link and bridge and destroys
its surface), and nothing else: the terminals are the server's and keep running. After that the
registry opens nothing: a
view that appears that late gets a pane that is already closed and makes no surface.

## Layout

The surface fills the pane, in a `SurfaceContainer`. It is pinned to the top left, has the
size of the grid in force when another viewer holds it, and sits in a margin painted in the
terminal's background colour (see "The local terminal in the pane" in `ContentView.md`).
While the link of a pane of another Mac is down, a bar is drawn over the top of the surface,
in the window status bar's style (caption text on the bar material, a divider under it). It
covers the top of the first row while it shows. A session that ended gets no bar: the
stopped screen replaces the surface.

Over, never above: the container keeps the whole pane whether the bar shows or not. A bar
above it would make the pane shorter, so a pane that owns the grid would claim a smaller grid
when the link came back (the server's resize arrives before its snapshot, while the bar is
still there) and the full one when the bar went, two resizes on the other Mac for a line of
text; a key typed while reconnecting would claim the small grid too; and for a pane showing a
grid another viewer imposed, the bar would cut off its bottom rows.

Both of the bar's buttons call `TerminalPane.reconnectPressed()`: in `reconnecting` it makes
an attempt now, in `waiting` an attempt now and a new two minutes of automatic attempts.

## A refusal

The refused screen covers the serving Mac refusing (or being at its cap), a Wietty on the
other Mac too old or newer, a connection removed while the pane is open, and the two
failures of this Mac: no surface or no bridge (`TerminalPane.surfaceFailedText`), and the
helper going away (`TerminalPane.helperGoneText`). Nothing of a refusal says the session
ended, so the screen never says "The process has exited".

A pane of this Mac offers Reconnect, which makes the pane again from nothing, a new surface,
bridge and link (`TerminalPanes.reopen`). Its helper going away the first time is not even
drawn: for one main turn the pane draws nothing (`PaneSessionModel.drawn`), and then it is
made again by itself, once per showing. A pane of another Mac has no button.

## A session that ended

Both sources draw the one `TerminalStoppedView`: "Terminal stopped" and "The process has
exited.", or "Agent stopped" and "The agent has exited." for an agent row, and a Restart
button that is the window's default (return).

What the screen says and offers comes from the selected row in its section's last state.
`TerminalPaneView` reads the store where it is drawn, so a state that arrives while the
screen is up redraws it:

| the selected row | wording | Restart |
| --- | --- | --- |
| an agent row | "Agent stopped", "The agent has exited." | yes |
| a terminal row | "Terminal stopped", "The process has exited." | yes |
| not in the state | "Terminal stopped", "The process has exited.", for a row of either Mac | no button |

A row that is in the state can be restarted whether its session ended or it has none: a
restart names the row, and starts one that has no session. The row is not in the state for
the moment between its being closed and the selection moving on (below).

The pane still holds its surface, bridge and helper until it is hidden (see "Ends" in
`docs/terminal.md`), but the surface is not shown. So the last screen of a session that ended
is not readable in the pane; `readOutput` and the MCP server read it from the model.

Restart is handed up to `ContentView.restartRow(_:)`, for a row of either Mac, which refuses
it while the sidebar is busy with a local action. Otherwise it looks the selected row up in
its section's store and restarts it through the action the sidebar row's restart button uses.
The serving Mac closes the session and opens a new one for the same row, so the row keeps its
id and gets a new session id.

The restart is awaited. Until it answers, the row's section is busy (`SectionBusy`): a
connection's cards are disabled and its header shows a spinner, a local action disables the
whole sidebar under one spinner, this screen's button is drawn disabled, and a second press,
here or on the sidebar row, is not started and sends nothing. That is the only guard, and
`SectionActionsTests` asserts it. Another viewer (the iPad, the browser, a second Mac)
restarting the same row at the same moment is not known here; the second restart is served
after the first, as any two requests are.

A restart that fails (the serving Mac unreachable, no answer in time, or the row unknown
there) leaves the stopped screen up, with the reason in the window's alert, and its button
live again.

## The pane follows its row

Nothing follows a restarted row, because nothing has to. The selection names the row, and the
row keeps its id. The state that carries the row's new session draws `TerminalPaneView`
again, which now asks for a pane keyed by the new session: the view of the ended session
disappears and closes its pane, and the view of the replacement appears and opens one.
`TerminalPaneViewRowTests` asserts that on the package's real store, and
`TerminalPaneViewTests` the rule itself.

That holds whoever restarted the row: the stopped screen, the sidebar row's restart button,
another viewer, MCP, or the serving Mac itself. Between the two sessions the row may be in a
state with none, and the pane then shows the stopped screen for that moment (nothing, for a
row of this Mac while this window's restart is awaited).

## A row that left

A row that is closed, by anyone, is in no workspace of the next state. `TerminalPaneView` is
the view that notices: it exists exactly as long as its row is the selection, whether or not
the row's section is scrolled into view, and it hands every state it draws to a
`SelectedRowTrack`, which remembers the last state that had the row. When a state of a
connected store no longer has it, `SelectionAfterRemoval.next` chooses, from where the row
stood in that remembered state and from the rows as they are now:

1. the nearest row below it in its workspace that has a running session,
2. else the nearest row above it there that has one,
3. else the first such row of the section, in the sidebar's order,
4. else none.

A row that left is handed on once, however many states follow. What is remembered of a row
belongs to that row: `TerminalPaneView` keys what it draws by the row's address, so another
row selected in the same pane starts with nothing remembered.

A running session means the row's `running` is true and its `session` is not empty, the same
rule that decides whether a tap shows a row at once. For a row of another Mac,
`PaneRouter.rowGone` selects the chosen row, if the pane still shows the row that left; with
none, it clears the override, which puts the local terminal back, or the placeholder when
this Mac has none selected. For a row of this Mac the view's decision is not acted on:
`TerminalSelection` decides by the same rule, also while something covers the pane.

What is not a row that left:

- A row missing from a store that is not connected. A dropped connection keeps its last
  state, so the row is still found. An edited connection (name, host, port or token) gets a
  new store under its old id (`WorkspaceStoresController.sync`), which holds nothing until it
  is connected. In both cases the selection stays and the pane stays on the session the row
  last had. The first state after the connection is back decides: the row is there and the
  pane shows the session it has now, or it is not and the rule above applies.
- A row no state has carried yet. Nothing is decided until it has been seen once.
- Anything, for a row of another Mac, while the pane shows something else (a log, settings, a
  workspace's page): there is no remote selection to move then. A row of this Mac is still
  followed by `TerminalSelection` under the cover.

`SelectionAfterRemovalTests`, `SelectedRowTrackTests` and `PaneRouterTests` assert these.
