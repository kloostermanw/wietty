# The views, and how they fit together

This folder holds one ASCII layout per view, so the intended structure of each
screen stays readable without running the app. This file is the map: which view
owns which window, what composes what, and which renderer draws a terminal.

Read this first, then the per view file for whichever screen you are changing.

## The scene tree

`WiettyApp` (`Wietty/WiettyApp.swift`) is the `@main` entry point. It declares one
scene, so "the app" is one window rather than a set of them.

```
WiettyApp  (@main App)
│
└── Window("Wietty", id: "main")               the only window there is
    ├── ContentView                            → ContentView.md
    └── .commands                              a modifier on this scene
        ├── Check for Updates…                 CommandGroup(after: .appInfo)
        ├── SettingsCommand                    CommandGroup(replacing: .appSettings)
        │                                      "Settings…" plus ⌘,, which put
        │                                      SettingsView in the window's pane
        │                                      → SettingsView.md
        ├── PromptTemplatesCommand             CommandGroup(after: .appSettings)
        │                                      "Prompt templates" plus ⌘P, which
        │                                      open the picker sheet on the window
        │                                      → PromptTemplatePickerView.md
        ├── GroupCommand                       CommandGroup(after: .appSettings)
        │                                      the "Group" submenu, this Mac's
        │                                      groups from the local store
        │                                      → ContentView.md
        └── QuitAndStopCommand                 CommandGroup(before: .appTermination)
                                               "Quit and Stop Server" plus ⌥⌘Q
                                               → ContentView.md
```

One scene, and it is the app. Everything the user looks at (a local terminal, a
session on another Mac, a process log, the settings panel) is drawn in that
window's right half, so nothing opens a window except `openWindow(id: "main")`,
which the bell notification tap, the Settings item and the Prompt templates item
call to focus the window, also when a tapped notification launched the app. Closing
the one window quits the app, so there is none to reopen.

There is deliberately no `Settings` scene. Settings is one of the things the pane
shows, so a second window would be the only part of the app that opened one.

## The main window

`ContentView` is the root of the main window, and it has one shape: the sidebar
is the left column of a row of three, and the right column fills the rest with
`NavBarView` above `RightTerminalView`. `StatusBarView` runs under both halves. The window has no title bar: its content
runs up under where one would be, so the traffic lights share the top row with the
sidebar's buttons (`SidebarTopBar`) and `NavBarView`. Everything is inside Wietty (see
`../terminal.md`).

```
┌───────────────────────────────────────────────────────────┐
│ ● ● ●          ⟳        │ genotool                      ⚙ │  SidebarTopBar, NavBarView
│                         │─────────────────────────────────│
│ ▾ Local                 │                                 │
│ ▾ genotool              │                                 │
│   │  > Terminal 1       │ > implement the parser          │
│   │  ✦ Claude Code ◀ sel│ ⏺ Reading files…                │  RightTerminalView
│ ▸ genotool-admin        │ █                               │
├─────────────────────────┴─────────────────────────────────┤
│ ● MCP 127.0.0.1:7433 ⟳               ⚙ 3 running   412 MB │  StatusBarView
└───────────────────────────────────────────────────────────┘
  ContentView.sidebar       everything left over
  320 points by default,
  SidebarDivider between them
```

The sidebar's width is explicit (`SidebarWidth`, persisted by
`UIPreferences.sidebarWidth`) so that widening the window widens the terminal and
not the workspace list, and `SidebarDivider` is what drags it. `ContentView.md`
covers why an `HSplitView` could do neither.

The row marked `◀ sel` above is the terminal the pane is showing, filled #292b34
by `SidebarRowBackground` so the sidebar and the pane cannot disagree about which
one is on screen. `ContentView` derives both from one `PaneSelection`, and a
remote row can be the marked one just as a local row can (see
`TerminalRowView.md`).

There is no `SidebarView` type: the sidebar is a computed property,
`ContentView.sidebar`.

## What composes what

Inside the sidebar, one section per source (Local, then one per remote
connection), and one card per workspace.

```
ContentView.sidebar
│
├── WorkspaceSectionView  (ContentView.localSection, this Mac's own)
│   ├── SidebarSectionHeaderView            title and chevron while there is a connection, the group picker, and the `+` that adds a workspace
│   │   └── SectionGroupPicker              All and the groups, Manage groups… → ManageGroupsSheet.md
│   └── WorkspaceCardView  (one per local workspace)   → WorkspaceCardView.md
│       ├── AheadBehindView                 ↑1 ↓0 per tracked branch
│       ├── UncommittedCountView            red count of uncommitted paths
│       ├── IssuePRLineView                 (Issue #15) (PR #16)
│       ├── ChecksLineView                  "1 failing, 1 successful checks"
│       ├── TestProcessesLineView           → TestProcessesLineView.md
│       │   └── TestButton                  one per configured test
│       ├── TerminalRowView  (one per row)  → TerminalRowView.md
│       │   └── RowActionButton             the hover actions on a row
│       └── ProcessRowView   (one per row)  → ProcessRowView.md
│           └── RowActionButton             the same button type, shared
│
└── WorkspaceSectionView  (one per connection)
    ├── SidebarSectionHeaderView            the group picker, reconnect, remove and `+` buttons, a spinner while an action is awaited
    └── WorkspaceCardView                   the same card, remote data
```

Every section is a `WorkspaceSectionView` and draws from a `WorkspaceStore`: a
connection's, or for the Local section the store of this Mac's own core, which the
app makes on the control channel's Unix socket (`WorkspaceStore.local`). What that
channel carries since 2.4.0 (a workspace's config flags in its `config` part, and a row's
local only marker) reaches every section's cards the same way. Processes, tests
and checks are the channel's `jobs` part, for every section alike. The store is
`@Observable`, so the section is drawn again for every state the store is sent.
`ContentView.md` and `WorkspaceCardView.md` explain how its cards stay as they
are through that.

`UpdateAlertModifier` is a `ViewModifier` rather than a view, attached to the
main window. See `UpdateAlertModifier.md`.

## Two renderers draw terminals

| Renderer | View | Draws |
| --- | --- | --- |
| libghostty | `TerminalPaneView` → `SurfaceContainer`, inside `RightTerminalView` | the session of a selected row, of this Mac or of another, in the main window's pane |
| xterm.js | `remote_index.html`, not a SwiftUI view | the browser client this app serves |

`RightTerminalView` is the one place a libghostty surface (this Mac's terminal or
another Mac's), a job's log (drawn from its feed), the settings form and a workspace's own page can appear, because
the pane holds one thing. It draws none of them itself: a local selection goes to
`TerminalPaneView`, as a remote one does (which shows a pane for the row's session), a log to
`ProcessLogView`, settings to `SettingsView`, a workspace page to
`WorkspaceSettingsView`, and `PaneSelection` (not a view) says which. `TerminalPaneView`
keys what it draws by its row's address, and the pane under it by the
session, without which a row that got another session, or another row in the same
position, would reuse one view and keep the first session's pane.

`SurfaceContainer` is deliberately thin. libghostty creates a surface together
with an `NSView` and cannot exist without one, so the view belongs to
`GhosttySurfaceHost` for as long as a pane shows the terminal: its `TerminalPane` makes
the surface when the terminal is shown and destroys it when it is hidden, for a
terminal of this Mac and for one of another alike. This container only moves the
view in and out of the window, and creates and frees nothing. A terminal keeps
running while no pane shows it because the core owns its pty and its screen model,
not because a surface is kept. Its `SurfaceContainerView` pins the view to the top
left and either lets it fill the pane (while the pane holds the terminal's grid) or
gives it the size of the grid another viewer claimed, cut off at the pane's edges
when larger, in a margin of the terminal's background colour when smaller.
`../terminal.md` covers the rest.

## Inventory

The view types a reader looks for, and where their layout is documented. A helper view
is listed with the view that draws it.

| View | File | Layout documented in |
| --- | --- | --- |
| `ContentView` | `ContentView.swift` | `ContentView.md` |
| `SidebarSectionHeaderView` | `SidebarSectionHeaderView.swift` | `ContentView.md` |
| `WorkspaceSectionView`, `SectionGroupPicker` | `WorkspaceSectionView.swift` | `ContentView.md`. The picker's entries and the filter are `WorkspaceGroupMenu.swift`, which is not a view |
| `DirectoryBrowserView` | `DirectoryBrowserView.swift` | `DirectoryBrowserView.md`. A sheet over the main window, opened by the `+` of a section header; its state is the package's `DirectoryBrowserModel` |
| `ManageGroupsSheet` | `ManageGroupsSheet.swift` | `ManageGroupsSheet.md`. A sheet over the main window, opened by Manage groups… in a section header; its state is `ManageGroupsModel`, in the same file |
| `WorkspaceCardView` | `WorkspaceCardView.swift` | `WorkspaceCardView.md` |
| `AheadBehindView` | `AheadBehindView.swift` | `WorkspaceCardView.md` |
| `UncommittedCountView` | `UncommittedCountView.swift` | `WorkspaceCardView.md` |
| `IssuePRLineView` | `IssuePRLineView.swift` | `WorkspaceCardView.md` |
| `ChecksLineView` | `ChecksLineView.swift` | `WorkspaceCardView.md` |
| `TestProcessesLineView`, `TestJobButton` | `TestProcessesLineView.swift` | `TestProcessesLineView.md` |
| `TerminalRowView` | `TerminalRowView.swift` | `TerminalRowView.md`. Its hover and selection fills are `SidebarRowBackground.swift`, which is not a view |
| `RowActionButton` | `RowActionButton.swift` | no file of its own. The buttons it draws are described under "Action buttons" in both `TerminalRowView.md` and `ProcessRowView.md`, which are its two callers |
| `ProcessRowView`, `LiveJobLeaf` | `ProcessRowView.swift` | `ProcessRowView.md` |
| `SurfaceContainer`, `HeldBack` | `SurfaceContainer.swift` | `ContentView.md` |
| `TerminalPaneView` | `TerminalPaneView.swift` | `TerminalPaneView.md`, every state for a row of either Mac, and `ContentView.md`, under "The local terminal in the pane", for what is particular to a row of this Mac. What it draws is `TerminalPaneContent` and `PaneSessionModel`, in the same file; its pane is `TerminalPane.swift`, which is not a view. Which row takes the pane when the selected one left is `SelectionAfterRemoval.swift`, which is not a view |
| `TerminalStoppedView` | `TerminalStoppedView.swift` | `ContentView.md`, under the local terminal's stopped screen, and `TerminalPaneView.md`, under "A session that ended". The one pane draws it for both |
| `RightTerminalView` | `RightTerminalView.swift` | `ContentView.md`, under "What the pane shows". Its selection rule is `PaneSelection.swift`, which is not a view |
| `ProcessLogView` | `ProcessLogView.swift` | `ContentView.md`, under "What the pane shows" |
| `NavBarView` | `NavBarView.swift` | `NavBarView.md`. What it says is `NavBarTitle.swift`, which is not a view |
| `StatusBarView`, `StatusBarContainer` | `StatusBarView.swift` | `StatusBarView.md`. What it says comes from the local store: the MCP status through `ServerSettingsContent.mcpStatus` (`ServerSettingsEdits.swift`), the counts from `RunningProcessCounts` (`RunningCounts.swift`), and the memory from `AppMemory.swift`. None is a view |
| `SidebarDivider` | `SidebarDivider.swift` | `ContentView.md`, under "Who gets the surplus, and where the divider is". Its arithmetic is `SidebarWidth.swift`, which is not a view |
| `SettingsView`, `AgentRow`, `PromptTemplateRow`, `RemoteConnectionRow` | `SettingsView.swift` | `SettingsView.md`. Drawn in the pane, and reached through `PaneRouter.swift` and `SettingsCommand` (in `WiettyApp.swift`), neither of which is a view |
| `PromptTemplatePickerView` | `PromptTemplatePickerView.swift` | `PromptTemplatePickerView.md`. A sheet over the main window, opened by ⌘P and `PromptTemplatesCommand` (in `WiettyApp.swift`), whose flag is `PromptTemplatePresentation.swift`; neither is a view |
| `WorkspaceSettingsView` | `WorkspaceSettingsView.swift` | `WorkspaceSettingsView.md`. Drawn in the same pane, reached from a card's "Edit workspace…" |
| `ConfigApprovalView`, `ConfigApprovalSheet`, `ConfigApprovalLines`, `ConfigApprovalPresenter` | `ConfigApprovalView.swift` | `ConfigApprovalView.md`. A sheet over the main window, for a workspace of any section, asked for by its card's marker or by itself after an add, when its `wietty.json` asks to run a line nobody has agreed to. What counts as one is decided by the serving Mac (`ConfigTrust`, in `WiettyCore`), and the sheet draws the lines its `config` part lists as pending |
| `SidebarTopBar`, `SidebarList`, `StatusBarStack`, `TitleBarButton` | `TitleBarRow.swift` | `NavBarView.md`, `ContentView.md` |
| `FreshnessDetailView` | `FreshnessDetailView.swift` | `WorkspaceCardView.md` |
| `ListSettingsSection` | `ListSettingsSection.swift` | `SettingsView.md` |
| `UpdateAlertModifier` | `UpdateAlertModifier.swift` | `UpdateAlertModifier.md` |

A view whose layout is already drawn inside a parent's file is documented there
rather than duplicated into a second file that would drift. That is why several
rows above point at a parent.

## Keeping this in sync

`../../CLAUDE.md` requires the `docs/` folder to track the code it
describes, so editing a view means updating its matching file in the same
change, and adding a new view worth documenting means adding a file and a row to
the inventory above.
