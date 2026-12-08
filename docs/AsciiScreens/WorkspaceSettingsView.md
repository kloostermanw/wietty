# WorkspaceSettingsView

ASCII reference layout for `WorkspaceSettingsView`, kept in sync with the SwiftUI
view so the intended structure stays readable without running the app.

One workspace's own page. It is reached from "Edit workspace…" in that workspace's
context menu (`WorkspaceCardView.md`) and drawn in the main window's pane, the way
the app's own settings are: a page rather than a window, so it goes where every
other page goes.

The page is the same for a workspace of this Mac and of another. It is addressed by
section and workspace (`WorkspaceAddress`), built by `RightTerminalView` on that
section's store and requests (`WorkspaceSettingsHost`, keyed by the whole address so two
pages never share a form's drafts), and reads the store in its own body: the workspace
from `store.workspaces`, its entry from `store.config(of:)`. Nothing of `ProjectStore` is
read. What it draws is `WorkspaceSettingsContent.resolve`, in this order: no workspace or
no entry is "Workspace removed" (a missing entry is unknown, never sync off), pending
lines are the approval question, an error is the unreadable file, sync off is Enable
config sync, and otherwise the editors below.

```
┌─ pane ───────────────────────────────────────────┐
│ wietty settings                              ⚙   │  NavBarView
│ ────────────────────────────────────────────────  │
│  Shell init                                       │
│    ┌────────────────────────────────────────┐    │
│    │ export PATH=$HOME/bin:$PATH             │    │
│    └────────────────────────────────────────┘    │
│    [ Revert ]                        [ Save ]     │
│                                                    │
│  Agents                                     Add   │
│    [default] Claude 1                    ✎  🗑    │
│      claude                                       │
│                                                    │
│  Terminals                                  Add   │
│    Terminal 1                            ✎  🗑    │
│                                                    │
│  Processes                                  Add   │
│    web                          long_running ✎ 🗑 │
│      npm run dev                                  │
│                                                    │
│  Tests                                      Add   │
│    unit                                  ✎  🗑    │
│      phpunit                                      │
│                                                    │
│  Checks                                     Add   │
│    composer                              ✎  🗑    │
│      git diff --quiet HEAD -- composer.lock       │
│                                                    │
└──────────────────────────────────────────────────┘
```

Each list section (Agents, Terminals, Processes, Tests, Checks) is a `ListSettingsSection`:
the title on the left and an Add button on the right, then the rows, each with a
pencil and a trash icon. The add form is hidden until it is needed. It appears when
the list is empty (there is nothing to do but add the first item) or when Add is
pressed, and folds away again on a successful add or on Cancel. When shown it sits in
a bordered box (`View.settingsFormBox`), set apart from the rows above it. The inline
edit form a row shows when its pencil is clicked uses the same box, so adding and
editing look alike. Pressing Add on the "Agents" section, say, reveals the slot, type,
prefix and fixed-naming fields below the rows:

```
│  Agents                                  Cancel   │
│    [default] Claude 1                    ✎  🗑    │
│      claude                                       │
│    ┌────────────────────────────────────────┐    │
│    │ [ Slot ] [ Type ] [ Prefix ] ( ) Fixed │    │
│    │ [ Add agent row ]                       │    │
│    └────────────────────────────────────────┘    │
```

The same component is used by the app Settings lists (Agents, Prompt templates,
Remote connections; see SettingsView.md), so the two behave alike. Shell
init is not a list, so it keeps its always-visible editor with Save and Revert.

When sync is off (no `wietty.json`), the page is one "Config file" section: a caption and an "Enable config sync" button
(`WorkspaceSettingsView.enableSyncTitle`) that sends `config.enable_sync` on the section's
store. The serving Mac writes the file from the workspace's current rows, and the editors
appear with the state that follows. A file that already exists on that Mac is adopted
instead, and the page then follows what it holds (its lines may wait for approval, or it
may not read).

```
┌─ pane ───────────────────────────────────────────┐
│  Config file                                      │
│    This workspace has no wietty.json yet...       │
│    [ Enable config sync ]                         │
└──────────────────────────────────────────────────┘
```

While the file's lines wait for approval, the page shows them in place of the editors,
drawn as the approval sheet draws them (`ConfigApprovalLines`, shared with
`ConfigApprovalView`), with Allow (`WorkspaceSettingsView.allowTitle`). Allow sends
`config.approve` with exactly the lines shown when it was pressed
(`ConfigApproval.allow`), and the state that follows says what still waits. It is an
ordinary button, not the default one, as in the sheet.

```
┌─ pane ───────────────────────────────────────────┐
│  Waits for approval                               │
│    This folder's wietty.json asks to run...       │
│    ┌────────────────────────────────────────┐    │
│    │ npm run dev                             │    │
│    │ phpstan analyse                         │    │
│    └────────────────────────────────────────┘    │
│                                       [ Allow ]   │
└──────────────────────────────────────────────────┘
```

While the file cannot be read, the page shows the reason in the server's words and no
editor: an edit would write over the file. The editors come back once it reads.

```
┌─ pane ───────────────────────────────────────────┐
│  Config file                                      │
│    This workspace's wietty.json cannot be read... │
│    Unexpected character at line 3                 │
└──────────────────────────────────────────────────┘
```

### The banner

A refused edit is the section's banner (`SectionRequests`), the same message the
sidebar shows under the section's header, with the server's words. It is drawn on top of
the page too, in every state but "Workspace removed", because the section may be scrolled
away or collapsed while the page is up. It is read by the page's host, not by the window,
so a refusal redraws the page and nothing above it. Being the same message, it does what
the section's banner does: a later success of the section leaves it, a later refusal
replaces it, and it goes when it is dismissed with the section banner's close button. The
page has no close button of its own.

```
┌─ pane ───────────────────────────────────────────┐
│  ⚠ That slot is already in use.                   │
│                                                    │
│  Shell init                                       │
│    ...                                            │
└──────────────────────────────────────────────────┘
```

### No group here

The page has no group picker. A workspace's group is set from its card's Group
submenu (the groups, None, New group…), which is a request on the section's store,
`workspace.set_group`, in every section (see WorkspaceCardView.md). The groups
themselves are made, renamed, deleted and ordered in a section's Manage groups…
sheet (see ManageGroupsSheet.md).

### The `wietty.json` sections

Every section of the page edits the workspace's committed `wietty.json`: its
workspace-wide `shell_init`, its agent and terminal rows, its supervised
processes and run-to-completion tests, and its freshness checks. Each section follows the same editable-list
idiom the app's Settings tabs use (see SettingsView.md): a row per item with a pencil
and a trash icon, a reading summary that becomes an inline form when the pencil is
clicked, and an add form at the bottom. The multi-value fields (`env` as
`KEY=VALUE` lines, `shell_init` and `restart_when_changed` as one entry per line)
are edited as text through `ConfigTextEditor`, parsed by `ConfigFieldText`.

These edits are the reverse of the read path documented in wietty-json.md. Each is a
request on the section's store (`ConfigEdits`), through the section's `SectionRequests`:
`config.set_shell_init`, `config.item.set` for an added or edited process, test or check
(with the name it replaces, a rename when the names differ), `config.item.remove`,
`config.row.add`, `config.row.update`, `config.row.remove` for a row's trash icon and
`config.row.move` for a drag. The serving Mac answers each with its `ProjectStore`
mutators, which write the file first and refuse an edit they cannot apply (sync off, the
file waiting for approval or unreadable, an empty or taken name or slot, an item renamed
or removed meanwhile, a file that cannot be written), and a refused edit changes nothing.

A save, an add and the shell init's Save are awaited: the button is disabled, with a
spinner beside it, until the server answers, a yes closes the form (or clears the add
form) and a no keeps it open with what was typed, the reason being the banner. A drag's
move is awaited too (below). A remove, Enable config sync and Allow are started, and the
state that follows draws them. Enable config sync on the page asks nothing: lines that wait
are shown by the page itself.
A `not-found` (another client removed the item or row) says nothing: the state already
shows it.

What is typed is never overwritten by a state that arrives. A row's form starts from the
row's values when its pencil is pressed and keeps its drafts while it is open, whatever
arrives (`ProcessDraft`, `TestDraft`, `CheckDraft`, `AgentDraft`). Processes, tests and
checks are keyed by name, so one another client renamed or removed leaves the list, with its
form. Agent and terminal rows are keyed by their row id, so a row another client renamed
stays in the list: a form left open on it keeps what it was opened with, and its Save sends
every field it shows, writing over the other client's change (the last writer wins). The shell
init editor follows the lines that arrive while its draft is not edited, and keeps an
edited draft (`ConfigDraft.next`). An agent row's save sends every field as shown, so a
cleared prefix reaches the server as a clear (a field left out keeps its value there), and
an empty type as the default line; a terminal row's sends only its slot. A check carries only a command,
a message, and an optional watch file (the row is `CheckConfigRow`/`AddCheckForm`), so
it has none of the env, shell-init or empty-variable fields a process or test row
shows. The watch file, when filled, is the file whose change re-runs the check;
leaving it blank runs the command on every tick.

The agent and terminal rows are draggable: dragging one reorders it within its kind
(`ReorderableForEach` with `onDrop`). While the drag lasts, the list is drawn in an order
of its own that follows the pointer, and nothing is sent. On the drop one `config.row.move`
is sent: the row, and its index among the rows of its kind after the move, from where the
row is in the state at that moment to right behind the row it was dropped behind
(`ConfigDraft.drop`). So a row added or removed by another client during the drag does not
shift where it lands, and a drag that came back to where it started sends nothing. The
dragged order is drawn until the move answers, by which time the state it produced has
arrived; then the list is the state's again, also after a refused move.

A drag that ends anywhere but on a row of its own list sends nothing, and its order goes, so
the page never shows an order the server does not have once the drag is over:

- dropped on a row of the other list: that list holds no drag of its own and refuses the
  drop (`RowDragEnd.accepts`), so the row snaps back, and the page ends every list's drag;
- dropped on the page but on no row (a section header, a caption, a blank part of the
  form): the page's own drop target refuses it and ends the drag;
- dropped outside the page or the window, or cancelled with Escape: no view is told, so
  the order goes with the next state the page draws while no mouse button is down
  (`RowDragEnd.endsOnState`), or when the next drag starts. Until then it stays drawn.

The rows' order is the
order the file lists them in and the card lays them out in. Processes, tests and checks are not draggable, because
the file stores them as objects keyed by name and writes them with sorted keys, so
their order is always alphabetical. Because a `wietty.json` runs
shell lines, the serving Mac's store also agrees to the lines the config now runs on the
user's behalf (`ConfigTrust`, via `editConfig`): typing a command on this page is the
consent the config-approval prompt would otherwise ask for, the same standing
`enableConfigSync` already relies on (see ConfigApprovalView.md). So an edit made here
never re-raises that prompt.

Two rules carry over from the read path. An agent row's `type` (the line it runs) is
editable only while the row is idle, because a running session keeps the line it was
started with; the field is disabled with a hint on an open row (the row of the
workspace's `workspaces` entry has a session), matching `ConfigReconcile.apply`. And a slot
or a process, test or check name must stay unique, so a colliding rename is refused and the
row stays in edit mode, the server's reason in the banner, rather than silently dropping
the change.

The section titles are statics on the view (`WorkspaceSettingsView.shellInitSectionTitle`,
`.agentsSectionTitle`, `.terminalsSectionTitle`, `.processesSectionTitle`,
`.testsSectionTitle`, `.checksSectionTitle`, `.enableSyncTitle`, `.allowTitle`,
`.removedTitle`) for the same reason `SettingsTab` is a pure type: what a screen
says is a fact about the app, and a fact about the app belongs in CI
(`WorkspacePaneTests`, `WorkspaceConfigEditorViewTests`, which draws the page from a
store in each of its states).

## The bar above it

`NavBarTitle.line` answers "wietty settings" (with the connection's name in front for
another Mac's workspace, `Mac B / api settings`): the workspace's name, from the store of
the page's section, and what the page is, so it does not read as one of that workspace's terminals. It answers
nothing at all for a workspace that has been removed, which is the same rule every
other branch of the lookup follows: a stale name would be worse than none.

## Getting out of it

The same two ways out the settings panel has, and for the same reasons
(`ContentView.md`, "What the pane shows"): activating a terminal row puts that
terminal back, and there is no close button because of it.

One rule of its own, in `PaneRouter.workspacesChanged`: removing the workspace
from the section that lists it takes its page off the screen (a section that is not
listed says nothing, and a connection that went takes its pages in
`PaneRouter.connectionsChanged`). The card and its rows went with the workspace, so
the page would otherwise be a dead end with nothing in the sidebar left to click
out of it, which is exactly what a removed connection used to leave behind. Only
that page: a process log belongs to a workspace too and stays, because its feed
tells that the job is gone and the pane says so ("Process not found") rather than
closing under the reader, and the app's own settings
panel belongs to no workspace at all, so removing one must not close it under the
cursor of whoever is using it.

`WorkspaceSettingsView` covers the frame between the removal and that rule firing
by drawing a "Workspace removed" placeholder when its section's state has no such
workspace or no entry for it, or its section is gone, the way the pane's "Connection
removed" placeholder does.
