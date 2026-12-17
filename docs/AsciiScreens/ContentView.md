# ContentView

ASCII reference layout for `ContentView`, the top level sidebar window, kept in
sync with the SwiftUI view so the intended structure stays readable without
running the app.

## Window

The window is a row of three: the sidebar at an explicit width, a
`SidebarDivider`, and the right column taking everything left over, because
everything the user looks at lives inside this window. That third part is itself
two rows, `NavBarView` above a `Divider` above `RightTerminalView`, so only the
divider is to the bar's left. The sidebar has a top bar as well: `SidebarTopBar`
with the refresh button, over the scrolling workspace list. `SidebarList` draws
both: the bar is an overlay on the scroll view, and the list starts with an empty
row of the bar's height. The bar is not a row stacked above the list, because the
scroll view reaches up into the title bar strip whatever is stacked above it, and
a stacked bar's buttons took no clicks. It is not the list's top safe area inset
either. With an inset, and scroll bars that take room (a mouse attached, or "Show
scroll bars: Always"), a list only a little taller than the room under the bar got
a scroll bar and was still laid out at the full width, so the right edge of the
cards was under the scroll bar. The list scrolls under the bar, so the bar is
filled: with the sidebar's own background colour when one is set, and with the
window's background otherwise. A row scrolled up disappears behind it and never
shows under the traffic lights or the buttons.

The window has no title bar (`.hiddenTitleBar`), and the content runs up under
where one would be (`ignoresSafeArea(.container, edges: .top)`). So `SidebarTopBar`
and `NavBarView` together are the window's top row, the traffic lights sit at its
leading edge, and dragging an empty part of it moves the window. See `NavBarView.md`.

Under the whole row runs `StatusBarView`, across both halves, stacked under the row
(`StatusBarStack`). It is not the row's bottom safe area inset, for the same reason
the top bar is not the list's: an inset reaches the sidebar's scroll view. It reports on the app itself (whether the MCP server is
running, how many terminals, agents, managed processes and tests are running, and
the app's memory)
rather than on the pane. See `StatusBarView.md`.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│ ● ● ●                   ⟳        │ Wietty                                 ⚙ │
│                                  ├──────────────────────────────────────────┤
│ All ⌄                      ( + ) │                                          │
│ ▾ Wietty                         │ > implement the parser                   │
│             origin/develop ↑1 ↓0 │ ⏺ Reading files…                         │
│   │  > Terminal 1                │                                          │
│   │  ✦ Claude Code   ◀ selected  │ █                                        │
│ ························· Divider│                                          │
│ ▸ api-service                    │                                          │
├──────────────────────────────────┴──────────────────────────────────────────┤
│ ● MCP 127.0.0.1:7433 ⟳                                ⚙ 6 running   ▤ 412 MB │
└─────────────────────────────────────────────────────────────────────────────┘
  StatusBarView, 22 points, full width, under both halves

  SidebarTopBar, 28 points, then     NavBarView, 28 points, then
  the sidebar, 320 points wide by    RightTerminalView with the rest
  default, the list scrolling under
  the top bar
  SidebarDivider sits between them,  RightTerminalView with the rest
  six points wide and draggable
```

The bar says which workspace the pane's content belongs to, or `Settings` for the
panel, and is empty when nothing is selected. Its trailing gear toggles that panel and
is the only way into it that is inside the window. See `NavBarView.md`, which also
covers why its height is part of the window's minimum.

The sidebar's top bar offers refreshing git status and nothing else. See
`ContentView.localSectionButtons(refresh:)`. It used to sit in the Local header,
and moved up so it stays put while the list scrolls. Adding a folder is the `+` of
each section's header.
The Local header above is untitled, because this window has no remote connection: the
word Local and its chevron only appear once there is a remote section to tell it
apart from, so the row holds the group picker and the `+` alone. See "The sidebar" below.

## What the pane shows

One thing at a time. Three of the five are kinds the sidebar lists: a local
libghostty surface, a session on another Mac over the LAN remote protocol, or a
supervised process's log. The other two are pages: the app's own settings, which
belongs to no workspace and so marks no row, and one workspace's own page, reached
from that card's "Edit workspace…". `RightTerminalView` is only the seam. A local
selection, a remote one, or none at all goes to `TerminalPaneView`, which shows the
session its row has in a libghostty surface fed from the serving Mac (every state it
draws, for a row of either Mac, is in `TerminalPaneView.md`; what is particular to a row
of this Mac is described next); a log
to `ProcessLogView`, which draws the feed of that log the pane holds (`LogPaneModel`); settings to
`SettingsView` (see `SettingsView.md`); a workspace to `WorkspaceSettingsView`
(see `WorkspaceSettingsView.md`).

`PaneSelection` decides which, from two pieces of state that live apart and stay
apart: the local selection, which is a row of this Mac, belongs to `TerminalSelection`,
owned by `WiettyApp`, and `PaneRouter.override` holds whatever covers it. A terminal
row in the pane is one case whichever Mac it is on (`PaneSelection.row`, with a
`RowAddress`): a row of this Mac comes from `TerminalSelection.row`, a row of another
from the override. That override is one value (`PaneOverride`: a remote
session, a log, settings, or a workspace page) rather than four, because no two of
them can be on screen at once: held apart, every place that set one would have to
remember to clear the others, and the one that forgot would leave the sidebar
marking a row the pane is not showing.

`PaneRouter` is owned by `WiettyApp` rather than held as `ContentView` state, for
one reason: the app menu's "Settings…" item and ⌘, are declared in the scene's
`commands` (`SettingsCommand`), which cannot reach a view's `@State`. The gear in
the bar and the menu item then go through the same object. It also holds every rule
that uncovers the terminal, because a rule written inside a `.task` closure cannot be
asserted in CI, and one of them was wrong for exactly that reason (see below).
`PaneRouterTests` covers them now.

The Group submenu (`GroupCommand`) is the other `commands` type owned above the
window for the same reason, but it reaches for the local section's store rather than
the router: it lists this Mac's groups from `localWorkspaces` (`GroupCommand.items`) and
sends `group.select` on it, so it picks the same selection the Local header's picker
shows. A selection it sends that fails is said in the Local section, through
`localRequests`, which the app owns and hands to `ContentView` for that reason. Its
shape is a pure type (`WorkspaceGroupMenu.items`) asserted in CI, and that the wiring
landed one "Group" submenu in the menu bar is checked by `SettingsPaneTests` against
the running app's real menu.

The "Prompt templates" item (`PromptTemplatesCommand`) is a third `commands` type
owned above the window, for the same reason: it flips the app-owned
`PromptTemplatePresentation.isPresented`, which `ContentView` binds a `.sheet` to (see
below). It is declared between `SettingsCommand` and `GroupCommand`, so the app menu
shows it between "Settings…" and "Group", which `SettingsPaneTests` pins against the
running app's real menu.

"Quit and Stop Server" (`QuitAndStopCommand`, ⌥⌘Q) is a fourth, placed
`CommandGroup(before: .appTermination)` so it sits just above the system's "Quit Wietty",
which it does not replace:

```
┌─────────────────────────────┐
│ About Wietty                │
│ Check for Updates…          │
│ ─────────────────────────── │
│ Settings…               ⌘,  │
│ Prompt templates        ⌘P  │
│ Group                    ▸  │
│ ─────────────────────────── │
│ Services                 ▸  │
│ ─────────────────────────── │
│ Hide Wietty             ⌘H  │
│ Hide Others            ⌥⌘H  │
│ Show All                    │
│ ─────────────────────────── │
│ Quit and Stop Server   ⌥⌘Q  │
│ Quit Wietty             ⌘Q  │
└─────────────────────────────┘
  (the app menu; the place of the new item is SwiftUI's, not pinned by a test)
```

A server that is lost while the window is open is the local section's line. When the store drops
from connected, the window waits 250 ms (`ServerControl.settle`), because a server that stops
closes its connections a moment before it removes its socket file, then reads whether a server
answers (`ServerControl.lost`). A server that died is launched once, and the window says "The
server stopped unexpectedly and was started again. Its terminals ended."; a second death within
60 seconds is not launched, and the window says "The server stopped unexpectedly again and was not
started.". A server that was stopped, or that died again, is offered instead: the local section
draws a line and a button under its header, and the button is disabled while a stop, a restart or
a launch is under way.

```
│ ▾ Local                          │   (only with a connection; with none, no header)
│   The server was stopped.        │
│   [ Start Server ]               │
```

The line is "The server was stopped.", "The server stopped unexpectedly." or "The server is not
running." (a launch that brought no server up). A connected store draws its cards and no offer.
The button is drawn only under the offer's own line (`WorkspaceSectionView.localOffersStart`):
an unreachable or unauthorized store, never the incompatible line. A Restart Server that leaves
no new server up offers the start ("The server is not running."), and a Start Server whose
server is gone again before the store connects also says "The server stopped unexpectedly again
and was not started." in the window's alert (`ServerControl.startServer`).

⌘Q closes the window only and leaves the server running. Quit and Stop Server sends
`server.stop` on the local store, waits at most two seconds in all for the answer and for
the server's control socket to go, then quits the ordinary way (`NSApp.terminate`), so the panes are closed as
at any quit (`ServerControl.stopAndQuit`). With no server to stop it is a plain quit, and
so it is when the request gets no answer or the server is still up after two seconds. A
refusal ("This server cannot be stopped by request.") is said in the window's alert and
the app stays. The item is disabled while a stop or a restart runs
(`ServerRuntime.isControlling`). The app owns `WindowNotice` above the window for that
reason: a scene's `commands` cannot reach a view's `@State`.

The menu item focuses the main window before setting the override, the way a tapped
bell notification does, so a panel is never put in a pane nobody is looking at. There
is no `Settings` scene: settings is one of the things this window's pane shows, so a
second window would be the only part of the app that opened one.

An override covers the local selection rather than replacing it, so nothing about
the local terminal changes while a remote session, a log, or settings is on screen,
and clearing the override puts the local terminal back. Three things clear it.

A row of this Mac put in the pane clears it (`TerminalSelection.onSelected`, wired to
`PaneRouter.localTerminalActivated`): a tap on a local row, the answer of an open or
of an activation, and a request from MCP. It is said for every such selection, also
when the row was the selected one already, and that is the main path: because an
override *covers* the local selection, the row a user clicks to get back is usually the
one that is still selected, and a rule keyed on the selection changing left that click
dead and left the settings panel, which has no close button, with no exit at all. A
row with a running session is selected, and the cover taken away, before anything is
awaited. A row that has to be started first is selected when its activation has
answered, so its cover goes then.

A selection that only follows clears nothing. The selected row got another session (a
restart, by anyone), or it was closed and a neighbour took its place, or the last row
was closed and nothing is selected: nobody asked for a terminal, and blanking a panel
someone is reading would be a bug rather than an intent. So a restart or a close by
another client of the control channel leaves Settings, a log or a row of another Mac
on screen.

The gear toggles, so it is also a way out, and the only one when no local terminal is
selected: a fresh install has no row to activate.

A remote selection is a row, not a session: the connection's id and the row's id
(`RowAddress`). `TerminalPaneView` looks the row up in the connection's store each time
it is drawn and shows the session the row has then.

Only the remote session on screen holds a connection and a surface. Its view carries
an explicit `.id`, so switching sessions discards the view rather than reusing it: the
old view's disappear closes its pane in `TerminalPanes` and the new one's appear opens
another. Without that id one pane position would keep the first session's pane while
claiming to show the second. Coming back attaches again and the server sends the
history its model keeps and the current screen, of which this Mac keeps what its own
Ghostty `scrollback-limit` allows. A
remote session that ends while it is on screen gets the stopped screen with Restart
that a local terminal whose command exited gets (below), drawn by the same
`TerminalStoppedView`. Its Restart is handed up to `ContentView` as the local one is,
through the same `restartRow(_:)`, which looks the selected row up in the connection's
store and restarts it through the action a remote row's restart button uses
(`remoteActions`). That restart is awaited: the connection's section is busy until it
answers, and a second press is not started (`SectionBusy`). The row then has a new
session, and the pane shows it, because the pane shows whatever session its row has.
The same happens when the row is restarted from the sidebar or on the other Mac. A row
with no session at all gets the stopped screen with Restart too, and no pane. See
`TerminalPaneView.md`.

A selected remote row that is closed, by anyone, hands the pane to another row of
its connection: the nearest below it in its workspace that has a running session,
then the nearest above, then the first such row of the connection
(`SelectionAfterRemoval`, applied by `PaneRouter.rowGone`). With none, the override is
cleared and the local terminal is back. While the connection is down, or its store
was replaced by an edit, nothing is decided and the pane stays on the session the row
last had.

A connection removed, from the sidebar or from the settings panel, takes its
terminal off the screen and puts the local one back, because the rows went with it
and a placeholder would be a dead end with nothing left to click out of it.
`RightTerminalView`'s "Connection removed" placeholder still earns its place: it
covers the frame between the store changing and the override being cleared.

A workspace removed while its own page is on screen is the same situation and gets
the same treatment (`PaneRouter.workspacesChanged`, wired to the workspace ids of every section
rather than the workspaces, so a rename is not a removal: this Mac's only while its
store is connected, and each connected remote store's under its connection. A section
that is not listed says nothing). Only that page: a
process log belongs to a workspace too and stays, saying "Process not found", and the
settings panel belongs to no workspace at all. See `WorkspaceSettingsView.md`. A log
or a workspace page of another Mac does go with its connection
(`PaneRouter.connectionsChanged`), as its rows do: no store would serve its feed again.
The page is addressed by section and workspace (`WorkspaceAddress`), so two Macs with a
workspace of one id have two pages.

## The local terminal in the pane

The pane shows the selected terminal through a pane of its own (`TerminalPaneView`),
whose surface exists only while it is shown (`TerminalPanes`). Selecting another row
closes that pane and destroys its surface; showing the row again makes a new surface,
fed from this Mac's own stream (`LocalSocketLink` to `LocalStreamServer`), whose first
snapshot carries the terminal's history from the model. A terminal keeps running while
another is on screen, because its pty and its model are the core's, not the surface's.
The pane reads the selected row's session from the local store where it is drawn, as
the pane of a row of another Mac does (`TerminalPaneContent.session`), read again for
every state, so a row that was restarted is drawn with its new session.
`TerminalSelection` holds the row and decides which row takes its place when it
leaves. The window's own actions select a
row (`TerminalSelection.select(row:)`). MCP can ask for a row to be shown: the core
sends `show_terminal` to the local store once the state has the row, and the window
selects it when it reads the event (`ControlEventRouter`). Closing the terminal on
screen raises nothing: the window picks the row that takes its place, the nearest
running row below it in its workspace, then the nearest above, then the first running
row of the section, then nothing. `TerminalSelectionWiring` joins all of it when the
app builds its object graph. The pane's
states are `TerminalPaneContent`: the terminal's setup error, the selected row's
terminal, a stopped screen, nothing at all for a moment, a refusal, or a placeholder
when nothing is selected. See `TerminalPaneView.md`.

The placeholder ("No terminal selected") is drawn only when nothing is selected. A
selected row never draws it. What the pane is drawn from is put together by one pure
function (`TerminalPaneContent.resolve`): the row's session as the local store's state has
it when the pane is drawn, so a restarted row is on its new session in the draw that
state causes, and for a row no state has, the session it last had. What is drawn when
that follows from what the window knows, and for a session from what its pane's link
says:

| The selected row | The pane draws |
|---|---|
| The local store is not connected (the server is gone or not reached), whatever the row's state says | "The server is not reachable." (`TerminalPaneContent.serverGone`). The pane and its link stay open underneath |
| Its session runs, and its pane's link is being made, is live, or is made again | the terminal (nothing for the one turn before the surface exists, and no bar while the link is made again) |
| Its session's child exited by itself or was stopped | the stopped screen with Restart, at once |
| It has no session (never started) and nothing of this window is awaited on it | the stopped screen with Restart, at once. Restart starts it |
| It has no session, and an action of this window on this row is awaited (its start) | nothing, until the answer. The state that settles it arrives before the answer |
| Any stopped screen while an action of the local section is awaited, on this row or another | its Restart drawn but disabled, as on a row of another Mac. The section would refuse a second press anyway (`SectionBusy`) |
| Its pane's link ended during this window's action on the row, and the action ended with no new session | the stopped screen, held back for 250 ms from the end of the action |
| Its pane's link ended, the session gone, and an action of this window on the row is awaited (its restart, its close) | nothing, until the answer, however long the action takes. The state that settles it arrives before the answer |
| Its pane's link ended, the session gone, nothing is awaited on this row, and the row is in the state (a restart or close by another client or by MCP that is on its way, or a restart that closed the session and could not open the next) | the stopped screen with Restart, held back for 250 ms (`TerminalPaneView.endedDelay`). On its way, the state arrives long before that and the screen is never seen. After a failed restart it stays |
| Its pane's link ended and no state has the row (it was just closed, and the selection moves with the next reading) | the same held back stopped screen, with no Restart, since nothing can name the row. The selection moves long before it would be seen |
| Its pane's helper went away (the session still runs) | nothing for one turn, then the pane is made again by itself: a new surface, bridge and link. Once per showing |
| Its pane's link was refused by the server, its surface could not be made, or its helper went away a second time | "Cannot show this terminal" with the reason and a Reconnect button, at once (a refused pane of another Mac has no button). Reconnect makes the pane again. Never "The process has exited", since nothing says the session ended |
| It has no session and no state has the row | the same held back stopped screen, with no Restart |

So with a row selected, the pane draws nothing in four cases only: while this window's
own action on that row is awaited and the row has nothing to show, for the one turn
before a pane's surface exists or is made again, and during the 250 ms a stopped screen
is held back. An awaited action on another row, an
open, or a tapped notification for another row takes nothing off the screen
(`SectionBusy.actingOn` says which row an action is for).

The row of a link that ended with nothing awaited is the one the window cannot tell apart:
the session went, and whether a new state follows is not something the window is told. So both get the stopped screen,
and the delay is what keeps it off the screen in transit. The pane hears of it by
itself, from its link (the server's `ended`), with nothing else changing: a restart by
MCP or another client that could not open its replacement changes no state, no
selection and no busy flag of this window. When the content may be drawn is
`HeldBackModel`'s, on a timer that is handed in. The pane of a row on another Mac has
the same gap and shows its stopped screen at once there, when the stream says the
session ended.

A key typed in the pane answers its row's bell: the pane that has the surface names the
session, and the row of the local state with that session gets the request
(`TypedKeyAttention`, once per bell). The `close_surface` key binding in the pane closes
its row through the local section, as the row's menu does.

The surface's view sits in a `SurfaceContainerView`, pinned to its top left corner
with a width and a height of its own. The server decides a terminal's grid, from the
claim of whichever viewer used it last: this pane claims the grid that fits it when
the terminal is shown, when the pane changes size while it holds the grid, and on a key,
a click, a paste or a drop while another viewer (a browser, an iPad, another Mac)
holds it. While the pane holds the grid, the view's width and height follow the
container, so the terminal fills the pane, live resize included. While another viewer
holds it, the grid in force is imposed (`PaneSurfaceHosting.impose(grid:on:)`) and
the view gets exactly the size that grid needs, worked out from the surface's cell
size, its configured padding and the display's scale (`SurfaceMetrics`), rounded up
to the next device pixel. That happens even when the grid in force is the one that
fits the pane, which leaves a margin of a few pixels at most. `docs/terminal.md`,
"Sizing", has the rule. A smaller grid sits at the top left in a margin the container
paints in the colour the terminal's background has (the configured one, or the one a
program set with `OSC 11`, at the configured `background-opacity`), only where the
grid leaves the pane uncovered. With nothing imposed the container paints nothing. A
larger grid is cut off at the right and bottom edges and does not scroll; a grid too
large for the renderer's largest texture shows fewer columns or rows, which looks the
same.

```
smaller grid imposed                      larger grid imposed
┌────────────────────────────────┐        ┌────────────────────────────────┐
│$ ls                  ░░░░░░░░░░│        │$ ls -la ~/repos/wietty/Wietty/G│  cut off at the
│README.md  docs/      ░░░░░░░░░░│        │total 312                       │  right edge
│$ _                   ░░░░░░░░░░│        │drwxr-xr-x  41 wiebe  staff  131│
│                      ░░░░░░░░░░│        │-rw-r--r--   1 wiebe  staff  742│
│░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░│        │-rw-r--r--   1 wiebe  staff  918│
│░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░│        │-rw-r--r--   1 wiebe  staff  263│  and at the
└────────────────────────────────┘        └────────────────────────────────┘  bottom
 ░ margin in the background colour
```

Imposing or clearing a grid changes two constraints and nothing else: the view is
not moved, so it keeps the keyboard focus and its scrollback.

A terminal that has ended (stopped from its row, or its shell exited) is not shown
through a pane: all its surface could add is libghostty's "Process exited. Press any
key to close the terminal." line, and that key does nothing useful here. The stopped
screen replaces it (issue #70). It shows
while the local store's state has the row with that session and `ended` (the empty job
name, which the core sends only once the `.terminated` event has reached it), so an agent
that quit back to its live shell, which is `exited` with a job name, keeps its terminal on
screen. A terminal that ends by itself can show an empty pane for a moment before its
stopped screen: the core ends the stream a few milliseconds before that state arrives, and
the pane holds its stopped screen back meanwhile.

```
┌────────────────────────────────────────┐
│                                        │
│                  [>_]                  │
│            Terminal stopped            │  "Agent stopped" for an agent row
│        The process has exited.         │  "The agent has exited."
│               [Restart]                │  default button (return)
│                                        │
└────────────────────────────────────────┘
```

Restart goes the way of the row's restart button. The pane shows a row, so
`ContentView.restartRow(_:)` looks that row up in the local store and makes the
section's `restart` for it: a request on the control channel, awaited, with the sidebar
busy until it answers. The row reopens with its own command and gets a new session,
and the pane, which shows the row, shows that session's terminal with nothing selected
again. A second press while the first is awaited is not started. A row that the store's
state lacks (the store is not connected) cannot be named on the channel, and the alert
says so. Clicking the stopped row in the sidebar reopens it too, as it always did. The
same function serves the stopped screen of a row on another Mac, on that connection's
store.

The screen is `TerminalStoppedView`, which the pane of a terminal on another Mac
draws too for a session that ended there, so the two cannot drift apart.

Dropping files from Finder onto the pane inserts their paths at the cursor, shell
quoted and space separated, the standard macOS terminal gesture for handing a file
to a running CLI. The surface itself is the drop target; see "Dropping files onto
the pane" in `docs/terminal.md`.

The same `PaneSelection` marks the row, through `WorkspaceCardView.selectedRow` for a
terminal row, of this Mac or of another, and `selectedProcess`
for a process row: a row is marked when
it is what the pane is drawn from, so the highlighted row and the thing on screen
cannot disagree, whichever path made the selection. Exactly one row is ever
marked, because the pane holds one thing.

Each kind's match is on everything that makes it unique. A terminal row matches on
its section as well as the row's id (`PaneSelection.selects(_:)`, with a
`RowAddress`), since a row id is only unique on the Mac that owns it. A process row matches on its section, on the workspace as well as the name, since two
workspaces routinely declare a process under the same name, and on the job's kind
(`JobRef.kind`), since processes, tests and checks are separate namespaces that may
share one. No selection
matches no row, which is what leaves every row unmarked before anything has been
clicked. The fill itself is `SidebarRowBackground` and is described in
`TerminalRowView.md`.

## The process log in the pane

A log is not something a click on its row selects, the way a terminal is. Clicking
a process row still does nothing; the log arrives through `[▤]` or the context
menu's "Open log", which is what `ProcessRowView.md` describes. Once it is there it
behaves exactly like a remote session: it stays until a terminal or remote row is
clicked, and its process row is marked while it is on screen.

A `ProcessLogRef` names the section that serves the log (its store's key, so
`SectionSource.local` for this Mac) and the job (`JobRef`: workspace, kind and name).
Open log on a card makes one with the card's own section (`JobActions.openLog`), on
this Mac's card and on another Mac's alike. The pane keeps one
`LogPaneModel`, and `RightTerminalView` calls its `show` whenever the selection or the
section's store changes, and on every Open log (`PaneRouter.logOpens`): it stops the
feed it held and starts a `LogFeed` from the
package for the new ref (`store.log(of:)`), which subscribes to the log on the control
channel (`log.subscribe`). The same ref on the same store keeps its feed, unless that
feed is dead (`gone`, or refused with an `error`): Open log on it again then tries a
fresh feed; a selection
that is no log shows none and so unsubscribes; a section whose store was replaced (an
edited connection) gets a new feed. `ProcessLogView` draws that feed and reads no
supervisor and no `ProjectStore`.

What it draws, in order: "Process not found" when the feed is `gone`, which is
reachable by removing the workspace or editing the job out of `wietty.json` while its
log is up (at once for a process that is not running, and when it stops for one that
was, which is kept as an orphan until then); the serving Mac's own words when it
refused the subscription (the feed's `error`, the ninth subscription of one
connection); a small progress indicator while the feed is `loading` with no lines yet;
and otherwise the lines.

```
┌────────────────────────────────────────────────────────────────────┐
│ > project@0.0.0 dev                                                │
│ > vite                                                             │
│                                                                    │
│   VITE v5.0.0  ready in 320 ms                                     │
│   ➜  Local:   http://localhost:5173/                               │
│ [new lines keep appearing here, the view auto-scrolls to the end]  │
└────────────────────────────────────────────────────────────────────┘
```

The workspace's name is `NavBarView`'s, above the pane; the view has no title of its own.

The body is a scrollable, monospaced, read-only view of the process log, one
selectable `Text` per line inside a `LazyVStack`, with a `ScrollViewReader` jumping
to a hidden bottom anchor whenever new output is appended (keyed on the number of the
last line, not the current line count, so it keeps following the tail after the
log hits its cap and the count stops climbing). It is one row per line,
not a single `Text` of the whole joined buffer, because a lone selectable `Text`
lays out in O(content size) synchronously on the main thread and froze the app on a
large log. The lazy stack only lays out the rows on screen. The trade-off is that a
text selection no longer spans lines, it is per row.

Rows come from the feed's `lines` and are keyed by each line's number (`LogFeedLine.id`),
which the line keeps for the life of the job on the serving Mac and which goes on
counting across a clear, not by its array index. Once the log reaches its line
cap it trims the oldest lines from the front on every append, and an index-based key
would then shift under every surviving row, so SwiftUI would re-diff and re-lay out
the whole list on each append. That was a second freeze, in lazy-stack layout rather
than in a single `Text`. The stable id lets it add and drop only the rows that
changed. The serving Mac's `ProcessLogBuffer` also caps each line's length (not just the
line count) and treats a bare carriage return as an in-place overwrite, so
progress-bar output cannot grow one line without bound.

### Who gets the surplus, and where the divider is

The split is not an `HSplitView`, and the reason is behavioural. `HSplitView`
handed a widened window to the **sidebar**, so making the window bigger made the
workspace list bigger and left the terminal pinned at its 480 point minimum, and
it offers neither a binding nor an autosave name, so the divider forgot where the
user put it on every relaunch. It is a `GeometryReader` around an `HStack` now:
the sidebar carries an explicit width, so the pane is the only flexible half and
absorbs every resize, and the width is a number the app owns and can persist.

Three pieces, each with one job. `SidebarWidth` is the arithmetic (the 240 point
sidebar floor, the 480 point pane floor, the 6 points the divider occupies, the
320 point default, and the clamp), `SidebarDivider` is the hit area, the resize
cursor and the drag, and `UIPreferences.sidebarWidth` is the persisted value, written
to the window's own settings file, `frontend` beside `config`, under `sidebar-width`
(see settings-storage.md). The
live width while a drag is running is `@State` in `ContentView`, and the preference is
written once, on release, so one drag is one file write rather than one per frame.
That state starts nil and falls
back to the preference, which is what makes the first frame after a launch the stored
width rather than the default.

Measured in a running window: a stored width of 320 gives halves of 320 and 774
in an 1100 point window and 320 and 1274 in a 1600 point one, so widening moves
only the pane. Dragging right stops at 914 in a 1400 point window, where the pane
is exactly 480, and dragging left stops at 240.

The pane also has to ask for the whole height of the window
(`.frame(minWidth: SidebarWidth.paneMinimum, minHeight: SidebarWidth.paneMinimumHeight, maxHeight: .infinity)`),
and that is a requirement rather than a preference. Only one thing here ever asks
for the whole height on its own: the attached surface, because `SurfaceContainer`
is an `NSViewRepresentable` and so has no ideal size. Both placeholders ask for
their content instead, and under the previous `HSplitView` that made the whole
split view 240 points tall (the pane's minimum), sitting at the bottom of the
window, since an AppKit view laid out short of its superview keeps its bottom left
origin. The sidebar cannot carry that greed instead: it sizes itself from its own
content, which is what keeps the workspace list from stretching.

The window's own minimum has to be restated on the split
(`.frame(minWidth: SidebarWidth.windowMinimumWidth, minHeight: SidebarWidth.windowMinimumHeight)`,
so 726 by 292 of content: the pane's 240, `NavBarView` and its divider, and
`StatusBarView` and its divider). A
`GeometryReader` answers with whatever size it is offered and never reports what
its content needs, so unlike `HSplitView`'s arranged subviews it does not carry the
two halves' minimums up to the window. Without that line the window had no minimum
at all (measured `contentMin` of `0.0x32.0`), and at 500 points the terminal ran 226
points off the right edge while the sidebar's content was squeezed under its own
240.

The default window size is 1100 by 760 for the same reason: 300 points would be
narrower than the two halves' own minimums (240 and 480) and a window that opened
at it would be clamped to the smallest terminal the pane allows. A window the user
has already sized keeps its saved frame.

## The sidebar

The sidebar is a vertical scroll view made of one **Local** section followed
by one **Remote** section per connection in `remoteConnections.connections`
(each backed by a running `WorkspaceStore` from `remoteWorkspaces.stores`, a
`WorkspaceStoresController`).
Every section is rendered by `WorkspaceSectionView`, which reads its store's
`state` and `workspaces` in its body. The Local section is one too
(`WorkspaceSectionView.Place.local`): its store is `localWorkspaces`, a
`WorkspaceStore` the app makes on `LocalControlLink`, the control channel of this
Mac's own server over its Unix socket (`WorkspaceStore.local`). `ContentView` starts
it once `ServerRuntime` has found the server or launched it, or given up. Its
processes, tests, checks and config come from the store's `jobs` and `config` parts,
as in every section. What only the window knows (the header, the pane's selection and
the Start Server offer) reaches the section beside the store, as a `LocalSection`. A
card's collapse and the order of the
cards are the channel's, in every section: the card draws `Workspace.collapsed`, and
a drop is one `workspace.move`. The store and the controller are
`@Observable`, so the section is drawn again for every state the store is sent,
and each card is built so that it stays as it is when only a title, a run state
or a bell changed (`WorkspaceCardView.md`).
Each section starts with a `SidebarSectionHeaderView` and, unless collapsed
(`sections: SectionCollapseState`, keyed `"local"` / `"remote-<connection id>"`,
and for the Local section resolved by `LocalSectionHeader`),
lists one `WorkspaceCardView` per workspace with a `Divider` between cards. Every
section whose store manages its workspaces (`WorkspaceStore.supportsManagement`,
true once a `groups` part arrived) has drag to reorder and the trailing drop zone,
this Mac's own and another Mac's alike; a section of a Mac of 2.1.0 has neither. A
management request that fails (rename, reset, group, remove, move, collapse) shows
its message under the header, with the server's words and a dismiss button
(`SectionRequests.message`); a `not-found` shows nothing, since the state already
shows what another client changed. A
section shows a status line in place of cards whenever its store isn't
`.connected`. For a Remote section (`WorkspaceSectionView.statusText`):

| State of the store | Line |
| --- | --- |
| connecting | Connecting… |
| unreachable | Unreachable. Retrying… |
| unauthorized | Unauthorized: check the connection's token. |
| incompatible, the other Mac has no control channel | Incompatible: Home Mac has no control channel, and this Mac speaks version 1 of it. Update Wietty on Home Mac. |
| incompatible, the other Mac is newer | Incompatible: Home Mac speaks version 2 of the control channel, and this Mac version 1. Update Wietty on this Mac. |
| incompatible, the other Mac is older | Incompatible: Home Mac speaks version 1 of the control channel, and this Mac version 2. Update Wietty on Home Mac. |

The Local section (`WorkspaceSectionView.localStatusText`) has no line while its
store is connecting: it is empty, with no card and no drop zone, until the first
state arrives, which at launch is a moment. Every other state it says, because a
local store that stays without its core is a fault worth seeing:

| State of the local store | Line |
| --- | --- |
| connecting | (nothing, and no cards) |
| unreachable | Unreachable. Retrying… |
| incompatible | Incompatible: Wietty's core speaks version 2 of the control channel, and this window version 1. Quit Wietty and open it again. |
| unreachable or unauthorized, with a start offer | The server was stopped. / The server stopped unexpectedly. / The server is not running. (and Start Server under it) |

The local store has no probe, so a link that closes makes it unreachable at once,
and it asks for another link every second (`LocalWorkspaces.retryDelay`) until it
has one. It never becomes unauthorized: the socket has no token. Its requests are
given 15 seconds, as a store of another Mac gives.

A running row of a remote card has the three hover buttons a local row has (stop,
restart, trash), wired to the store's `stop(terminal:)`, `restart(terminal:)` and
`close(terminal:)`. Every remote action is awaited. While one is, that
connection's cards are disabled and its header shows a small spinner after the
title (see "Overlays and alerts"). An action the other Mac refuses, or that gets
no answer, is shown in the window's alert. There is no caption under a section.

Every section's cards are filtered by its own selected group, this Mac's and
another's alike. The groups and the selection are the server's (`groups` part of the
state, D3), so a section reads them from its store: the section draws the workspaces
of its store whose `group` is the store's `groups.selected`, in the order they were
served (`WorkspaceSectionView.shown(_:groups:)`, through
`WorkspaceGroupMenu.visibleIds(_:selected:)`). Under "All" (`selected` nil) every
workspace shows; with a group selected only the workspaces filed under it do, an
unfiled workspace shows only under "All", and a group with no workspaces leaves the
section empty under its header. A section of a Mac of 2.1.0 has no `groups` part, so
it has no picker and no filter. The selection is shared by every viewer of that Mac:
choosing a group on one Mac's section filters that section on every client, the iPad
included. The shown list is computed once so the `Divider` between cards tests
against the last card actually drawn rather than the last in the full list. The
filter only hides rows: it removes nothing, so a hidden workspace's terminal keeps
running and, since the pane's selection is tracked apart from the sidebar list (see
"What the pane shows"), filtering away the card whose terminal is on screen leaves the
terminal up.

The group picker (`SectionGroupPicker`) sits in each header after the title, in every
section whose store manages (`WorkspaceSectionView.groupItems(of:)` is nil otherwise).
It is a menu labelled with the selected group, or "All":

```
  ▾ Office Mac   Work ⌄                  ( ⟳ )  ( - )  ( + )
                ┌──────────────────┐
                │   All            │   group.select with no group
                │ ✓ Work           │   group.select with the group
                │   Private        │
                │ ──────────────── │
                │ Manage groups…   │   opens ManageGroupsSheet → ManageGroupsSheet.md
                └──────────────────┘
```

Choosing an entry is one `group.select` on the section's store
(`WorkspaceManagement.selectGroup`, through `SectionGroupActions`, which `ContentView`
builds per section); the label and the filter follow once the state answers. A failure
is the section's message under the header. Manage groups… opens the groups sheet for
that section (`ManageGroupsPresentation`, a `.sheet` on the window). The `+` that adds
a workspace to the section is a button of the header too, beside the connection's,
drawn only where the store manages (`WorkspaceSectionView.addButtons`). It opens
`DirectoryBrowserView` as a sheet (`DirectoryBrowserPresentation`) on a
`DirectoryBrowserModel(store:)` of that section, so the folders browsed are the
section's server's, this Mac's included. The card menu's Add workspace… on this
Mac's cards opens the same sheet. The system's open panel is gone. The Local header holds the picker also with no
connection configured: it is then drawn untitled, with no chevron, the picker alone in
the row.

The Local header's title is the one thing that comes and goes. It exists to tell
this Mac's workspaces apart from a connection's, so with no connection configured
there is no second section, the word and its chevron say nothing, and the header
is drawn untitled, holding only the group picker and the `+` (both where the store
manages and the store is connected: a dropped store keeps its groups, and neither is drawn
while the server is gone), or not at all while the local store has no `groups` part yet. The refresh
button is not in the header at all, it lives in `SidebarTopBar`. Losing the chevron
loses the only way to expand the section, so a collapse stored under `"local"` is
ignored while the title is hidden rather than obeyed, and honoured again as soon
as a connection puts the chevron back. `LocalSectionHeader.resolve` decides both
halves and `LocalSectionHeaderTests` asserts them, because a stored collapse with
nothing on screen to undo it would hide every workspace. The drawing below has two
connections, so it shows the titled form; the window at the top of this file has
none, so it shows the other one.

```
┌───────────────────────────────────────────────────────────────────┐
│ ▾ Local  All ⌄                                                ( + ) │  SidebarSectionHeaderView
├───────────────────────────────────────────────────────────────────┤
│ ▾ laravel-test                                                      │  WorkspaceCardView
│                                           origin/develop     ↑1 ↓0 │
│                                  origin/feature/issue-15     ↑1 ↓0 │
│   (Issue #15)  (PR #16)                                             │
│   1 failing, 1 successfull checks                                   │
│   │  > Terminal 1                                                   │
│   │  ✦ Claude Code                                                  │
│ ································· Divider ·························· │
│ ▸ api-service                                                       │  WorkspaceCardView (collapsed)
│                                                                     │
│                       (drop zone: drag a card here to move to end)  │
├───────────────────────────────────────────────────────────────────┤
│ ▾ Office Mac  Work ⌄  ◌                       ( ⟳ )  ( - )  ( + )  │  SidebarSectionHeaderView (remote)
├───────────────────────────────────────────────────────────────────┤
│ ⚠ A name cannot be empty.                                        ✕   │  SectionRequests.message
│ ▾ web-app                                                           │  WorkspaceCardView (remote)
│                                           origin/develop     ↑3 ↓0 │
│   2                                          origin/main     ↑0 ↓2 │
│   │  > Terminal 1                                                   │
│                                                                     │
│                       (drop zone: drag a card here to move to end)  │
├───────────────────────────────────────────────────────────────────┤
│ ▾ Home Mac                                           ( ⟳ )  ( - )  │
│   Unreachable. Retrying…                                            │
├───────────────────────────────────────────────────────────────────┤
│ ▾ Old Mac                                            ( ⟳ )  ( - )  │
│   Incompatible: Old Mac has no control channel, and this Mac        │
│   speaks version 1 of it. Update Wietty on Old Mac.                 │
└───────────────────────────────────────────────────────────────────┘
```

`All ⌄` and `Work ⌄` are the group pickers, drawn once a section's store holds a
`groups` part. Home Mac has not been reached and Old Mac has no control channel, so
neither header has one, as a Mac of 2.1.0 would have none. The `◌` after the picker is the spinner of an awaited action, there only while
one is. The remote card shows what a local one shows of git: the uncommitted count
(`2`) and the ahead and behind rows under the names of the refs they are counted
against.

Legend:

- Bells: `task` makes a `ControlEventRouter` and has it read the events of the local
  store, and of every connection's store as the controller makes them (followed again
  on each change of `remoteWorkspaces.stores`): a bell, a message a program sends with
  `OSC 9` or `OSC 777`, and a program's `OSC 7501` status becoming blocked, done or
  failed (posted only when Settings › Notifications picks that as the source), each
  posted through `BellNotifier`, and `attention_cleared`, which withdraws a banner.
  The local store's `show_terminal` (MCP's) selects its row. `task` also wires
  `bells.onTap` back to `showBell(_:)`,
  which brings this window forward and then takes the same path a row click does. The 🔔 on a row is
  unrelated plumbing (the row's `needs_attention` from its section's state) and shows with or without notification
  permission. See `../notifications.md`.
- `SidebarSectionHeaderView`: one per section, title, chevron, the group picker
  (`groupPicker`, where the store manages), and trailing icon buttons. The Local
  header has only the `+` that adds a workspace (where the store manages), as a
  remote header has (where the store manages): refresh git status is in `SidebarTopBar`, and with no connection
  configured the Local header is drawn untitled with the picker and the `+`, or not at all before the first
  `groups` part.
  Remote: reconnect (`store.stop(); store.start()`), remove connection
  (`remoteConnections.remove(id:)` then `remoteWorkspaces.sync()`).
  See `SidebarSectionHeaderView`.
- `WorkspaceCardView`: one per project, expanded or collapsed. See
  `WorkspaceCardView.md`. Remote cards are fed from
  `WorkspaceStore.workspaces`, which are the control channel's models (`Workspace`,
  `TerminalRow`, `GitState`) as the other Mac sent them, with nothing mapped in
  between. Each remote card gets a `liveRow` that looks its row up by id in the
  store's current `workspaces` (`WorkspaceSectionView.liveRow`), and
  `actingOn` the store, and its entry of the store's `jobs` part, which it draws
  its processes, tests, checks and `!` marker from, as a local card does. Its config actions (Edit
  workspace…, Enable config sync, the ⟳ and the approval marker) are requests on the connection's
  store (`ConfigActions`), kept only where that store has a `config` part, as for every section. The
  processes, tests and checks are requests too (`actions.jobs`, made by `JobActions.make` on the
  section's store and its `SectionRequests`, for the local section and every remote one), kept only
  where the store has a `jobs` part
  (`withJobs(of:)`, asked by the section when it builds a card). Rename, an
  agent of the other Mac and a prompt template do exist, as requests like the rest.
  So does the management of the workspace (Rename workspace…, Reset name, Group,
  Remove, set on every section's actions by `withManagement`), offered by a card
  only where its store manages (`WorkspaceCardActions.canManage`). Each is a request
  on the section's store through `WorkspaceManagement`, and `ProjectStore` is not
  called for any of them, the Local section's included. Local cards get the same
  models the same way, from the local store's `workspaces`, with the same `liveRow`
  and `actingOn`, their jobs from the local store's `jobs` part, and their config
  (its markers and Enable config sync) from its `config` part, as every section's
  (`ConfigActions`, requests on the section's store, set for every section and kept
  where the store has a `config` part). Tapping a remote
  terminal row (`actions.activate`, built by `remoteActions` with
  `SectionActions.selecting`) goes one of two ways (`RowTap.rule`). A row whose
  `running` is true and whose `session` is not empty is selected at once, through
  `router.show(_:local:)`, which makes a row of another Mac the override
  (`.remote(RowAddress(source: .connection(id), terminal:))`),
  and `WorkspaceStore.activate(terminal:)` is sent after it. Any other row has
  nothing to show yet, so the activation is awaited, which makes the serving Mac open
  a session for the row, and the row is selected when it has answered. What is
  selected is the row, never a session, so no answer has to name one for the pane. A
  failed activation shows the reason in the window's alert, so a tap is never simply
  ignored. Opening a terminal or Claude from a remote card selects the row the answer
  names. Both selections after an answer are dropped when the user has selected
  something else meanwhile. See "What the pane shows" above.
  `WorkspaceSectionView` is also given `selectedRow`, the id of the connection's row
  the pane shows, so a remote row is marked exactly like a local one, and stays marked
  through a restart.
  Tapping a local terminal row (`actions.activate`, built by `localActions` with
  `SectionActions.local`) sends `WorkspaceStore.activate(terminal:)` on the local
  store, so the core opens the terminal if it was gone and starts an agent that had
  stopped. The channel shows nothing on the Mac that serves, so the window does it,
  by the rules of a remote row and through the same function
  (`SectionActions.selecting`, with the local section as the source): a row with a
  running session is selected at once, which also takes away whatever covers the
  terminal, and any other row when its activation has answered. Opening a terminal or
  Claude from a local card selects the row the answer names. Restarting a row selects
  nothing: a row on screen stays on screen with its new session, and a row that is not
  on screen is restarted where it is. A selection after an answer is dropped when the
  user has selected something else meanwhile. A local selection is a row
  (`TerminalSelection.row`), marked in the card by its id. When the row on screen is
  closed, by anyone, the window picks the row that takes its place
  (`SelectionAfterRemoval`).
- `Divider`: drawn between cards, not after the last one, in both Local and
  Remote sections.
- Drop zone: a `Color.clear` region at the bottom of a section that manages its
  workspaces, which accepts a dragged card to move it to the end. A section of a Mac
  of 2.1.0 has none, and its cards are not draggable.
- Drop indicator: while a card is dragged, a thin accent insertion line
  (`WorkspaceInsertionIndicator`) shows where it will land. Each card's
  `dropDestination` reports its `isTargeted` state into `dropTarget`
  (`WorkspaceDropTarget`, `@State` of the section), and the line is overlaid at that
  card's top edge, since a drop on a card moves the dragged one before it.
  The trailing drop zone gets the same treatment for "drop at the end", drawing the
  line after the last card. The indicator is overlaid (its opacity toggled) rather
  than inserted into the layout, so it appears and clears without shifting the cards.
  `isTargeted` only moves this `@State`; the request is made once, in the drop
  `action` on release (`SectionActions.moveWorkspace`, `workspace.move` with the card
  dropped on as `before`, or none for the end), so one reorder is one request. The
  cards move when the state that follows arrives. A card of another section dropped
  here names a workspace this store does not have, so the drop is refused
  (`WorkspaceSectionView.droppedWorkspace`), the card goes back, and nothing is sent. `WorkspaceDropTargetTests`
  covers where the line sits.
- `minWidth: 240`: the sidebar has a minimum width. It is also
  `SidebarWidth.minimum`, the floor a divider drag stops at, since the outer
  explicit width never goes below it.
- Collapse state of a section's chevron lives in one `SectionCollapseState`, held
  as `@State` in `ContentView` and backed by `UserDefaults`, so it survives a
  relaunch. It is this Mac's own preference. A section is stored under `"local"` or
  `"remote-<connectionId>"` and is overruled for the Local section while its header
  has no chevron. A card's collapse is not there: it is the serving Mac's, shared by
  every viewer. The card draws `Workspace.collapsed` from its store, and its chevron
  sends `workspace.set_collapsed` with the opposite (`SectionActions.toggleWorkspaceCollapsed`),
  with nothing drawn ahead of the state that answers. A card of a Mac of 2.1.0 is
  drawn expanded with no chevron, and its header takes no tap
  (`WorkspaceCardView.isCollapsible`). A failure of a request made on a store that
  was replaced since (an edited connection) is not shown in the new section. Entries this map once kept for remote
  cards are dropped when it is read.

## Overlays and alerts

The sidebar is disabled and shows a small `ProgressView` while a local action is
under way (`sidebarIsBusy`): one of the Local section's nine awaited requests
(`localBusy`, a `SectionBusy` as a connection has one). The modifiers
sit on the sidebar rather than on the window, so the pane beside it is left
alone. The refresh of git state in the top bar is a request on the local store too
(`WorkspaceStore.refreshGit`). The core answers it as soon as the refresh has been
started, so nothing is busy while the refresh runs, a terminal action made meanwhile
does not wait for it, and the cards change as the states come in. No view shows that
a refresh is under way, and none did before.

A tapped notification for a local row first waits for the local store's first state, or
for that store to say it cannot connect (`BellTap.firstState`). One that arrives while a
local action is awaited then waits for that action to end and activates its row as the
local store's state has it (`SectionBusy.whenIdle`); a row that state lacks is gone, and
the tap does nothing. Any
other tap on a busy section does nothing at all.

An action of a remote section does not disable the sidebar. Each connection has its own
state (`SectionBusy`, kept per connection in `SectionBusyStates`): while one of
its requests is awaited, that connection's cards are disabled and its header
shows a small `ProgressView` after the title. The Local section and every other
connection stay usable, and so do that header's Reconnect and Remove, which are
the way out of a Mac that does not answer (a request is given up on after 15
seconds). A second press while one is awaited is not started. The stopped screen
of that connection's terminal draws its Restart disabled meanwhile. The states are
made and forgotten as connections come and go (`SectionBusyStates.keep`), never
while a view is drawn.

A row selected after an awaited answer (a tap on a row with no running session, or
an open) is selected only if the pane still shows what it showed when the action was
started (`RemoteActivation.shows`). A revival can take
seconds, and the rest of the sidebar stays usable meanwhile, so a user who has
selected something else by then keeps it. The row is started all the same.

`ContentView` also hosts six alerts. The error alert is the one alert for the
window's own sentence, its one question, the server's notices and a failed action
(`ActionAlert`); the
management of a workspace is not one of those, and says a failure in its section
instead (`SectionRequests`). The window's own sentence (`WindowNotice`) is libghostty's
setup error or "Select a terminal first, then pick a prompt template.", held in the
frontend and sent nowhere. A notice is one of the server's failures that nobody waits
for (a settings file unreadable at launch, a save that failed, a `wietty.json` that
could not be rewritten), read from the local section's store (its `notices` part, which
only the local socket sends; while that store has none, there are no notices to show).
Both are a sentence, drawn as the title alone, as before. An action that
has a method throws, in the Local section as in a remote one: open terminal, open
Claude, open an agent, activate, restart, stop, close, rename, type text, and the
refresh of git state. It is drawn
with a title that says what was tried, and on which connection when it was another
Mac's, and under it the reason in the words it came with:
the serving Mac's for its own errors, the store's for a request that got no answer
or lost its connection. They are shown one at a time, in this order: the window's
own sentence, the window's question (`WindowNotice.choice`, below), the oldest notice
this window has not dismissed, then the failed action (`ActionAlert.shown`). Each is
shown once the ones before it have been dismissed: an alert is dismissed by the alert
it was (`ActionAlert.afterDismissing`), because one press of a button dismisses twice,
and the second must not take the alert that waited. The
two halves of a press (the button, and `isPresented` set to false) are paired by
`PresentedAlert`, so the second does nothing even when the next alert was put up
between them. OK on
the window's sentence or a failure empties it. OK on a notice adds its id to the
window's dismissed set and sends `notice.dismiss` once, through the local section's
`SectionRequests` with no banner for a refusal. A notice whose dismissal is slow or
refused stays in the state, but its id stays dismissed, so the same alert does not come
up again; the set drops every id the state no longer lists (`ActionAlert.pruned`). One
failed action waits at most: a second one that fails before the first was shown takes
its place.

The window's question is the one variant with two buttons. It asks about a server from
another build of Wietty (`ServerMismatch`), most often an older server still running
after an update. It is asked once the local store is connected, from the build the
`settings` part names (`server.build`) against the window's own (`BuildIdentity.current`),
when `ServerMismatch.asks` says so: never for a server that names no build, never when
either identity is not known (`BuildIdentity.isKnown`), never for this window's build or
one kept. Its sentence counts the terminals a restart closes, the rows with a session that
has not ended (`ServerMismatch.openTerminals`), and with none it is the first sentence
alone. A question about a build that is no longer the server's (one restarted by other
means) is taken back.

```
┌──────────────────────────────────────────────┐
│ The server is from another build of Wietty.  │
│ Restarting it closes 3 terminals.            │
│                                              │
│                [ Restart Server ] [  Keep  ] │
└──────────────────────────────────────────────┘
  (windowNotice.choice != nil, and no window sentence before it)
```

Keep is marked as the default action (`.keyboardShortcut(.defaultAction)`) and the cancel
action (`role: .cancel`), and Restart Server as the destructive one. Which key reaches which
button is SwiftUI's, and only a look at the running app shows it. Keep remembers the build in memory (`keptBuilds`) until the app
quits, and nothing is written. Restart Server runs `ServerControl.restart`: `server.stop`
on the local store, a wait of at most five seconds in all for the old server to go, then
this app's own is found or launched (`ServerRuntime.findOrLaunch`) and the local store is
started on it. It ends every managed process, test and check as well as every terminal,
though the sentence counts terminals only. A refusal, an old server that does not go, or a new one that does not come
up is the window's sentence (the refusal's words, else "Could not start the server."),
and nothing is tried again. A restarted server has this window's build, so the question
does not come back. Either button is one press as OK is, paired by `PresentedAlert`, and
what waited behind the question (a notice, a failure) is shown after it.

No alert is raised for a failure the user brought about themselves
(`ActionAlert.reports`): an action that was under way when its connection was
removed or edited, or when its header's Reconnect was pressed, ends with a lost
connection and nothing is said.

```
┌──────────────────────────────┐        ┌──────────────────────────────┐
│ Rename terminal              │        │ <error message>              │
│                              │        │                              │
│  [ Name________________ ]    │        │                    [  OK  ]  │
│                              │        └──────────────────────────────┘
│        [ Cancel ] [ Rename ] │          (ActionAlert.shown)
└──────────────────────────────┘
  (renameTarget != nil)
```

The rename dialog is what "Rename" in a terminal row's menu opens, in any section. Its
field is pre-filled with the row's label, which for a terminal row is the stored name.
Confirming sends the section's `rename` request (`terminal.rename`), and a failure
is said by the action alert below, naming the section.

```
┌────────────────────────────────────────┐
│ Could not restart the terminal on      │
│ Office Mac                             │
│                                        │
│ No terminal has that id.               │
│                                        │
│                               [  OK  ] │
└────────────────────────────────────────┘
  (actionFailure != nil: an awaited action threw)

┌────────────────────────────────────────┐
│ Rename workspace                       │
│                                        │
│ The folder on disk keeps its own name. │
│ Clear the field to go back to that     │
│ name, or to the one in this            │
│ workspace's wietty.json.               │
│                                        │
│  [ Name______________________ ]        │
│                                        │
│                  [ Cancel ] [ Rename ] │
└────────────────────────────────────────┘
  (workspaceRenameTarget != nil)

┌────────────────────────────────────────┐
│ Remove “api-service”?                  │
│                                        │
│ Its 2 running terminals are closed.    │
│ Its folder on disk is left as it is.   │
│                                        │
│                  [ Cancel ] [ Remove ] │
└────────────────────────────────────────┘
  (workspaceRemoval != nil)

┌────────────────────────────────────────┐
│ New group                              │
│                                        │
│ The workspace is put in the new group. │
│                                        │
│  [ Name______________________ ]        │
│                                        │
│                  [ Cancel ] [ Create ] │
└────────────────────────────────────────┘
  (newGroupTarget != nil)

┌────────────────────────────────────────┐
│ Arguments for Codex                    │
│                                        │
│ Typed after the agent's command. Clear │
│ the field to run it with no arguments  │
│ at all.                                │
│                                        │
│  [ --model o3________________ ]        │
│                                        │
│                     [ Cancel ] [ Add ] │
└────────────────────────────────────────┘
  (agentArgumentsTarget != nil)
```

The arguments dialog is what "Add Agent with args" opens, after the agent has been
picked from the submenu (`WorkspaceCardView.md`). Its field is pre-filled with that
agent's default arguments, so the user edits rather than retypes, and so clearing
the field is visibly the way to run the agent bare: what is typed replaces the
defaults rather than being appended to them. Confirming starts the row through the
`openAgent` request of the section the card belongs to (`terminal.open` with the
agent's id and the typed arguments), exactly as the plain "Add Agent" item does with
the defaults, for this Mac's section and for another Mac's alike. `ContentView` holds
the dialog's state, `agentArgumentsTarget` (the section, the agent and the workspace)
and `agentArgumentsText`, which is why this alert lives here rather than on the card.

The workspace rename dialog is opened from the workspace header's context menu
(`WorkspaceCardView.md` covers which cards offer the item at all). Its field is
pre-filled with the name the workspace shows now, so the user edits rather than
retypes, and so clearing the field is visibly the way to undo a rename.
`ContentView` holds both halves of its state, `workspaceRenameTarget` (the section
and the workspace's id) and `workspaceRenameText`, which is why the alert lives here
rather than on the card. It is the same dialog for a workspace of this Mac and of
another.

Confirming sends `workspace.rename` on the section's store
(`WorkspaceManagement.rename`) with the typed name trimmed. An empty or blank name
is sent as no name, which resets it, as "Reset name" in the card's menu does: the
only way back to whatever the workspace would be called without it, the `name` in
its `wietty.json` if it has one, otherwise its folder. The serving Mac keeps the name
and never writes it to the workspace's config file, because renaming must not change
a file inside the user's git working tree as a side effect. The card and
`NavBarView` show the result when the state carries it.

"Remove" in the card's menu asks first (`workspaceRemoval`, a `WorkspaceRemoval`
made from the store's state when the item is picked): the workspace's name, and how
many of its rows are running, since they are closed with it. Confirming sends
`workspace.delete` on the section's store; Cancel sends nothing.

"New group…" in the card's Group submenu asks a name (`newGroupTarget`,
`newGroupText`). Confirming sends `group.create` with it, and then `workspace.set_group`
with the id the server answered, so the workspace lands in the new group
(`WorkspaceManagement.createGroup`). A name the server refuses is the section's
message, and the workspace stays where it was.

The error alert can appear on launch, before the user has clicked anything: a notice
the server raised at launch (an unreadable settings file), and the window's own
sentence, which the `.task` sets (`WindowNotice.atLaunch`): `terminals.setupError`,
which is libghostty or the bundled helper failing to start, and the window's settings
file that could not be read, joined by a blank line. A server that did not come up
(`runtime.failure`, "Could not start the server.") is known only once `runtime.start`
has waited for it, up to 5 seconds: an `onChange` of it joins it to the sentence still
shown (`WindowNotice.serverFailed`). Under a test host nothing is launched and this
never appears. The local stream socket that every pane connects to failing to bind is the
server's, and arrives with the local store's `settings` (`server.setupError`) after
the launch: an `onChange` of it sets the window's sentence once when it arrives, when
it is what `terminals.setupError` says (no failure of the window's own comes first). It is
keyed on the error only while the store is connected (`terminals.setupError` reads nothing of a
server that is gone, and `settings` arrives before the state connects the store), and said once
per error, so a reconnect does not say it again.
There is nothing to fall back to, so that message is all the user gets and it has to
say what they can do about it.

Alongside the six alerts, `ContentView` hosts four sheets. Two are the section's management: Manage groups… (`ManageGroupsSheet`, see `ManageGroupsSheet.md`) and the `+`'s folder browser (`DirectoryBrowserView`, see `DirectoryBrowserView.md`). The other two follow. `ConfigApprovalView`, on
`approvalAsked` (a `WorkspaceAddress`: the section and the workspace), asks whether the
shell lines in a workspace's `wietty.json` may run, for a workspace of any section. It
is up while `ConfigApproval.content` of the asked address is not nil, read from that
section's store (its `config` part and workspaces), and its host (`ConfigApprovalPresenter`, a modifier, with `ConfigApprovalSheet`)
reads the store in its own body, not the window's, so the lines follow what still waits. It opens when a
card's marker is pressed, by itself after a ⟳ or an Enable config sync of this window
succeeded and left lines waiting (`ConfigActions`, through `askApproval`, taken only while
nothing is asked and no other sheet or alert is up, `ConfigApproval.asked(after:)`), and by itself after the folder browser has closed on an add
whose answer says `needs_approval` (`approvalAfterBrowser`, assigned in the browser
sheet's `onDismiss`, and only if there is still something to ask, from the browser that is
still current); never at launch, and `approvalAsked` is never left set while its content is nil. A sheet rather than an alert because the commands
are the whole question and an alert gives a list of shell lines no room. Allow sends
`config.approve` with the lines shown; Not now, and closing the sheet any other way,
sends nothing and remembers nothing. See `ConfigApprovalView.md`.

The fourth sheet is `PromptTemplatePickerView`, on
`promptTemplatePresentation.isPresented` (opened by ⌘P and the app menu item above).
It reloads the templates as it appears, and its `onInject` calls
`ContentView.injectTemplate`, which writes the rendered prompt to the
row the pane shows, of any section, through that section's `sendText` (`terminal.send`) on
`TemplateTarget.row`, with no trailing newline so the cursor is left in the prompt. With no
row shown it reports through the window's own sentence (`WindowNotice`) rather than dropping the text. See `PromptTemplatePickerView.md`.

The view holds no `ProjectStore` and no core object, and is handed none: the core
runs in `wietty-server`, a process of its own, which `ServerRuntime` finds or
launches, and no file of the frontend names a core type (`FrontendBoundaryTests`).
The `.task` runs the window's own steps first (the memory monitor, the setup error as
the window's own sentence, `terminals.setupError`, which says libghostty or the
helper, then the window's settings failure, and the wiring of typed keys, pane closes
and the stores' events), then awaits `runtime.start(panes:)`, which makes the quit
teardown once, probes the server's control socket, launches the server when nothing
answers and waits for it (every 50 ms, at most 5 seconds), and then calls
`whenControlIsUp`, which starts `localWorkspaces`, also when no server came up. The
server runs its own launch (the periodic refresh, `clearDeadSessions()`, the session
monitor, then its servers) in its process. Clearing the dead sessions raises no
notice: a PTY cannot survive the server that spawned it, so a `gt:` session id is dead
on every start of a server, and a notice for that every time would be noise rather
than news. The rows survive; only the ids
this build could have minted are cleared. See `ProjectStore.clearDeadSessions()`.

Update related alerts are added separately by `UpdateAlertModifier`. See
`UpdateAlertModifier.md`.
