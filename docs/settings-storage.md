# Settings storage

Wietty keeps its user-facing settings in two hand-editable files in its settings
directory, beside `ghostty.cfg`:

- `config`, the server's settings: the workspaces, the ports, the check intervals,
  the scrollback limit, the agents, the groups and the approved commands.
  `ProjectStore` owns the mapping between a setting and its line and writes it
  through `SettingsWriter`.
- `frontend`, this Mac's window's own settings: the notification sound, the sidebar's
  width and its colours (`UIPreferencesKeys`). `UIPreferences` holds them and
  `FrontendSettingsFile`, in the app, is the one reader and writer of the file. The
  core neither reads nor writes it.

Both use the same format as `ghostty.cfg`: `key = value`, one per line, with `#`
starting a comment. `WiettyConfigFile` reads and writes that format and `SettingsKeys`
names every key.

The server reads and writes `config`, `remote-token` and `terminal-profile.json` and
holds `server.lock` and the two sockets. The window reads and writes `frontend`,
`ghostty.cfg` and the prompt templates.

The settings directory is `~/.config/wietty`. Setting `WIETTY_CONFIG_DIR` in the
environment (to a path that is not empty) moves it, for a development build beside an
installed Wietty: every file of this document moves with it, `ghostty.cfg` and the
prompt templates included. Under a test host the directory is the run's own sandbox
whatever the variable says (`SettingsDirectory`, and "The test suite never touches this
file" below).

Like `ghostty.cfg`, each file is Wietty's to write and yours to read and edit. A
comment or a key Wietty does not recognise survives a write untouched, so notes you
leave in the file stay there.

## What lives in the files

Scalars (one key each). The notification sound, the sidebar width and the `color-*`
keys are in `frontend`; every other key is in `config`.

| Key | Meaning |
|--------------------------|---------------------------------------------------|
| `bell-sound`             | the notification sound (`none`, `default`, or `named:<Sound>`), in `frontend` |
| `notification-source`    | where program banners come from: `osc-9-777` (the default) or `osc-7501` |
| `check-interval-fast`    | fast tier poll seconds |
| `check-interval-normal`  | normal tier poll seconds |
| `check-interval-slow`    | slow tier poll seconds |
| `sidebar-width`          | the divider position, in `frontend` |
| `remote-enabled`         | `true`/`false`, the LAN server toggle |
| `remote-port`            | the LAN remote terminal port |
| `mcp-port`               | the loopback MCP server port |
| `scrollback-lines`       | lines of history the server keeps per terminal, 1000 to 100000 (default 10000) |
| `selected-group`         | the selected group's id, or absent for "All"; the server's, set by `group.select` |
| `color-background`       | the sidebar background, a `#RRGGBB` colour, in `frontend` (as every `color-*` key) |
| `color-foreground`       | the sidebar foreground |
| `color-active-workspace-background`     | the active workspace card background |
| `color-active-workspace-foreground`     | the active workspace card foreground |
| `color-active-terminal-row-background`  | the selected terminal row background |
| `color-active-terminal-row-foreground`  | the selected terminal row foreground |
| `color-pill-background`  | the Issue/PR pill background |
| `color-pill-foreground`  | the Issue/PR pill foreground |

One key is retired: `show-workspace-badge`. It belonged to a toggle that labelled
terminals with their workspace's name, which did nothing once terminals were
libghostty surfaces and was removed. A file from an older build still has the line.
It loads as before, the line is read by nothing, a launch does not rewrite the file
for it, and the next change of any setting removes it, the way a setting back at its
default loses its line (`SettingsKeys.retired`, `RetiredSettingTests`). This differs
from a key Wietty never knew, which is kept.

Each colour key is present only when that colour is set. An absent key means "leave
the default", which is what an untouched install has and what deleting the line
returns to. These are Wietty's own UI colours (`SidebarColors`). The terminal's own
colours are libghostty's to apply, so they live in `ghostty.cfg` rather than here (see
"What does not live in the file" below).

`scrollback-lines` is how much history each terminal's screen model keeps, which is
the history every viewer is sent when it attaches: a pane that shows the terminal, on
this Mac or another, each time it shows it (its surface is made on show), and the
browser page, which can scroll back through it; the iPad is sent it and shows the
screen only. It costs memory: about 1 KiB
per line once a terminal has filled it, so the default of 10,000 lines is about 10 MiB
per terminal and the maximum of 100,000 about 100 MiB. A value outside 1,000 to
100,000 is brought to the nearer end when the file is read, and one that is not a
number reads as the default. A change applies to terminals opened afterwards. Its
control is the "Scrollback" stepper in Settings, General, under "Terminal history"
(see `docs/AsciiScreens/SettingsView.md`). A value typed into the file by hand need
not be a multiple of 1,000: it is kept and shown as it is, opening Settings does not
rewrite it, and a click on the stepper moves it to the next multiple of 1,000 in that
direction (1,500 goes up to 2,000 and down to 1,000). While a pane shows the
terminal, on this Mac or another, the output that arrives piles up in its surface
beyond the setting: the surface's history is sized by Ghostty's `scrollback-limit` (in
bytes) in your Ghostty configuration, a key Wietty never writes, until the pane is
hidden and shown again. At the default and
above it does not decide how far an MCP read reaches either, since
`get_process_output` returns at most 200 lines; set near the floor it can shorten a
read of long, wrapped lines (see terminal.md, "Reading a terminal's output").
Like the
ports, the line is written at its default too, so a file from before the setting
existed reads as 10,000 and gains this one line, under `mcp-port`, the next time
anything is saved. See terminal.md, "The server's own terminal".

Lists are flattened into indexed keys, all in `config`:

- **Agents** the workspace menu can start: `agent.0.name`, `agent.0.command`,
  `agent.0.args`, then `agent.1.*`, and so on.
- **Groups** a workspace can be filed under: `group.0.id`, `group.0.name`, then
  `group.1.*`, and so on. A group is one entry in a section header's group picker and
  in the app menu's Group submenu, made, renamed, deleted and ordered in the section's
  Manage groups… sheet over the control channel (`group.create`, `group.rename`,
  `group.delete`, `group.move`). Which group is selected is the `selected-group`
  scalar above, written by `ProjectStore`, and it reads as "All" unless a group here
  still answers to it. Removing the selected group clears it.
- **Workspaces** (the open workspace list): `workspace.0.path` (a plain folder path,
  not a security-scoped bookmark), plus `workspace.0.id`, `workspace.0.name` (the
  in-app rename, present only when set), `workspace.0.group-id` (the group it is filed
  under, present only when assigned), `workspace.0.collapsed`,
  `workspace.0.terminal-seq`, `workspace.0.claude-seq`, and `workspace.0.window-id`
  (present only when set; a leftover of older builds that is kept as it is and no longer
  used for anything). Each workspace's rows follow as
  `workspace.0.terminal.0.id` (the row's identity, which a selection and a notification
  name), `.label`, `.kind`, `.slot`, `.command` (present only when the
  row carries one), `.session-id` (present only when non-empty), `.fixed-naming`
  (present only when the row pins its name to its slot) and `.prefix` (present only
  when set). The last two are agent row naming, described in wietty-json.md.
- **Approved commands** per workspace: `approved.<workspace-uuid>.0`,
  `approved.<workspace-uuid>.1`, and so on, one per line the user agreed to run.

## What does not live in the files

The files are plaintext, so no secret is ever written to them.

- The **remote access token** is in a file of its own beside them, `remote-token`
  (mode 0600, narrowed to that when a wider file is read), never in `config`. A file
  that is there but cannot be read is never replaced (see remote-access.md). A first launch with no such file takes the token
  older builds kept in `UserDefaults` (`wietty.remote.token`) and leaves that key in
  place. A moved settings directory (`WIETTY_CONFIG_DIR`) takes nothing from
  `UserDefaults`, neither the token nor the old settings. See remote-access.md,
  "Security".
- Each remote **connection token** stays in the Keychain (see remote-access.md).
- **The server's lock and sockets** are beside them too: `server.lock`, which the one
  server of the directory holds for as long as it runs and which is never removed, and
  `control.sock` and `stream.sock`, its two sockets (in the temporary directory instead
  when the directory's path is too long for a socket). The lock is taken before anything
  else is written, so two Wiettys on one directory never both write these files: the
  second is a window on the first one's server. See terminal.md, "One server per
  settings directory".
- **The terminal profile** is `terminal-profile.json`, beside them: the colours and
  answers the window last sent the server (`terminal.set_profile`), which the server's
  terminals start with until a window connects and sends the current one. It is the
  server's, written as JSON and not meant to be edited; one that cannot be read is
  ignored.
- **Runtime and UI state** stays in `UserDefaults`: sidebar section collapse
  (`SectionCollapseState`), update check state (`UpdateService`), and remote
  connection metadata (`wietty.remote.connections`).
- **Prompt templates** are not in these files. Each is its own markdown file under
  `~/.config/wietty/prompt_templates/`, because a template body is multi-line and these
  files hold one value per line. `PromptTemplateFile` reads and writes that directory
  and `PromptTemplateStore` owns the list. See prompt-templates.md.
- **`desktop-notifications`** already lives in `ghostty.cfg`, written by
  `GhosttyOverrideFile`, and is unchanged (see notifications.md).
- **The terminal's colours** (`background`, `foreground`, `cursor-color`,
  `cursor-text`, `selection-background`, `selection-foreground`) also live in
  `ghostty.cfg`, written by the same `GhosttyOverrideFile` and driven by
  `GhosttyColorSettings`. Only libghostty can apply them, so they go in the file it
  loads. The `color-*` keys above are the separate set for Wietty's own sidebar.

## Workspaces are plain paths

Wietty is not sandboxed, so a folder path is enough to reach a workspace and no
security-scoped bookmark is needed. The tradeoff is that a workspace is not
relinked automatically when its folder is moved or renamed on disk: the path in
the file is what Wietty opens.

## Reading, writing, and migration

Each file is read once when its reader starts and is the source of truth from then on:
`config` when the server starts, `frontend` when the window opens. The server keeps
running after ⌘Q, so reopening Wietty does not read `config` again. In-app
Settings changes are written straight back. `SettingsWriter` rewrites every managed
key of `config` on each change of the store's, asking its one `SettingsPairSource`,
the store, for its lines. `FrontendSettingsFile` rewrites the window's keys of
`frontend` on each change of `UIPreferences`. Wietty does not watch either file the
way it watches a workspace's `wietty.json`. To edit `config` by hand, choose Quit and
Stop Server (⌥⌘Q), edit the file, and open Wietty again: while the server runs, its
next save writes over a hand edit. An edit of `frontend` takes effect when Wietty is
next opened.

The rule that sorted the settings into the two files is whether the server's own
behaviour depends on the setting with no frontend attached, which is checkable today by
asking whether anything inside `ProjectStore` reads it to decide something. The active
group (`selected-group`) was the window's until the control channel could change it:
every client of the channel, this Mac's own window included, selects a group in the
store with `group.select`, and the store writes the line in `config`. `UIPreferences`
has no selected group. The key and its meaning did not change, so a file written before
loads the same selection.

`config` has one writer, because the file must not move. `WiettyConfigFile.write`
drops every managed line and appends what it is handed, so the order the lines appear
in is declared in `SettingsKeys.fileOrder` and every write is put in that order.

The store declares the scalar keys it owns: every managed scalar except the window's.
A managed scalar it does not own keeps the value `config` already had, while one it
deliberately left out is still dropped, which is how a setting back at its default
loses its line. That is what keeps the window's lines an older build wrote in
`config` (below).

### The window's move to `frontend`

Until phase 5 of issue #84 the window's keys were in `config`, written by the same
writer. At launch the window reads `frontend` if it exists, and nothing else. If it
does not, the window reads its keys from `config` (read only) and writes `frontend`
with them. With no `config` either, or none of the keys in it, the defaults hold and
`frontend` is written at the first change.

The window's lines stay in `config` after the move, unread: the store neither emits
nor removes them, so a `frontend` that could not be written loses nothing. Editing
them there by hand does nothing any more; edit `frontend`. Removing them from `config`
is left for later. For the same reason deleting `frontend` does not reset the window's
settings to their defaults: the next launch moves the lines still in `config` again.

When there is no `frontend` and `config` is present but cannot be read, the window runs
on its defaults and writes nothing during that run, so the move happens on the launch
that can read `config`. It says nothing of its own: the unreadable `config` is already
the store's notice (below).

If `frontend` is present but cannot be read, the window loads its defaults, does not
write the file for the rest of the run, and shows "Could not read the window's
settings." in its alert. A save of it that fails keeps the value for the run and shows
"Could not save the window's settings: " and the reason, once per run of failures: a
save that succeeds clears it, and the next failure shows again.

### From `UserDefaults`

On the first launch after settings moved to `config`, the file does not exist yet.
`ProjectStore` then reads the old `UserDefaults` values, writes them to the file, and
removes those old keys so nothing reads them again and the two cannot drift. That
last step only happens once the file has been written successfully, so a migration
that could not be saved is retried on the next launch rather than losing the old
values. Deleting the file resets these settings to their defaults on the next launch,
which is the same "delete to reset" the `ghostty.cfg` override already had.
The window's two settings that were in `UserDefaults` (the sound and the sidebar
width) go into that same first write of `config`, and only into that one; the store
writes them in no later write and keeps their lines as it keeps any other line of the
window's. The window's move above finds them there only on a later launch: the window
starts before any server exists, so on the first launch after updating from a build
that predates `config` it finds neither `frontend` nor `config` and runs on its
defaults, and the server it launches moves the old values into `config` meanwhile.
When that first run changes nothing of the window's, the next launch moves them into
`frontend`; when it does change something, it writes `frontend` with its defaults
and the change, and the moved sound and sidebar width are never read.

A store made with `legacyDefaults: false` reads none of those keys and removes none:
with no file it starts as a fresh install and seeds `config` from the defaults.
`CoreRuntime` makes it so when `WIETTY_CONFIG_DIR` moved the settings directory
(`SettingsDirectory.isMoved`, never under a test host), so a build run beside an
installed Wietty shares nothing with it through `UserDefaults`.

If `config` is present but cannot be read (a bad encoding, a half-written file, a
permission problem), Wietty does not treat that as "no settings": it loads the
defaults so the app still opens, leaves the file exactly as it is instead of
overwriting it, and raises the problem as a notice the window shows until it is
dismissed. Dismissing it does not make the file writable: nothing is saved until the
next start of the server reads it cleanly. Fix or remove the file, then choose Quit and
Stop Server and open Wietty again.

## Editing the file by hand

Two things to keep in mind when editing directly:

- **One value per line.** A value cannot contain a line break; Wietty refuses to save
  one rather than write a broken line.
- **Keep list indices contiguous.** The indexed lists (`agent.N.*`, `group.N.*`,
  `workspace.N.*`, and a workspace's `terminal.N.*`) are read in order and stop at the
  first missing index. Deleting `agent.1` while keeping `agent.2` drops `agent.2` on
  the next read, so renumber after removing an entry.

## Changes made over the control channel

A change to the settings or to the agent list that arrives over the control channel
is saved before it is kept. `ProjectStore` makes the change, writes the file once, and
if that write fails it puts every value back, leaves the server's notices as they were
and refuses the request. A change that equals what the store already holds writes
nothing. The views that still set the store's properties directly save in each property's
`didSet`, as before, and a save there that fails is raised as a notice the window shows
until it is dismissed. While that notice is open, the same failure again raises nothing. This is of the
store's settings only: a failed save of the window's own settings is the window's
sentence in its alert (above), not a notice of the server.

## The test suite never touches this file

`WiettyTests` is hosted by the app, so running the suite launches Wietty, which builds
a store with default arguments. Those defaults used to resolve to the real
`~/.config/wietty/config`, so every run rewrote the developer's own settings and
stripped the session ids of their live terminals.

Under a test host the settings directory (`config`, `frontend`, `ghostty.cfg`, the
prompt templates) and the legacy `UserDefaults` domain resolve into a sandbox instead. See `TestHost`: `isActive` is the one detection,
shared with the guard that stops `PTYProcessLauncher` spawning real processes, and both
the sandbox directory and the defaults suite have fixed names that are emptied as a run
starts rather than unique names that would pile up, because a test host is routinely
killed rather than allowed to exit. Since making the sandbox empties it, only a test host makes it:
`SettingsDirectory` does not even name it in any other process, so a Wietty or a
`wietty-server` started beside a test run, with the same temporary directory, leaves that
run's settings alone. The test host itself launches no server, so nothing holds the sandbox's
lock or binds its sockets unless a test does.
