# The `wietty.json` File

Each workspace can hold one `wietty.json` in its root folder. It is the per
workspace configuration file: it names the workspace, lists the terminals and
agents to lay out, and declares the supervised processes and
test-processes Wietty runs.

This document covers the file format and how the file is created and maintained.
For how processes actually behave once declared (kinds, status dots, the log
window, environment and PATH), see the "Processes" section of the top level
`README.md`.

## The file runs commands, so it is agreed to first

Most of this file is shell lines Wietty will run in the workspace's folder, as you:
an agent's `type` is typed into that row's shell, a process or test `command` is run
by the supervisor, a `checks` command is run on the poll tick, `shell_init` runs before
the process, test, and check commands (not the typed `type`), and a process with
`auto_start` needs no click at all.

A file the user wrote is not the only kind there is. A `wietty.json` arrives with a
clone, and nothing in the file says which kind it is, so the first time a workspace's
file asks to run a line nobody has agreed to, Wietty shows it and waits to be asked.
Nothing from the file is applied until then: not the rows, not the process definitions,
and above all not an `auto_start`.

Who is asked, and when: the window asks, for a workspace of any section (this Mac's or
another's), when the user presses the marker on the workspace's card (`!` with a shield),
by itself right after an add whose answer says the new workspace's file needs approval
(`needs_approval`, once the folder browser has closed), and by itself after a click on the
card's ⟳ (`config.apply`) or an Enable config sync from the card's menu that succeeded and
left lines waiting, on the client that clicked. Every other client only shows the marker,
and is asked on a click on it. Return does not allow: Allow is not the default button, and Escape is Not now. It never opens unasked at launch,
and nothing else opens it. The Edit workspace page opens no sheet: it shows the waiting
lines itself, with Allow. Allow sends the lines the sheet shows (`config.approve`), and
the sheet closes when the workspace's state says nothing waits any more, or shows the lines
that still do. Not now, or closing the sheet any other way, sends nothing and remembers
nothing: the workspace stays in the sidebar with its file unapplied, the marker stays on
its card, and pressing it asks again. A Mac that sends no `config` part (before 2.4.0) is
never asked about.

The answer is remembered per workspace as the set of lines agreed to, so removing a
row, renaming the workspace or reordering entries never asks again, and a line nobody
has seen always does, including one added to a file approved long ago. Turning sync
on from the app writes the file from what the workspace is already running, so it
agrees to those lines on your behalf. The default agent `type` is not a line the file
chose, so it is never asked about.

Approval is held per workspace, so several workspaces can wait at the same time (after
a launch, each one that was never agreed to waits with its own lines), and each of
them stays on the workspace's state, and the window's one sheet asks about the workspace
whose marker was pressed. While a workspace waits, a change of its file on disk
does not apply anything: the lines that wait become the new list, so a line added meanwhile
is on it. A file changed to hold only lines already agreed to leaves nothing waiting, but
the change still waits for an apply, like any change on disk. Approving a list that is
no longer the file's agrees only to those of the lines sent that still wait, and leaves the
new line waiting. A line that does not wait is never agreed to in advance, so a file that
brings it later asks again.
Approving a workspace with nothing waiting does nothing, so two viewers agreeing at once
is not an error. Turning sync on in a workspace whose file already exists (made outside
Wietty) never writes over it: the file is adopted and read the same way, so its lines wait
for approval, and the request succeeds: sync is on, and the lines that wait or a read
error are the workspace's state.

A file that cannot be read (malformed, or a key missing) is the workspace's own state, with
the words that name its folder and the key. It is no alert, and it takes the lines that
waited off the workspace until the file reads again. Deleting the file turns sync off for
the workspace and drops what waited and the read error; the definitions already applied
stay, and writing the file again turns sync back on as a change waiting to be applied.

See `AsciiScreens/ConfigApprovalView.md` for the prompt and `ConfigTrust` for the
rule.

## Location and naming

The file lives at the root of the workspace folder:

```
<workspace>/wietty.json
```

The filename is fixed. A workspace with no `wietty.json` still works; it just
has no persisted layout and no processes.

### Coming from itermplex

Before the product was renamed, this file was `itermplex.json` and the terminals
key was `iterm`. Neither old name is read any more, and there is no migration: a
workspace still holding an `itermplex.json` looks to the app like a workspace with
no configuration at all, and a file that still uses `iterm` fails to parse because
a required key is missing. Rename the file, rename the key, and the contents carry
over unchanged.

The two cases fail differently, and only one of them says anything. A leftover
`itermplex.json` is silent, because a workspace with no `wietty.json` is a
supported state and the app cannot tell the two apart. A `wietty.json` that still
uses `iterm` is the workspace's own read error, naming the folder and the key, and no alert:

```
genotool: wietty.json is missing the required "terminals" key. A workspace
written before the rename lists its terminals under "iterm". Rename that key
to "terminals".
```

Commands in the file that referred to `$ITERMPLEX_*` variables need renaming too.
They are `$WIETTY_*` now, and an unrenamed one expands to nothing rather than
failing. See [Variables](#variables).

## How Wietty uses the file

The file is the source of truth. Wietty reads it and reflects it in the
workspace card.

- **Terminals and agents are kept in sync.** When a file exists (sync is on), the
  app writes the file to mirror the workspace's current rows, and it applies edits
  you make to the file back into the layout.
- **Processes, tests and checks are preserved across rewrites.** When the app rewrites
  the file for a row change, it writes back the process, test and check definitions it
  last read, so definitions you added by hand are not lost.

There are two ways to change the file: edit it on disk, or edit it in the app from
"Edit workspace…" in the workspace's card menu.

When you edit the file on disk, a file watcher notices and the workspace card shows
a change indicator. Clicking it applies the change: new processes appear, removed
ones are dropped, and changed commands take effect on the next start.

The "Edit workspace…" page (see `AsciiScreens/WorkspaceSettingsView.md`) edits every
section of the file: `shell_init`, agents, terminals, processes, tests and checks. It
does so for a workspace of this Mac and of another Mac alike, because every edit is a
request on the control channel (the `config.*` methods) to the Mac that serves the
workspace, which writes the file. That is the reverse of the read path, writing the same
pretty-printed, defaults-omitted file described below. Because the file runs shell lines,
an edit made on the page is also agreed to on your behalf (see [The file runs commands](#the-file-runs-commands-so-it-is-agreed-to-first)),
so it never raises the approval prompt: typing the command here is the consent. The
editors only appear once sync is on and nothing waits: a workspace with no `wietty.json`
shows an "Enable config sync" button instead, one whose file waits for approval shows
those lines with Allow, and one whose file cannot be read shows the reason.

The store itself refuses an edit it cannot apply, whoever asks for it (the control
channel's `config.*` methods, which every section's page sends and which `ControlDispatcher`
answers with the refusals listed in `remote-access.md`, "Config"), and a refused edit changes nothing in memory or on disk. It is
refused while sync is off (there is no file to keep in step), while the file's lines
wait for approval (an edit would approve them unseen) and while the file cannot be
read (an edit would write over it). Each edit also refuses an empty or taken name or
slot, an edit of an item or row that was renamed or removed meanwhile, and a position a
kind has no row at, each with its own reason. An edit takes effect everywhere or
nowhere: the file is written first, and only when that worked are the lines agreed to,
the supervisors handed the definitions (an `auto_start` process starts), the workspace
saved and, for a removed row, its terminal closed. A file that cannot be written is a
refusal too, and then nothing has changed: the rows and definitions are as they were, so
the same edit can be tried again. Renaming or moving a row keeps the row, so a running
session stays with it. The page shows every refusal in the server's words, in the banner
of the workspace's section and on top of the page, and a refused save keeps its form open.

A row opened, closed or renamed while the file waits for approval or cannot be read is
not written to the file: that would destroy the lines nobody has decided on, or a file
you are still fixing. After the file is approved or fixed it is applied as it stands, so
such a row comes back as the file says (a row closed meanwhile returns as a declared
row, a renamed terminal row has its slot from the file again).

The app writes the file pretty printed, with sorted keys and a trailing newline, so
it stays stable and diff friendly. Array order (agents, terminals) is preserved as
written. Slashes are left unescaped, so a command path reads as
`/usr/local/bin/fork`, not `\/usr\/local\/bin\/fork`. A process or test definition
is written with only the fields you set, plus the required `command` (and, for a
process, its `kind`, which is always written even when it is the default
`long_running`). Fields left at their default (for example `auto_start`,
`allow_empty_vars`) and empty collections (`env`, `restart_when_changed`,
`shell_init`) are omitted rather than spelled out on every rewrite.

## Creating the file (build)

There are two ways to get a `wietty.json`:

1. **Let the app create it.** Enabling sync for a workspace writes a fresh
   `wietty.json` from the workspace's current terminals and agents. From then on
   the app keeps it in sync.
2. **Write it by hand.** Create the file in the workspace root with the keys below.
   The app picks it up (sync is considered on whenever the file exists) and starts
   watching it.

A minimal file:

```json
{
  "agents": [],
  "terminals": [],
  "processes": {},
  "tests": {},
  "checks": {},
  "shell_init": []
}
```

## Top level keys

`agents` and `terminals` have no default: a file missing either is rejected with the
read error shown above, rather than read as a workspace with none. The rest may be left
out.

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `name` | string | folder name | Display name for the workspace card. A name typed into "Rename workspace…" is stored locally and wins over this one. |
| `agents` | array | required | Agent sessions to lay out, in order. |
| `terminals` | array | required | Terminal sessions to open, in order. |
| `processes` | object | `{}` | Supervised processes, keyed by name. |
| `tests` | object | `{}` | Test-processes, keyed by name (run-to-completion checks). |
| `checks` | object | `{}` | Freshness checks, keyed by name. |
| `shell_init` | array | `[]` | Shell lines run before every process, test, and check command. |

### `name`

Optional. Overrides the workspace card title. When absent, the folder name is used.

### `agents`

An ordered list of agent rows. Each entry is an object:

```json
"agents": [
  { "slot": "Design the sync feature", "type": "claude" },
  { "slot": "codex1", "type": "codex --model o3" },
  { "slot": "Claude 5", "type": "claude", "prefix": "[default]", "fixed_naming": false }
]
```

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `slot` | string | required | The row's stable label and identity. |
| `type` | string | required | What the row runs: the line typed into its shell. `claude` is the default and what every file written before agents were configurable says. |
| `fixed_naming` | bool | `false` | When `true`, the row always shows `slot` and ignores the title the agent reports. When `false` (the default), the row keeps the dynamic behavior below. Agent rows only. |
| `prefix` | string | `""` | Always prepended to the displayed name, with a single space, whatever the name is. Empty means no prefix. Agent rows only. |

A row started from Settings › Agents is written down with the line that agent
runs, so a workspace that syncs its file keeps a Codex row a Codex row. A `type` of
`claude` means the row carries no line of its own and runs `claude`, which is what
a hand written file means by it too.

Editing a `type` changes what the row runs from its next start, and only while the
row is idle. A row with a session open keeps the line it was started with, because
a file older than configurable agents says `claude` for every agent row and
applying that to a running Codex row would leave it typing `claude` into Codex.
Close the row (or restart it after the edit) to pick up a new `type`. The row's
label is not re-derived either, so a row named after the agent that opened it keeps
that name.

#### Naming an agent row: `fixed_naming` and `prefix`

By default an agent row is relabelled as it works: the moment the agent reports a
terminal title, the row's displayed name is replaced by that title. Two optional
fields control the name. Both apply to agent rows only; terminal rows are unaffected.

`fixed_naming` (default `false`) decides whether that dynamic relabelling happens.
Left `false`, the row keeps the default behavior and follows the reported title.
Set `true`, the row always shows its `slot` and ignores the reported title, so it
stays pinned to its configured name.

`prefix` (default `""`) is prepended to the displayed name, with a single space,
whatever the name currently is: the `slot` under `fixed_naming`, the live title
otherwise, or a name set with a manual rename. An empty prefix adds nothing.

```json
{ "slot": "Claude 5", "type": "claude", "prefix": "[default]" }
```

shows `[default] Claude 5`, and the prefix stays put while the rest of the name
changes. Unlike `type`, both fields take effect at once, even on a running row,
because a name is a display preference rather than something the session was
started with.

### `terminals`

An ordered list of terminal rows. Each entry is a plain string, the row's label:

```json
"terminals": [ "Terminal 1", "server logs" ]
```

### `processes`

An object keyed by process name. Each value is a process definition. Full field
reference:

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `command` | string | required | The command to run, in the workspace directory. |
| `kind` | string | `long_running` | One of `long_running`, `daemon`, `short_running`. |
| `stop` | string | none | A command that shuts the process down. |
| `status` | string | none | Daemon only. An exit code based probe command. |
| `auto_start` | bool | `false` | Start the process when the workspace loads. |
| `auto_restart` | bool | `false` | Restart on unexpected exit. For `daemon` see the note below. |
| `restart_when_changed` | array | `[]` | Paths to watch (not yet implemented). |
| `env` | object | `{}` | Extra environment variables. |
| `allow_empty_vars` | bool | `false` | Run even when a referenced `WIETTY_*` variable has no value. |
| `shell_init` | array | `[]` | Extra shell lines for this process, appended after the workspace wide `shell_init`. |

Example:

```json
"processes": {
  "queue": {
    "command": "cd src && sail artisan queue:work",
    "kind": "long_running",
    "auto_start": true
  },
  "sail": {
    "command": "cd src && sail up -d",
    "kind": "daemon",
    "stop": "cd src && sail down",
    "status": "cd src && sail ps | grep -q Up"
  },
  "phpunit": {
    "command": "vendor/bin/phpunit tests",
    "kind": "short_running"
  }
}
```

`auto_restart` works differently per kind, because "unexpected exit" is detected
differently:

- A `long_running` process restarts automatically when its foreground command exits non zero
  without a stop or restart having been asked for. Rapid restarts are bounded by a
  sliding time window, so an occasional crash still restarts while a tight crash
  loop is capped.
- A `daemon` has no foreground command to watch (its start command exits once the
  service is up), so a drop is instead detected by the `status` probe, which means
  `auto_restart` for a daemon requires a `status` command. When a probe finds a
  daemon that was up now down, the start command is run again. This is bounded by a
  count of consecutive relaunches rather than a time window, because a probe fires
  only on the status poll interval: after enough consecutive relaunches without the
  service coming back the daemon is left down, and a probe that finds it healthy
  resets the count so a later drop restarts again. A daemon the user stopped is not
  resurrected, because stopping settles it to idle rather than leaving it running.
- `short_running` processes are never restarted automatically; the flag is ignored.

A process whose definition is removed from the file while it runs (an orphan) is
never restarted automatically, of any kind: not on a non zero exit, not by a status
probe, and not by a restart that was asked for before the definition went. It runs
until it stops and then leaves. If a definition of the same name comes back while it
still runs, it is an ordinary process again and `auto_restart` applies as before.

See the README "Processes" section for how each kind runs, the status dot, the log
window, and the shell environment.

### `tests`

An object keyed by test name. Each value is a test definition: a run to
completion check with no `kind`, `stop`, `status`, or `auto_start`. Exit code
0 means the test passed; any non zero exit code means it failed. Field
reference:

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `command` | string | required | The command to run, in the workspace directory. |
| `env` | object | `{}` | Extra environment variables. |
| `allow_empty_vars` | bool | `false` | Run even when a referenced `WIETTY_*` variable has no value. |
| `shell_init` | array | `[]` | Extra shell lines for this test, appended after the workspace wide `shell_init`. |

Tests are not shown as rows. They appear in the workspace card as a single
line of buttons, one per test plus a trailing `ALL` button. A button's border
color reflects the outcome of its last run: green for passed, red for failed,
and neutral (gray) when the test has never run or has gone stale. A spinner
overlays the button while that test is running. Clicking a button runs that
test; clicking `ALL` runs every test in parallel. Right clicking a button
opens a context menu with Run, Cancel (while the test is running), and Open
log, which opens the same log window used for processes.

A passing (green) test goes stale (back to neutral) when the working tree
changes, since its result no longer reflects the current code. Staleness is
computed from a fingerprint of `git status` plus `git diff`, respecting
`.gitignore`, refreshed on the app's fast poll tier while the card is
expanded. A failing (red) test keeps its red state until it passes again;
only a pass can be invalidated by a working tree change.

Known limitation: editing the contents of an already untracked file does not
mark tests stale, because git reports an untracked file only as `?? path`
regardless of what changed inside it. Adding or removing an untracked file
does change the fingerprint and does mark tests stale.

Example:

```json
"tests": {
  "php-cs-fixer": { "command": "php-cs-fixer fix -v --dry-run" },
  "phpstan": { "command": "vendor/bin/phpstan analyse" },
  "rector": { "command": "vendor/bin/rector --dry-run" },
  "phpunit": { "command": "php artisan test" }
}
```

### `checks`

An object keyed by check name. Each value is a freshness check: a shell command
run in the workspace folder on the poll tick. It is the inverse of a test. Exit
code 0 means the workspace is fine, so nothing is shown. A non-zero exit means the
check needs attention: a red `!` marker appears next to the workspace name on its
card, and clicking it opens a popover listing every check that tripped, each with
its `message` (or its name when the message is empty) and, when the command printed
anything, that output as a secondary line. That line is the end of the check's log:
its last 100 lines, at most 16 KiB, trimmed, with stdout and stderr together, because
a check runs on a pseudo terminal, and colour codes removed. The check's full log
(Open log in its Checks submenu) holds the whole output.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `command` | string | required | The command to run, in the workspace directory. Non-zero exit means attention needed. |
| `message` | string | `""` | What to do when the check trips, shown in the marker's popover. When empty the check's name is shown instead. |
| `watch` | string | none | A workspace-relative file that gates re-running. When set, a passing run is remembered and the command is skipped until this file changes. |

The command runs in a login shell rooted at the workspace folder, the same way a
process or test command does, with the workspace-wide `shell_init` prepended, so
`PATH` and your tooling resolve. Like theirs, it may end in a `#` comment: the launcher
closes the parenthesis it wraps every command in on a line of its own, so a comment
cannot swallow it. Unlike a process or test, a check carries no `env`
or `allow_empty_vars` and has no per-check `shell_init` field of its own: it is a
single line whose exit code is the whole signal. It gets none of the `WIETTY_*`
variables either (see [Variables](#variables)): a reference expands to nothing, and
a check is never blocked for one. Because the file runs commands, a
`checks` command added on disk is agreed to the same way a process or test command
is (see [The file runs commands](#the-file-runs-commands-so-it-is-agreed-to-first)).

`watch` is for a command too slow to run on every tick. Give it a file, relative to
the workspace folder, that is a complete stand in for everything the command inspects.
If the command's result can change while that file does not, the change is missed
until the file next changes. So `watch` fits a command whose only input is that file
(validating or linting one file), not a command that also reads derived state.
Watching `composer.lock` for a `composer install` check is the trap: that check also
reads `vendor/`, so a deleted or half installed `vendor/` stays hidden while the lock
is untouched. When the check passes, the file's hash is remembered, and the command
is not run again until the hash changes. A failing check is never remembered, so it
keeps running until it passes, and editing the check's `command` invalidates a
remembered pass. The remembered pass lives in memory only, so every check runs once
after the app launches and then settles. Leave `watch` out to run the command on
every tick.

Checks are run by the periodic scheduler, tiered like the other per-workspace
checks (slower while the card is collapsed), and on demand by Run in the card's
Checks menu, which runs past a remembered pass. Both are the same run: it starts by
clearing the check's log, so "Open log" shows the output of the last run, whoever
started it, and its end is what the marker shows. A check that is running is not
started again. Because the check runs on a terminal that never gets input, a command
that opens a pager or asks a question waits: it shows as running, Stop in its Checks
submenu ends it, and until then that workspace's scheduled checks wait behind it
(nothing else does). See
`docs/periodic-checks.md`, "How a Check Runs".

```json
"checks": {
  "behind": {
    "command": "test \"$(git rev-list --count HEAD..@{u} 2>/dev/null)\" -eq 0",
    "message": "branch is behind origin, git pull"
  },
  "composer": {
    "command": "git diff --quiet HEAD -- composer.lock",
    "message": "composer.lock changed, run composer install"
  },
  "schema": {
    "command": "spectral lint openapi.yaml",
    "message": "openapi.yaml is invalid, run spectral lint to see why",
    "watch": "openapi.yaml"
  },
  "npm": {
    "command": "git diff --quiet HEAD -- package-lock.json",
    "message": "package-lock.json changed, run npm install"
  }
}
```

Nothing is built in yet: every check is a command you write. The examples above are
the common cases (a branch behind origin, a changed `composer.lock` or
`package-lock.json`, and a migration check would be a framework-specific command),
not presets the app ships. A workspace with no `checks` shows no marker.

### `shell_init`

An ordered list of shell lines run in the same shell as the command, before it. Use it for
environment setup that the `env` map cannot express, because `env` values are set verbatim and never
shell evaluated:

```json
"shell_init": [
  "export EDITOR='vim'",
  "export PATH=$HOME/bin:$PATH",
  "source ~/bin/env.sh"
]
```

The workspace wide key applies to every process and every test. A process or test may add its own
`shell_init`, which is appended after the workspace wide lines rather than replacing them, so a
shared `PATH` stays in effect while one process layers something on top:

```json
{
  "shell_init": ["export PATH=$HOME/bin:$PATH"],
  "processes": {
    "worker": {
      "command": "python worker.py",
      "shell_init": ["source ./.venv/bin/activate"]
    }
  }
}
```

That worker runs `export PATH=$HOME/bin:$PATH`, then `source ./.venv/bin/activate`, then
`python worker.py`, all in one shell.

Details worth knowing:

- The lines are shell code, passed through unquoted. That is what makes `$HOME`, `$PATH`, and
  `source` work at all, and it is the difference between this key and `env`. The lines run inside the
  same subshell as the command, so a line of your own that runs `exit`, or `set -e` ahead of a line
  that then fails, will skip the command that follows.
- The prelude also runs before a process's `stop` and `status` commands. A `status` probe that could
  not find the binary its own process found would report a false negative.
- Lines run one after another, not chained with `&&`, so a line that fails does not by itself stop
  the command from running. Whether it stops is up to your shell (`zsh` and `bash` print and carry on
  after a failed `source`, while a POSIX `sh` aborts on a failed `.`) and to the caveat above about
  `set -e`. For `command` and `stop`, the failing
  line's complaint appears in the process log along with the command's own output. A `status` probe's
  output is not application output and is not streamed, so it is captured instead and written to the
  log only when the probe fails, on the following poll once its output has drained. A failed probe
  leaves the daemon idle, which draws the same neutral gray dot as a service that is genuinely down,
  so that captured output is the only thing that tells a broken prelude line apart from a service
  that really is not running.
- `env` values are set before the shell starts, so a prelude line can build on them, for example
  `export PATH=$MY_TOOLS:$PATH`.
- `WIETTY_*` variables can be referenced here too, and the same blocking rules apply (see
  Variables below). Note that a workspace wide line referencing a variable with no value blocks
  every process and test in the workspace that has not set `allow_empty_vars`, not just one. There is
  no workspace wide opt out.
- Blank entries are ignored, so a stray `""` in the list is harmless.
- Terminal and agent sessions are unaffected. Those run your real interactive shell, which already
  sources `~/.zshrc`.

## Variables

Wietty injects workspace variables into every process as environment variables
under the `WIETTY_` prefix. Reference them in `command`, `stop`, and `status`
with normal shell syntax (`$WIETTY_BRANCH` or `${WIETTY_BRANCH}`); the login
shell expands them when it runs the command.

The same injection and blocking rules apply to a test's `command`: a test can
reference any `WIETTY_*` variable, and `allow_empty_vars` controls whether
a missing one blocks the run or expands to empty, exactly as it does for a
process.

```json
"processes": {
  "tower": { "command": "gittower $WIETTY_WORKSPACE_PATH", "kind": "short_running" },
  "pr":    { "command": "gh pr view $WIETTY_PR_NUMBER --web", "kind": "short_running" }
}
```

| Variable | Value |
| --- | --- |
| `WIETTY_WORKSPACE_PATH` | Absolute path of the workspace folder. |
| `WIETTY_WORKSPACE_NAME` | Workspace display name (the config `name`, else the folder name). |
| `WIETTY_BRANCH` | Current git branch. |
| `WIETTY_UPSTREAM` | Upstream tracking ref (for example `origin/feature-x`). |
| `WIETTY_BASE_BRANCH` | Base branch ref (for example `origin/main`). |
| `WIETTY_OWNER` | Repository owner. |
| `WIETTY_REPO` | Repository name. |
| `WIETTY_ISSUE_NUMBER` | Issue number parsed from the branch name. |
| `WIETTY_PR_NUMBER` | Pull request number for the current branch. |

Workspace path and name are always available. The git derived variables come from
the same status refresh the workspace card uses, so they are only as fresh as the
last refresh and are absent when unknown (a non git folder, a branch with no
upstream, no open PR, and so on).

By default, a shell command that references a variable with no value is blocked
rather than run with the variable expanding to empty. This guards all three shell
run strings, each in the way that fits it: a `command` reference marks the process
failed with a message naming the missing variables; a `stop` reference blocks the
stop command so it never runs against an empty target (a live process is signaled
down instead, SIGINT then SIGTERM then SIGKILL, while a process with no live
handle, typically a daemon whose start command already exited, is marked stopped
without running its teardown); and a `status` probe reference is skipped so it
does not misreport health. Set `"allow_empty_vars": true` on the process to opt
into running any of them anyway, in which case an unavailable variable expands to
an empty string like any unset shell variable.

The check covers the `shell_init` lines that run with each of those strings, so a typo in a prelude
line is caught the same way a typo in the command is.

Expansion happens in the shell that runs `command`, `stop`, and `status`, so it
does not apply to literal values in the `env` map (those are set verbatim, not shell
evaluated).

## Full example

```json
{
  "name": "Payroll API",
  "agents": [
    { "slot": "Design the sync feature", "type": "claude" }
  ],
  "terminals": [
    "server logs"
  ],
  "processes": {
    "dev": {
      "command": "npm run dev",
      "kind": "long_running",
      "auto_start": true,
      "auto_restart": true
    },
    "open-pr": {
      "command": "gh pr view $WIETTY_PR_NUMBER --web",
      "kind": "short_running"
    },
    "tower": {
      "command": "gittower $WIETTY_WORKSPACE_PATH",
      "kind": "short_running",
      "allow_empty_vars": true
    }
  },
  "tests": {
    "phpstan": { "command": "vendor/bin/phpstan analyse" },
    "phpunit": { "command": "php artisan test" }
  },
  "shell_init": [
    "export EDITOR='vim'",
    "export PATH=$HOME/bin:$PATH",
    "source ~/bin/env.sh"
  ]
}
```
