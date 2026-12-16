# Periodic Checks and Scheduling

Wietty's server (`wietty-server`) continuously monitors each workspace, with or without a window open, through a tiered scheduler that runs six independent checks at different intervals depending on the workspace's state, plus one app-wide poll described separately below.

## The Workspace Checks

Wietty performs these six checks per workspace, each refreshing a different aspect of workspace information:

**Git Sync** (local)
Runs `git fetch` and computes the branch's ahead/behind status relative to its upstream. Also extracts branch metadata including any linked issue number. In addition to its scheduled runs, Git Sync is poked immediately by the `.git` watcher (see "Real-Time Git Watcher" below) so local commits and checkouts show up without waiting for the next tick.

**Pull Request Lookup** (network)
Queries GitHub for a pull request matching the current branch. Requires a non-empty branch from Git Sync to proceed. Owner and repo (also from Git Sync) are used to construct the PR URL.

**CI Checks** (network)
Fetches the CI status of the workspace's pull request from GitHub. Buckets checks into passing, failing, cancelled, skipped, and pending (in-progress checks count as pending). Requires the pull request lookup to have found a PR.

**Process Status** (local)
Re-probes daemon-kind processes that declare a status command by running that command to learn whether the backing service is up or down. Local operation, same tiering as the other checks. For a daemon with `auto_restart` enabled, a probe that finds a previously up service now down also relaunches its start command (bounded by a consecutive relaunch cap), so the poll tier also sets how quickly a dropped daemon is brought back. See the `auto_restart` note in `wietty-json.md`.

**Working Tree** (local)
Computes a fingerprint of the workspace's working tree and forwards it to `TestSupervisor`, which stales any test whose last passing run was baselined against a different fingerprint. The same `git status` also gives the uncommitted count shown on the workspace card (`GitInfo.uncommitted`). When `git status` itself fails, the check reports nothing and the previous count and fingerprint stand, rather than an empty status reading as a clean tree. Local operation, but its tier does not follow the Decision Matrix below: like the app-wide job name poll, it runs Fast whenever its workspace is expanded and Slow when collapsed, and is not sped up further by the CI-pending or needs-attention overlays (`CheckTier.swift`, `checkTier(for:collapsed:ciPending:needsAttention:)`).

**Freshness** (local)
Runs the workspace's configured freshness checks: each is a shell command (from the `checks` section of `wietty.json`) run in the workspace folder. A non-zero exit means the check needs attention, which lights the red `!` marker next to the workspace name on its card; clicking the marker lists the checks that tripped. A workspace with no `checks` runs nothing and shows no marker. A check with a `watch` file is the exception to running on every tick: once it passes, its result is remembered against the file's hash and the command is skipped until the file changes (`FreshnessService.decision`, the in-memory cache in `ProjectStore`). Local operation, tiered like Git Sync and the other per-workspace checks in the Decision Matrix below (bumped by needs-attention, unaffected by CI-pending). See the `checks` key in `wietty-json.md`.

## How a Check Runs

A check runs on one path, whoever starts it. The scheduled Freshness pass and Run now (Run in the card's Checks menu, which is a `job.start` request of a check on the control channel, so the same from this Mac's window, another Mac's or an iPad) both start the same `short_running` `ManagedProcess`, held by `CheckSupervisor`, in a login shell on a pseudo terminal in the workspace folder, with the workspace wide `shell_init` ahead of the command. Every run starts by clearing the check's log, so the log is the output of the last run. When the run ends, `CheckSupervisor` records its result: the check needs attention when the command exited with anything but 0 (or could not be launched at all), the message is the check's `message` (or its name when that is empty), and the detail is the end of the run's log: its last 100 lines, cut further from the front to at most 16 KiB of UTF-8 (never inside a character), then trimmed (`CheckSupervisor.detailLineLimit` and `detailByteLimit`). The whole output stays in the check's log; the detail is kept small because the control channel's `jobs` part carries it to every client whenever any job's log moves. A run that is stopped before it ends records nothing, and the result before it stands. The `!` marker and its popover are drawn from these results, which reach every section as the check rows of the control channel's `jobs` part (`action_needed`, `message`, `detail`); there is no second store of them.

The pass goes through a workspace's checks sorted by name, one after another. For each it asks the cache first: a check whose remembered pass still stands (same `watch` file hash, same command and `shell_init`) runs nothing. Otherwise it runs the check and waits for its end; a pass with a `watch` file is remembered, a failure never is. A check that is already running, because Run now started it, is skipped by the pass. Run now always runs, past the cache, and forgets the check's remembered pass first, so a Run now that fails is not hidden by an older pass on the next tick, and that tick runs the check again.

A check carries no `env`, and it gets none of the `WIETTY_*` variables a process or test gets: a reference to one expands to nothing in the shell, and a check is never refused for an unset variable the way a process is.

Three things differ from a command run outside a terminal, and are accepted:

  * **stdout and stderr together.** The pseudo terminal merges them, so the detail and the log hold both.
  * **A terminal is attached.** A program can colour its output or redraw a line with a carriage return; the log strips the colour codes and keeps the last state of a redrawn line, so the detail is plain text.
  * **The terminal never gets input.** A command that opens a pager (for example `git log` with more than a screen of output) or asks a question waits for an answer that never comes. The check then shows as running, and Stop in its Checks submenu ends it; until then that workspace's scheduled checks wait behind it, and nothing else does: each workspace's pass of checks runs in a task of its own, so git sync, the pull request and CI lookups, the process status probes, the working tree, the job name poll and the other workspaces' checks go on. A pass of a workspace never starts while its previous one is still in flight. There is no timeout.

## The App-Wide Job Name Poll

One further check does not belong to a workspace. The terminal's model on the server reports a terminal's title and its bell as they happen, but nothing reports its foreground command, so the only way to learn that an agent started or exited is to ask. The poll is therefore scheduled once per tick for the whole app rather than once per workspace (`JobPoll`), and `ProjectStore` is handed it as a closure (`GhosttyStack.pollJobs`).

It costs no fork: one `tcgetpgrp` on each terminal's pty master plus one `proc_name`. It does nothing else: a remote viewer's first paint and an MCP read are answered by each terminal's screen model, which is kept current by the terminal's own output rather than by this tick (see `docs/terminal.md`).

Its tier ignores the CI-pending and needs-attention overlays, because a single workspace's state must not speed up or slow down a poll that serves all of them. It runs Fast while any workspace is expanded (an agent's status is on screen) and Slow when every workspace is collapsed. Both Instant triggers reset it, so expanding a card or pressing refresh updates agent status straight away.

A row the app starts does not wait for this poll. Opening a terminal or agent row (including through the MCP `spawn_agent` tool), reopening a dead one, typing an agent back into its live shell, and Restart all record an assumed job for the row the moment they start it (`ProjectStore.markLaunched`), so its glyph turns green and its Stop button appears at once. An agent row's assumed job is its executable's name (`claude`, `codex`), and a plain terminal's is its shell. The value is never empty, which would read as the terminal having ended, and never a shell name for an agent row, which would read as the agent having exited. The next tick replaces it with the real foreground job. The price is that an agent that fails to start (not on the PATH, or exiting at once) shows as running until that tick, up to 15 seconds, or 300 seconds with every workspace collapsed.

## Tiers and Intervals

The scheduler uses four run modes:

**Fast** (15 seconds, default)
Used when a workspace needs urgent monitoring. Shortest interval.

**Normal** (60 seconds, default)
The baseline interval for expanded (visible) workspaces at rest.

**Slow** (300 seconds, default)
Used for collapsed (hidden) workspaces where changes are less urgent to detect.

**Instant** (immediate, event-driven)
Not a repeating interval. Triggered by specific user actions:
  * Un-collapsing a workspace runs all six of its checks immediately, then returns to the normal schedule. The app-wide job name poll is reset alongside them.
  * The manual refresh button (in the sidebar's top bar) runs all checks across all workspaces immediately, including the app-wide job name poll. For a workspace whose scheduled pass of freshness checks is still in flight it starts no second pass: that workspace's checks are run by the pass already going.

Note: Collapsing a workspace does not trigger Instant checks.

## Configurable Intervals

The three repeating intervals (Fast, Normal, Slow) are configurable on the "General" tab of the settings panel (the gear in the bar above the pane, or ⌘,). Only these three durations are user-editable; Instant remains event-driven and not a separate duration. Settings edits take effect on the next scheduler tick.

The valid ranges are:
  * Fast: 5 to 600 seconds
  * Normal: 10 to 3600 seconds
  * Slow: 30 to 86400 seconds

Intervals are clamped to these ranges and persisted automatically.

## The Decision Matrix

The scheduler decides each check's tier by examining the workspace's current state. The tier determines how soon the check runs next.

**Base Tier**

When the workspace is collapsed, Git Sync, Pull Request, CI Checks, Process Status, and Freshness default to Slow (300s). When expanded, they default to Normal (60s).

**Tier Bumps**

Two overlays can bump a check one tier faster (from Slow to Normal, or from Normal to Fast). These bumps are cumulative and capped at Fast (the fastest interval).

  * CI-pending: When the pull request has pending or running CI checks, the CI Checks check bumps one tier faster. Does not affect other checks.
  * Needs-attention: When a terminal session in the workspace has sent a bell signal, Git Sync, Pull Request, CI Checks, Process Status, and Freshness all bump one tier faster. Working Tree and the app-wide job name poll are not part of this overlay; they use the simpler two-tier rule described above.

**Matrix Table**

The table below applies to Git Sync, Pull Request, CI Checks, Process Status, and Freshness. Working Tree and the job name poll are not shown; see their own sections above. Freshness follows the Git Sync column (bumped by needs-attention, unaffected by CI-pending).

| Workspace State | Git Sync | Pull Request | CI Checks | Process Status |
|---|---|---|---|---|
| Collapsed, no needs-attention, CI settled | Slow | Slow | Slow | Slow |
| Collapsed, needs-attention, CI settled | Normal | Normal | Normal | Normal |
| Collapsed, no needs-attention, CI-pending | Slow | Slow | Normal | Slow |
| Collapsed, needs-attention, CI-pending | Normal | Normal | Fast | Normal |
| Expanded, no needs-attention, CI settled | Normal | Normal | Normal | Normal |
| Expanded, needs-attention, CI settled | Fast | Fast | Fast | Fast |
| Expanded, no needs-attention, CI-pending | Normal | Normal | Fast | Normal |
| Expanded, needs-attention, CI-pending | Fast | Fast | Fast | Fast |

## Instant Triggers

Un-collapsing a workspace or pressing the manual refresh button causes all affected checks to run immediately:

  * **Un-collapse:** When you expand a collapsed workspace, all six of its checks are marked as due and execute at once, together with the app-wide job name poll. This is useful for quickly verifying the current state after the workspace was hidden.
  * **Manual Refresh:** The refresh button (↻) in the sidebar's top bar resets all checks in all workspaces as due, plus the app-wide job name poll, then executes them. This is a full sync across the entire project. The button sends `git.refresh` on the control channel, which starts this and answers at once. One pass runs at a time, and a press during a pass is followed by exactly one further pass (see `docs/remote-access.md`, "Methods").

## Dynamic Tier Recomputation

The scheduler evaluates each check's tier on every tick (every Fast interval, 15 seconds by default). This means the decision matrix is recomputed live from the current state. If CI checks settle (all pass or complete), the CI Checks tier drops back to Normal or Slow on the next tick. Similarly, if needs-attention is cleared, the tier drops back to baseline. This ensures the scheduler naturally reflects reality: slow builds do not stay on Fast forever once they complete.

## Fixed Matrix

The tier decision matrix is built into the application code and cannot be customized by users. The rules live in `CheckTier.swift` in the `checkTier(for:collapsed:ciPending:needsAttention:)` function. Changing the matrix requires a code change and rebuild.

## Real-Time Git Watcher

Polling alone means a local commit or branch switch is only reflected on the next due Git Sync, up to one Fast interval late. To make local git actions feel immediate, the app also runs a lightweight file-system watcher over each workspace's `.git` (`GitDirWatcher`), built on the same `DispatchSource` pattern as the config-file watcher.

This is a hybrid design: the watcher does not replace polling and does not parse git state itself. It is purely a "re-read now" signal. On any observed change it marks that workspace's Git Sync check as due and runs due checks immediately, so the branch and ahead/behind counts refresh in near real time. The poll stays in place because it is the only way to see changes that are not local disk events (for example a teammate's push, which appears only after the next `git fetch`).

**What it watches.** Two stable paths, each armed with its own source:

  * `.git/logs/HEAD` (the reflog) is appended in place on every HEAD movement (commit, checkout, reset, merge, rebase), which makes it a reliable, non-replaced signal for the two most common local actions.
  * `.git/refs/heads` (a directory) changes on branch create/delete and on the ref update a commit performs.

**Scope and behavior.**

  * Only Git Sync is poked. Pull Request and CI Checks stay on their poll cadence, so a burst of local commits never triggers GitHub network lookups.
  * A single git action can touch several watched paths at once, so events are coalesced (debounced ~300ms) into a single re-read.
  * The watcher is best-effort and degrades gracefully to polling. If `.git` is absent, or is a file rather than a directory (worktrees and submodules store `.git` as a file), or a path cannot be opened, that path is skipped and the workspace simply keeps relying on the scheduled checks.
  * Remote pushes from other people, and local pushes to `origin`, are not reliably local disk events for this watcher, so they remain poll-dependent by design.

## Out of Scope

Three other real-time systems are not part of this periodic scheduler:

  * **Terminal session events:** A terminal's exit (reported by the service that reaps it) and its title and bell (reported by the terminal's model on the server) arrive as they happen and update the app immediately. The foreground job name has no signal at all behind it, which is why it is the one terminal fact that is polled (see "The App-Wide Job Name Poll" above).
  * **Config file changes:** The server watches the `wietty.json` file in each workspace folder. Changes are detected event-driven and reconciled immediately, without waiting for a scheduled check.
  * **App self-update check:** The UpdateService checks for new app versions on a separate schedule, unrelated to workspace checks.
