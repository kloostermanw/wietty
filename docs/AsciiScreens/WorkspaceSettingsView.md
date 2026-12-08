# WorkspaceSettingsView

ASCII reference layout for `WorkspaceSettingsView`, kept in sync with the SwiftUI
view so the intended structure stays readable without running the app.

One workspace's own page. It is reached from "Edit workspace…" in that workspace's
context menu (`WorkspaceCardView.md`) and drawn in the main window's pane, the way
the app's own settings are: a page rather than a window, so it goes where every
other page goes.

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
(`WorkspaceSettingsView.enableSyncTitle`) that calls `store.enableConfigSync`, which
writes the file from the workspace's current rows and then reveals the editors.

```
┌─ pane ───────────────────────────────────────────┐
│  Config file                                      │
│    This workspace has no wietty.json yet...       │
│    [ Enable config sync ]                         │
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

These edits are the reverse of the read path documented in wietty-json.md. Each row's
save calls a `ProjectStore` mutator (`setShellInit`, `addProcess`/`updateProcess`/
`removeProcess`, the `Test` and `Check` equivalents, `addAgentRow`/`addTerminalRow`/
`updateConfigRow`/`moveConfigRows`, and `removeConfigRow` for a row's trash icon), which
changes a copy of the `Project`, rebuilds the file through `ConfigReconcile.config`, and writes
it. Each mutator throws a `ConfigEditError` when it cannot apply the edit (sync off, the
file waiting for approval or unreadable, an empty or taken name or slot, an item that is
gone, a file that cannot be written), and a refused edit changes nothing: the file is
written first, and the definitions, approval, saving and the close of a removed row's
terminal follow only when that worked. The page reads an empty or taken name or slot as
the form staying in edit mode, and puts the words of every other refusal in the app's
alert (`ConfigEditReport`). A check carries only a command,
a message, and an optional watch file (the row is `CheckConfigRow`/`AddCheckForm`), so
it has none of the env, shell-init or empty-variable fields a process or test row
shows. The watch file, when filled, is the file whose change re-runs the check;
leaving it blank runs the command on every tick.

The agent and terminal rows are draggable: dragging one reorders it within its kind
(`ReorderableForEach` calling `moveConfigRows`), which is the order the file lists
them in and the card lays them out in. Processes, tests and checks are not draggable, because
the file stores them as objects keyed by name and writes them with sorted keys, so
their order is always alphabetical. Because a `wietty.json` runs
shell lines, the store also agrees to the lines the config now runs on the user's
behalf (`ConfigTrust`, via `editConfig`): typing a command on this page is the
consent the config-approval prompt would otherwise ask for, the same standing
`enableConfigSync` already relies on (see ConfigApprovalView.md). So an edit made here
never re-raises that prompt.

Two rules carry over from the read path. An agent row's `type` (the line it runs) is
editable only while the row is idle, because a running session keeps the line it was
started with; the field is disabled with a hint on an open row, matching
`ConfigReconcile.apply`. And a slot or a process, test or check name must stay unique, so a
colliding rename is refused and the row stays in edit mode with a red note rather
than silently dropping the change.

The section titles are statics on the view (`WorkspaceSettingsView.shellInitSectionTitle`,
`.agentsSectionTitle`, `.terminalsSectionTitle`, `.processesSectionTitle`,
`.testsSectionTitle`, `.checksSectionTitle`, `.enableSyncTitle`) for the same reason `SettingsTab` is a pure type: what a screen
says is a fact about the app, and a fact about the app belongs in CI
(`WorkspacePaneTests`, `WorkspaceConfigEditorViewTests`).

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
by drawing a "Workspace removed" placeholder when it is handed no workspace, the
way the pane's "Connection removed" placeholder does.
