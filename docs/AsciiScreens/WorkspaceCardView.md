# WorkspaceCardView

ASCII reference layout for `WorkspaceCardView`, kept in sync with the SwiftUI view
so the intended structure stays readable without running the app.

## What the card is given

The card draws a workspace from the control channel's models (`Workspace`,
`TerminalRow`, `GitState`, from `wietty-shared`), whatever section it is in. It
takes:

- `workspace`: the workspace with its rows and its git state.
- `actions` (`SectionActions`): what the card's section can do. Nine requests every
  section has, because the control channel has a method for each (open a terminal,
  open Claude, an agent, activate, restart, stop, close, rename and send text), and one optional action for
  everything else. An item is offered when its action exists, so this is also what
  makes a card of another Mac offer less than a local one.
- `config` (`CardConfig`): what the card draws of its workspace's entry of the
  section's `config` part (`store.config(of:)`), for this Mac's card and another's
  alike: whether the workspace syncs, whether its `wietty.json` changed on disk,
  whether some of its lines wait for approval, and why the file cannot be read. Nothing
  else of the entry reaches the card (`CardConfig.make`), so an edit of a process, an
  agent or the shell init lines draws no card. Nil where the section's store has no
  `config` part (a Mac of 2.3.0) and for a workspace the part does not list. That is
  unknown and not "sync off": the card then draws no config marker and its menu has no
  Enable config sync. The agent list, a row's program status and the jobs come from the
  section's state as well.
- `isLocal`: whether the card is this Mac's own, which is what offers Copy ID for
  agent, which only this Mac's section has.
- `liveJob`: a process's or a test's row as it is now, by kind and name, from the
  section's store (`WorkspaceSectionView.liveJob`). Only the row's own leaf calls it
  (`LiveJobLeaf`), so a process or test that changes state draws that one row or
  button again and nothing above it, as `liveRow` does for a terminal row.
- `jobs`: the workspace's entry of the section's `jobs` part (`store.jobs(of:)`),
  its processes, tests and checks as `JobRow`s, for this Mac's card and another
  Mac's alike. Nil where the section's store has no `jobs` part (a Mac of 2.2.0),
  and the card then draws no process rows, no test line and no `!` marker, and its
  menu has no Checks submenu (`actions.jobs` is nil there, `withJobs(of:)`).
- `liveRow`: a row as it is now, with its live title, whether it runs or has
  exited, and its bell. Only the row's own leaf view calls it, so a title change
  draws that one row again and nothing above it. A section whose rows are complete as
  they are handed over passes none.
- `management` (`WorkspaceCardActions`, made by the section from its store and the
  workspace): whether the store manages its workspaces (`supportsManagement`), whether
  the workspace has a name of its own to reset (`customName`), the store's groups and
  the workspace's group, which the menu's management items and Group submenu are
  drawn from.
- `collapsed`, which the section hands over as the state's `Workspace.collapsed`
  (the serving Mac's, shared by every viewer), and `onToggleCollapsed`, which asks
  the store for the opposite (`workspace.set_collapsed`); the card keeps no collapse
  of its own and is drawn again when the state answers.
- `selectedRow` (the id of the row the pane shows,
  for the local section and for a section of another Mac alike: the row stays marked
  through a restart and while it has no session), `selectedProcess` (the process whose log the
  pane shows, of this card's section), which belong to the window the card is drawn in.

The card is compared on what does not tick, and rows read their live values
themselves. It is `Equatable`, and a section builds it with `.equatable()`, so a
card whose compared content is the same is not drawn again when its section is.
Compared are the workspace's id, name and git state, each row's id, session and
kind, which rows and which process row are marked, the shape of the jobs
(`JobWorkspace.shape`: which processes and tests there are, in order, by name and
kind, and all that is drawn of the checks, since the `!` marker and the Checks
submenu are the card's own; without a `liveJob`, the jobs as drawn), never where a
log ends, `collapsed`, `config`, `isLocal`,
`management`, which optional actions the section has (`SectionActions.offered`, which
lists whether there are config actions and whether Edit workspace… is one of them) and a
`liveRow`, and which store the card's actions act on (`actingOn`). Without a `liveRow` each row's label, run state and bell are compared
too. That matters because drawing a card again closes its open context menu, and a
section that draws from a `WorkspaceStore` is drawn again on every title change of
any row. A config edit of another workspace, or of this workspace's processes, agents
or shell init lines, replaces the store's whole `config` part and draws the section
again, and not the card, since the card compares its `CardConfig` only
(`WorkspaceCardSkipsItsBodyTests`).

Every section draws from a `WorkspaceStore` (`WorkspaceSectionView`), the local
one from the store of this Mac's own core. The
models are the store's `workspaces` as the serving Mac sent them. Its `liveRow` looks
the row up by id in the store's current `workspaces`
(`WorkspaceSectionView.liveRow`), so a title, a run state or a bell that changed
reaches the row's leaf and leaves the card alone, although the state that carried it
replaced the store's whole list. `actingOn` is the store, so a connection that was
edited, which gets a new store, gets new cards. `WorkspaceSectionCardTests` asserts
both in a hosted section on a real store, for a remote section and for the local one.

## Expanded card

A project renders as a `WorkspaceCardView`. The header carries the collapse
chevron, the project name, the config markers (`⟳`, a shield and a triangle, below),
the freshness (`!`) marker and the git ahead/behind indicators. Below the header sit the Issue/PR pills, the
CI checks line, the test buttons line, the Processes group, and the terminal tree.

The ahead/behind indicators are two stacked, right aligned rows on their own line
directly under the header, not beside the name, so a narrow sidebar truncates
neither the name nor the refs. They sit 2pt below the header (the other lines are
6pt apart) so they read as part of it. Each row is labeled with the remote ref it
compares against: the base row against the remote default branch
(`origin/develop`), the upstream row against the branch upstream
(`origin/feature/issue-15`). The red number at the leading edge of the last row
is the count of uncommitted paths in the working tree, aligned with the project
name.

```
┌───────────────────────────────────────────────────────────────────┐
│ ▾ laravel-test ⟳ !                                                  │
│                                           origin/develop     ↑1 ↓0 │
│   10                             origin/feature/issue-15     ↑1 ↓0 │
│   (Issue #15)  (PR #16)                                             │
│   1 failing, 1 successfull checks                                   │
│   [phpunit] [feature-tests]                    [All]  (border=pass) │
│ ● queue             (filled green = running)                        │
│ ○ phpunit           (open green = passed)                           │
│ ○ npm               (open red = crashed)                            │
│ > Terminal 1                                                        │
│ ✦ Claude Code (Python")                                             │
│ ✦ old-agent                                        (local)          │
└───────────────────────────────────────────────────────────────────┘
```

Legend:

- `▾` / `▸`: expanded / collapsed chevron (`WorkspaceCardView.header`). The
  chevron sits in a fixed width slot and the header aligns on the first text
  baseline, so the project name keeps the same position whether the card is
  collapsed or expanded. The ahead/behind block is below the header, so whether
  it has one row or two never moves the name.
- `origin/... ↑a ↓b`: `AheadBehindView`, one row per comparison, label plus the
  up (ahead) and down (behind) counts. When the row is behind (`↓b` with `b > 0`)
  the down arrow and its count turn red (`AheadBehindView.behindColor`), since a
  behind count is the one number on the card that asks the user to pull; the label
  and the ahead group stay secondary. The counts never wrap; when a row is short
  of room its label truncates in the middle instead.
- `10`: `UncommittedCountView`, the number of uncommitted paths: every line of
  `git status --porcelain`, so staged, modified, deleted and untracked paths alike
  (ignored paths are excluded by git, and a new untracked directory is one line,
  so it counts once). It is red whenever it shows
  (`UncommittedCountView.color`), and a clean tree draws nothing, not a `0`, so a
  tidy workspace stays quiet. It sits on the last ahead/behind row, its leading
  edge aligned with the project name. A repo with neither a base nor an upstream
  comparison has no rows, so the count takes a line of its own:

  ```
  │ ▾ scratch                                                         │
  │   3                                                               │
  ```

  The count comes from the `.workingTree` check (the same `git status` that
  fingerprints the tree for test staleness), which is local and runs on the fast
  tier while the card is expanded, so an edit shows within one Fast interval (15
  seconds by default) without waiting for a fetch. A failed `git status` leaves the
  last count in place rather than reading as a clean tree. The control channel's
  state carries the count as `uncommitted` in the `git` object, always, 0 for a
  clean tree. A remote card draws it as a local one does, since it draws from that
  state, and labels its two ahead and behind rows with the names of the refs the
  other Mac counted against (`upstream_ref`, `base_ref`).
- `(Issue #N)` / `(PR #N)`: filled pills from `IssuePRLineView`. When no issue is
  linked to the branch, the issue pill is replaced by the branch name rendered as
  plain, secondary text (no pill), so the line always shows some branch context. The
  pill fill defaults to a faint accent wash and the text to a fixed `#5fdeff`, and both
  are configurable in Settings > Colors (the Issue/PR pill pair, see SettingsView.md).
- `1 failing, 1 successfull checks`: `ChecksLineView`, drawn from the model's
  `GitChecks`. The wording is its `summary`, which the serving side writes
  (`ChecksSummary.summaryText`). The line color follows the counts
  (`ChecksLineView.status(of:)`, the rule of `ChecksSummary.status`):
  red on failures, yellow while checks are still pending (nothing failed yet),
  green when everything completed without failures. When the branch has an open
  pull request the summary comes from `gh pr checks`; when it does not, it comes
  from the branch head commit instead, so a pushed branch surfaces its CI before
  a PR exists. The branch source is a single `gh api graphql` query for the
  commit's `statusCheckRollup` (`GitInfoService.ciChecks(for:branch:)`), the same
  source GitHub's own UI and the PR path use. The rollup keeps only the latest
  run per check suite and context and already merges both check systems in one
  list of contexts: `CheckRun` nodes (GitHub Actions and GitHub-App integrations)
  and `StatusContext` nodes (the legacy commit status, status-based CI such as
  CircleCI). Because it dedupes per suite, a branch head that has not moved is not
  inflated by stale check suites (for example a fresh Dependabot suite pinned onto
  the same commit on every scheduled run). The summary names the failing,
  cancelled, passing and pending counts, in that order. Skipped checks still count
  toward the total but are never named, so a branch whose checks were all skipped
  renders the line empty. The line is absent only when there are no checks at all
  (a null rollup), when the branch has no pushed commit (a null object), or when
  the request fails.
- `[phpunit] [feature-tests] ... [All]`: `TestProcessesLineView`, the test
  buttons flowing and wrapping on the left with an `All` button pinned to the
  top right. Rendered only when the workspace defines at least one test
  (`!tests.isEmpty`); each button's border reflects the last outcome (green
  passed, red failed, neutral for never-run/stale) with a spinner while running.
  The tests are the `jobs` part's. Clicking a test button runs that test
  (`actions.jobs.start`); `All` runs every test (`actions.jobs.runAllTests`) and
  never shows a spinner itself; a button's context menu offers Run, Cancel (while
  running), Open log (`actions.jobs.openLog`, which puts in the pane a
  `ProcessLogRef` of the card's section whose job has the kind `.test`), Clear log,
  and, on this Mac's section only, Copy ID for agent.
  See `TestProcessesLineView.md`.
- `●` / `○`: process status dot (`ProcessRowView`, from the process's row of the
  `jobs` part). Filled = running, open = not running; green = success/healthy, red
  = failed, gray = neutral. Every action of a process row, test button and check is
  a request on the section's store through its `SectionRequests` (`JobActions`),
  so a refusal is said in the section's banner in the serving Mac's words.
- `>`: terminal row glyph. `✦`: Claude row glyph (`TerminalRowView`).
- Each row's leading glyph sits in a fixed width slot the size of the header
  chevron's, so it lines up in the same left gutter as `▾` and the row's label
  aligns with the project name and the pills, checks, and test lines above it.
  There is no leading rule grouping the rows.
- The `>` and `✦` glyph is green while its terminal or agent is actually running
  (`ProjectStore.isSessionRunning`: a plain terminal while its shell is live, an
  agent while its foreground job is the agent rather than the shell), so a live
  session stays identifiable even when another row is the one selected in the pane.
  An exited row dims, and a row that is neither yet (unspawned, or not started in
  this run of the app and not yet answered by the job poll) stays neutral rather than
  claiming to run. A row the app has just started is green at once, before any poll. This is a positive signal,
  unlike `runState`, which stays optimistically "running" when it has no job info.
- Hovering a row reveals trailing action buttons. A running terminal or Claude row
  shows stop (■) and restart (↻); one that is not running shows play (▶) in their
  place. Either way a terminal or Claude row ends with a trash (🗑) button. A process
  row is different: it never has a trash button, and instead adds a log button to its
  start/stop/restart set (see `ProcessRowView.md`). A plain
  click on a process row is a no-op, while a plain click on a terminal or Claude row
  activates it (`actions.activate`), which shows it in the terminal pane beside the sidebar.
  For a local row the action is a request on the local store, and the window selects
  the row itself (`SectionActions.selecting`), as it does for a row of another Mac,
  because the control channel selects nothing. The pane then shows the session the
  row has.

  A click on a row whose terminal has stopped reopens it: `activate` starts a row
  that has no running session, and the row is selected when it has answered. The
  service says itself that the terminal is gone, because its record of a dead
  terminal survives so the last screen stays readable; see `docs/terminal.md`. A terminal that stops while it is on screen
  leaves the pane on a stopped screen with its own Restart button; see
  `ContentView.md`.
  Terminal buttons are wired here to the section's `activate` (play), `stop` (stop),
  `restart` (restart), and `close` (trash). Stop and close are
  deliberately distinct: stop terminates the session but leaves the row so it can be
  reopened, while trash removes the row and its terminal. In every section, the
  local one included, they are requests on the section's `WorkspaceStore`: stop is
  `stop(terminal:)`, which ends the session on the serving Mac and keeps its row
  (there `ProjectStore.stopTerminal`, through the service's `stop`, which keeps the
  last screen), restart is `restart(terminal:)`, and trash is `close(terminal:)`
  (there `ProjectStore.closeTerminalThrowing`), each naming the row by its id. The
  four are among the nine requests every section has, and
  not optional, because their buttons are drawn on every row. The card starts an
  action and does not wait for it. The section's actions await it
  (`SectionActions.requests`) and put a failure in the window's alert. Meanwhile a
  connection's section is busy by itself, and for the Local section the whole
  sidebar is. See `ProcessRowView.md` and `TerminalRowView.md`.
- A terminal or Claude row's context menu offers "Rename" (terminal rows only),
  "Copy ID for agent", and "Close terminal". Its items come from
  `TerminalRowMenu.items(kind:actions:)`, a pure type, so which of them a row offers is
  asserted in CI (`TerminalRowMenuTests`) rather than only checkable by right
  clicking one, the same way the header menu comes from `WorkspaceMenu`.
  "Rename" is offered where the window's rename dialog is set (`actions.askRename`),
  which is every section, so a row of another Mac can be renamed too. There is no
  "Remove": closing a row is "Close terminal", and a row of the config is deleted on
  the workspace's Edit page.
- "Copy ID for agent" copies the row's session id to the pasteboard. That is the
  `session_id` the MCP tools resolve, so pasting it into a prompt points another
  agent straight at this session's output. See `docs/mcp.md`.
- "Close terminal" ends the session and removes the row, so no shell is left running
  that nothing can reach (`ProjectStore.releaseOrphaned`).
- `!`: a red freshness marker (`exclamationmark.circle.fill`), shown only when one
  or more of the workspace's checks in the `jobs` part says action is needed
  (`actionNeeded`, `JobWorkspace.checksNeedingAction`). Clicking it opens a popover
  (`FreshnessDetailView`) listing each check that tripped, with its `message` and
  its `detail` (the command's output). Both are drawn as the row carries them: a
  check's verdict arrives a turn after its run ends, so nothing is derived from its
  state. When every check is clean, or none are configured, no marker is shown. The
  marker sits in the header beside the name, so it stays visible whether the card
  is expanded or collapsed. The verdicts are the last run of each check, from the
  `.freshness` periodic check or from Run in the Checks menu (a running check has Stop
there, and Run on one that runs does nothing); see
  `docs/periodic-checks.md` and the `checks` key in `docs/wietty-json.md`. A card
  of another Mac shows it as a local one does; a Mac that sends no `jobs` part
  shows none.
- `(local)`: a row tracked locally but absent from `wietty.json`, kept alive
  after an external removal (`TerminalRowView`, `isLocalOnly`, from the live row's
  `localOnly`, which the channel carries as `local_only`, in a card of any section).
- `⟳`, the shield and the triangle: the markers of the workspace's `config`, drawn
  after the name in that order and before the red `!`, from
  `WorkspaceCardView.markers(_:)`. `⟳` (orange) is there while `wietty.json` changed
  on disk, and a click sends `config.apply`; when that succeeded and the file's lines
  then wait, the approval sheet opens on this client (only here). The shield (`exclamationmark.shield.fill`,
  orange, "wietty.json has lines that wait for approval. Click to read them.") is
  there while lines wait for approval, and a click opens the window's approval sheet
  (`ConfigActions.askApproval`). The triangle (`exclamationmark.triangle.fill`,
  yellow) is there while the file cannot be read, with the reason as its help text and
  no click.
- The card draws no background of its own by default. When it owns the terminal the
  pane is showing (`isActive`, any of its rows selected) and the user set an "Active
  workspace background" in Settings › General › Colors, it fills with that colour, and
  an "Active workspace foreground" colours its text (`WorkspaceHighlight`, read through
  `EnvironmentValues.sidebarColors`). Both are absent until set, so an untouched
  install draws the card exactly as before.

## The workspace header's context menu

Right clicking the header opens this. The items come from
`WorkspaceMenu.items(actions:agents:config:card:)`, a pure type, so which of them a card
offers and in what order is asserted in CI (`WorkspaceMenuTests`) rather than only
checkable by right clicking one. An item is in the list when the section has its
action. The menu below is that of a section with every action, which is the local
one.

```
┌────────────────────────┐
│ Add Terminal           │┌────────────────────────────┐
│ Add Agent            > ││ Claude                     │
│ Add Agent with args  > ││ Codex                      │
│ Checks               > │└────────────────────────────┘
│ Add workspace...       │  one entry per configured agent,
│ ────────────────────── │  from Settings › Agents
│ Edit workspace...      │
│ Rename workspace...    │┌──────────────────┐
│ Reset name             ││ lint           > │┌──────────────┐
│ Group                > ││ deps           > ││ Run          │
│ Enable config sync     │└──────────────────┘│ Stop         │
│ Remove                 │                    │ ──────────── │
└────────────────────────┘                    │ Open log     │
                                              │ Clear log    │
                                              └──────────────┘
   (Checks: one entry per configured check)

  Group >  ┌────────────────────┐
           │ ✓ Work             │  the store's groups, in the server's order,
           │   Home             │  the workspace's own marked
           │   None             │  marked when it has no group
           │ ────────────────── │
           │ New group...       │
           └────────────────────┘
```

- Everything above the separator adds something; everything below it acts on the
  workspace itself. "Remove" sitting among the "add" entries is how a click meant
  for one lands on the other.
- "Add Terminal" (`actions.openTerminal`) opens a plain terminal row.
- "Add Agent" (`actions.openAgent`) starts one of the section's agents with that
  agent's default arguments. "Add Agent with args" (`actions.askAgentArguments`) is the
  same list, and asks what to run it with first; the dialog is described under
  "Overlays and alerts" in `ContentView.md`. Both submenus list the section store's
  `agents` (the control channel's `agents` part), so an agent added in Settings
  appears under both, and a remote card lists the other Mac's agents. When the list is
  empty, a card, local or remote, offers "Claude" by name (`actions.openClaude`) in
  their place, and no submenu: a Mac of 2.0.0 sends no list, and a Mac with no agents
  sends an empty one.
- "Checks" is a submenu over the workspace's configured `checks` (from
  `wietty.json`, as the `jobs` part lists them), one entry per check, each itself a
  submenu offering "Run" (`actions.jobs.start`, `job.start` with the check's
  `JobRef`, runs that check now, past the cache of the scheduled freshness tick, and
  its result drives the `!` marker as a scheduled run's does; on a check that runs
  it sends nothing), "Stop"
  (`actions.jobs.stop`, `job.stop`, enabled only while the check runs, so a check
  waiting on input that never comes can be ended; a stopped run records no result),
  "Open log" (`actions.jobs.openLog`, puts that check's log in the pane, the same log
  view a test or process row uses), and "Clear log" (`actions.jobs.clearLog`,
  `job.clear_log`, empties that check's log on the serving Mac). Offered in every
  section whose store has a `jobs` part, this Mac's and another's. A
  check runs as a `short_running` `ManagedProcess` held by `CheckSupervisor`, on the
  menu and on the tick alike, and every run clears the log first, so the log is the
  last run's. With no checks configured the submenu
  holds one disabled line pointing at `wietty.json` (`WorkspaceMenu.noChecks`), for
  the same reason a disabled line stands for nothing to run.
- "Add workspace…" (`actions.addWorkspace`) is the `+` in the Local header, offered here
  too because a right click on a card is where a user already is when they want one
  more.
- "Edit workspace…" (`actions.config?.edit`) puts this workspace's own page in the pane,
  the way the gear puts the app's settings there. See `WorkspaceSettingsView.md`. It is
  offered in every section whose store has a `config` part, this Mac's own and another's:
  the page edits through that section's store.
- "Rename workspace…", "Reset name", "Group" and "Remove" manage the workspace on the
  section's store, and are offered only where that store manages
  (`management.canManage`): in every section of a Mac that sends a `groups` part,
  this Mac's own and another's, and in none of a Mac of 2.1.0. Each is a request on
  the section's store, and a failure shows in the section, not in an alert
  (`SectionRequests`, see "The sidebar" in `ContentView.md`).
- "Rename workspace…" (`actions.renameWorkspace`) opens the rename dialog, described
  under "Overlays and alerts" in `ContentView.md`.
- "Reset name" (`actions.resetWorkspaceName`) is there only for a workspace with a
  name of its own (`management.canResetName`), and sends `workspace.rename` with no
  name.
- "Group" (`actions.setWorkspaceGroup`) is a submenu of the store's groups and None,
  the workspace's own marked; picking one sends `workspace.set_group`. "New group…"
  (`actions.askNewGroup`) asks a name, creates the group and puts the workspace in it.
- "Enable config sync" (`actions.config`) appears only while the workspace's `config`
  entry says sync is off, since sync can only be turned on. It sends `config.enable_sync`
  on the section's store, for this Mac and another alike. A file already on disk is
  adopted, and when its lines then wait the approval sheet opens. It is not offered without an
  entry (a Mac of 2.3.0), and not for a file that exists and cannot be read.
- "Remove" (`actions.removeWorkspace`) asks first, naming the workspace and how many
  of its terminals run, and then sends `workspace.delete`, which drops the workspace
  and its rows and closes their terminals too.

A remote card offers "Add Terminal", the two agent submenus over that Mac's agents
(or "Claude" by name when its list is empty), "Checks" when that Mac sends a `jobs`
part, and below a separator the four management items when that Mac manages.
Those are what the control channel carries.
The agent list is the serving Mac's, from the channel's state. A remote card also
offers "Enable config sync" and has the config markers when that Mac sends a `config`
part (2.4.0), and "Edit workspace…" with it (`actions.config?.edit`), whose page edits
that Mac's `wietty.json` over its store. A card of a Mac
of 2.1.0 has no item below the separator, and the separator goes with them.

The config markers and the enable action only appear for workspaces that have, or can
have, a `wietty.json`. "Enable config sync" lives in the header's context menu, shown
only while sync is off, and the serving Mac writes the file from the workspace's
current rows (or adopts a file it finds there).

## Collapsed card

Whether a card is collapsed is the serving Mac's, the same for every viewer: a tap
on the header sends `workspace.set_collapsed`, and the card flips when the state
carries it. A card of a Mac of 2.1.0 cannot be collapsed (`isCollapsible`): it is drawn expanded, its chevron slot is
left empty so the name keeps its place, and the header takes no tap.

When collapsed, the chevron flips and everything below and beside the header is
hidden: the terminal tree, the Processes group, the Issue/PR pills, the checks
line, the ahead/behind indicators, and the uncommitted count. The chevron and project name remain, and so
do the header's `⟳` and `!` markers, which are not gated by the collapsed state:
a config change or a freshness check needing attention is worth seeing on a
collapsed card too.

```
┌───────────────────────────────────────────────────────────────────┐
│ ▸ laravel-test                                                      │
└───────────────────────────────────────────────────────────────────┘
```
