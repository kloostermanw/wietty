# NavBarView

ASCII reference layout for `NavBarView`, the bar across the top of the window's
right half, kept in sync with the SwiftUI view so the intended structure stays
readable without running the app.

## Where it sits

In the right column only. The window is a row of three (sidebar, `SidebarDivider`,
right column), and the bar is the first row of that third part, with a `Divider`
between it and the pane. Nothing of it is above the sidebar.

It is also the window's title bar, or the right half of it. The window is
`.hiddenTitleBar` and `ContentView` lets its content run up under that strip
(`ignoresSafeArea(.container, edges: .top)`), so the traffic lights sit in the same
28 point row as this bar and `SidebarTopBar`, the sidebar's half, which holds the
refresh button. `TitleBarRow.swift` holds both halves' shared parts: the
button (`TitleBarButton`) and `WindowDragArea`, the background of both bars. With the
content covering the title bar nothing of AppKit's is under the pointer there, so
the drag area is what moves the window, and a double click on it does what System
Settings › Desktop & Dock says a title bar double click does. The title text is not
a hit target, so a drag that starts on it moves the window too.
`LocalSectionHeaderTests` asserts the two halves are one height.

```
┌───────────────────────────────────────────────────────────┐
│ ● ● ●          ⟳        │ Office Mac / web-app          ⚙ │  SidebarTopBar, NavBarView, 28 points
│                         │─────────────────────────────────│  Divider
│ ▾ Local                 │                                 │
│ ▾ genotool              │                                 │
│   │  > Terminal 1       │ > implement the parser          │
│   │  ✦ Claude Code      │ ⏺ Reading files…                │  RightTerminalView
│ ▸ genotool-admin        │ █                               │
└─────────────────────────┴─────────────────────────────────┘
```

It is always present, including when nothing is selected, in which case it is
empty. A bar that appeared and disappeared would move the whole pane height with
it, so the terminal underneath would jump every time a selection was cleared.

Its height is `NavBarView.height` (28 points) and it is part of the window's
minimum: `SidebarWidth.windowMinimumHeight` is the pane's own floor plus the bar
plus the divider, plus `StatusBarView` and its divider (see `StatusBarView.md`). Leaving it out would squeeze the pane exactly one bar below its
minimum, which is the same arithmetic mistake `SidebarWidth.dividerWidth` exists to
prevent horizontally.

## What it says

The workspace whatever the pane is showing belongs to, or `Settings` for the panel,
which belongs to none.

| Pane content | Bar |
| --- | --- |
| A local terminal | the workspace holding that row, `genotool` |
| A process log of this Mac | that log's own workspace, `genotool` |
| A process log of another Mac | empty |
| A session on another Mac | the connection first, `Office Mac / web-app` |
| Settings | `Settings` |
| A workspace's own page | that workspace and what the page is, `genotool settings` |
| Nothing selected | empty |

The connection comes first for a remote session because two Macs routinely have a
workspace with the same name, so `web-app` alone would not say which one. That is
also how the sidebar reads: the section header is the connection, the card under it
is the workspace.

## What it carries

One button, the gear, from `NavBarView.trailingButtons(openSettings:)`. It toggles
`SettingsView` in the pane and is tinted while the panel is the thing on screen
(`PaneSelection.showsSettings`). What is marked is the same idea as the sidebar's
selected row; how it is drawn is not, since the sidebar uses a background fill and a
28 point bar has no room for one that would not read as a second selection.

It is the only way in that is inside the window: the app menu's "Settings…" item and
⌘, are the other two.
Toggling rather than showing is load bearing, not a nicety. See `SettingsView.md` for
the two ways out and why the gear has to be one of them.

The glyph is given a 22 point frame and an explicit `contentShape` (`TitleBarButton`,
which the sidebar's buttons in the same row use too), so the target is the bar's
height rather than the icon's outline. Without it the only way into settings
inside the window was a roughly 13 point hit area.

A static function taking its action, rather than buttons written inline, for the
same reason `ContentView.localSectionButtons` is one: which buttons the bar shows is
then asserted in CI (`SettingsPaneTests`) rather than only checkable by looking at
the window.

## How that is decided

Two pure steps in `NavBarTitle`, plus the composition the view calls, all tested
without SwiftUI in `NavBarTitleTests`. The two steps can be wrong in different ways:

- `NavBarTitle.origin(for:local:remote:workspace:)` finds the workspace, returning a
  `PaneOrigin` (a workspace name, and a connection name for anything on another
  Mac). `local` is the local section's store's state (`localWorkspaces`), and the name
  is the one that state gives the workspace. A terminal row of this Mac is found in it
  by the row's id, so the bar keeps its line through a restart and while the row has no
  session, a log of this Mac by its job's workspace id (a log of another Mac gets no
  line yet). With no state, or a state that lacks the row's workspace, the bar is empty,
  as it is for a row of another Mac whose connection has no state. A row of another
  Mac is found through the `remote` closure, which is a closure because that answer lives in a live state this function has no
  business knowing about.
- `NavBarTitle.text(for:)` turns that into the line, which is where the
  `connection / workspace` shape lives.
- A workspace's own page is addressed by section and workspace (`WorkspaceAddress`), so
  its workspace is found through the `workspace` closure, which the view answers from the
  store of the page's section (`localWorkspaces` for this Mac's, the connection's store
  for another's, with the connection's name in front, as `Mac B / api settings`).
  Nil while that store lacks the workspace.
`NavBarTitle.line(for:local:remote:workspace:)` is what the view calls. It composes those
two, and answers two selections before them. `Settings` is answered outright, since
the panel belongs to no workspace, so there is nothing for the lookup to find and an
empty bar over it would be a worse answer than naming it. A workspace's own page
still uses the lookup, because it does belong to a workspace, but composes the line
itself (`<workspace> settings`) so the page does not read as one of that workspace's
terminals, and stays nil when the workspace is gone.

Nil is a real answer at every branch and never a crash: a selection can outlive
its row for a moment, a workspace can be removed while its log is on screen, and
a connection may not have delivered a state yet. The bar is empty in all three
cases, which is better than a stale name.

The view supplies the remote lookup itself, walking
`WorkspaceStoresController.stores[connectionId]` for the workspace that has the
row with that id. The controller and its stores are `@Observable`, so the bar is
drawn again when a remote workspace's name arrives in a state or changes while
one of its rows is on screen. A restart changes nothing in either lookup: the row
keeps its id and its workspace.
