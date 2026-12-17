# MCP server

Wietty hosts an MCP server so agents (for example Claude Code) can drive
workspaces and terminal/claude sessions. The server runs in Wietty's server process
(`wietty-server`) and is backed by its live `ProjectStore`, the same state every window of this
Mac draws, so it answers with no window open.

## Transport

The server uses the MCP "Streamable HTTP" transport in its stateless variant
(plain JSON request/response, no sessions or SSE, which is all Wietty needs
because it sends no server-initiated messages). It binds to loopback only:

```
http://127.0.0.1:7433/mcp
```

The same server also answers `GET /tests/wait`, a plain HTTP long poll described
under "Waiting for tests".

Wietty replaces the SDK's default validation pipeline with one that only
checks `Content-Type` (the default also validates `Origin`, `Accept`, and the
protocol version). Origin validation is intentionally relaxed, because many MCP
HTTP clients omit the `Origin` header; the loopback-only bind is the mitigation.

The port defaults to 7433 and can be changed on the MCP tab of Settings. The
server restarts on the new port as soon as you change it.

### Is it running

The status bar along the bottom of the window shows the server's state
(`MCPServerStatus`): a green `MCP 127.0.0.1:<port>` once the port is bound, `MCP
starting` before that, a red `MCP not running` when it failed, with the reason
in the tooltip, and a red `MCP stopped` while a restart has stopped it and not yet
started it again. Restarts run one at a time, so two quick clicks do not race for
the port. The MCP tab of Settings shows the same line in full. Running means
bound: `MCPServerHost` only reports it from Hummingbird's `onServerRunning`, so a
port somebody else holds never shows green.

Both places read the status from the `settings` part of the window's local section
(the control channel's local socket, see `docs/remote-access.md`), and both carry a
Restart, which sends `settings.restart_mcp`: the server is stopped, its port let go,
and started again on the same one. A port change goes through the same
`MCPServerHost.restart(port:)`: `CoreServers`, in the core, follows `mcpPort` by
observation, so the port takes effect whether the Settings page or a client's
`settings.update` changed it. One host lives as long as the server process, owned
by `CoreServers` rather than by a view, and each start bumps a generation that the server's
callbacks are checked against, so a
server that is shutting down cannot report over the one that replaced it.

### Handshake

`initialize` is stateless, so any client can handshake against the same server
instance, and a client that reconnects can handshake again. Wietty overrides
the Swift SDK's default `initialize` handler to get this: that default latches an
internal flag on the first handshake and answers every later one with `-32600
Invalid Request: Server is already initialized`, which suits a stdio server (one
server instance per connection for its lifetime) but not a stateless HTTP
endpoint where each request can come from a different client.
`MCPServerHost.makeStartedServer` registers the override after `Server.start`,
because `start` registers the SDK's own default handlers and would otherwise put
the default back.

Wietty keeps no per-client state, so repeat handshakes cost nothing. One
caveat on concurrency: the SDK's stateless transport tracks in-flight requests by
JSON-RPC id alone, not per connection. Two requests that are in flight at the
same time and share an id will collide, and since each client numbers its own
requests independently, that is reachable with two active clients. Sequential
traffic, which is what MCP clients generate in practice, is unaffected.

## Connecting Claude Code

```sh
claude mcp add --transport http wietty http://127.0.0.1:7433/mcp

or

claude mcp add --scope user --transport http wietty http://127.0.0.1:7433/mcp
```

The endpoint is served by Wietty's server (`wietty-server`), not by the window. The server
starts with the first Wietty window and keeps running after the window is quit, so the
endpoint answers with no window open and no Dock icon. It is reachable for as long as the
server runs; stopping the server takes it away. "Quit and Stop Server" (⌥⌘Q) in the app menu
stops the server and quits, while ⌘Q only closes the window; without a window, stop it by hand
(see "What quitting does" in `docs/terminal.md`).

## Tools

Workspaces: `list_projects`, `get_project`, `create_project`, `delete_project`,
`select_project`.

`create_project` adds an existing folder (`~` is expanded) and returns the new
workspace. A folder that already is a workspace, also when named through a
symlink, answers with that workspace, so calling it twice is harmless. It refuses
with one sentence per reason, the same ones the control channel's
`workspace.create` answers with, and none of them repeats the path: "The folder
does not exist.", "The path is not a folder." (a symlink to a folder is a folder),
and "The folder could not be added." (no bookmark could be made of it).

Sessions: `list_processes`, `get_process_status`, `spawn_process`,
`spawn_agent` (claude shorthand), `send_input`, `close_process`,
`select_process`, `rename_process`, `get_process_output`, `restart_process`.

`get_process_output` answers from the server's own model of the terminal, not
from the window. It returns the last lines the terminal printed, most recent
last, up to the number asked for and never more than 200 (`lines`, 50 when
left out): a line the terminal wrapped is one line, and
the blank rows below the last line are left off. It reaches into scrollback
for any terminal, whether or not it is the one on
screen and whether or not its command has exited. At the default of the `scrollback-lines` setting
(10,000 lines per terminal, described in terminal.md) the cap of 200 decides how
far a read reaches, not the setting. With the setting near its floor of 1,000 a
read of long lines can come back shorter than asked: a wrapped line is one line
of the read and several of the history. That is a change for a
terminal that is not displayed: such a read used to return one viewport however
many lines were asked for, so a consumer that assumed a screenful now gets as
many lines as it requested.

Managed processes and tests: `list_managed_processes`,
`get_managed_process_output`, `get_managed_process_status`. These are the
`processes` and `tests` a workspace declares in `wietty.json`, which are
supervised commands with a captured log rather than interactive terminals. The
id each carries is the same handle the sidebar's "Copy ID for agent" row action
copies, so a prompt can point an agent straight at another process's output. A
managed process is read only here (list, and read its recent output or status by
id); the server starts and supervises it, at a click in any window or by `auto_start`.

Tests: `list_tests`, `run_test`, `run_all_tests`. `list_tests` is a tests-only
view, returning the test rows `list_managed_processes` returns without the
process ones. `run_test` runs one test by its id; `run_all_tests` runs every test
in a workspace (the selected one if `project_id` is omitted). Both return the
status each test was left in. A test runs to completion, so read its result
afterwards with `get_managed_process_status` or `get_managed_process_output`,
the same read tools a managed process uses. It is done when the status reaches
`finished` or `failed`. Rather than poll, an agent can wait for that in a
background shell (see "Waiting for tests" below). Passing a process id to `run_test` is an error: only
tests are runnable this way.

A test that is already running is left alone rather than restarted, because a
second run would otherwise report the in-flight run's result as its own.
`run_test` treats that as an error, since it started nothing. `run_all_tests`
does not (meeting one test already in flight is normal when it fans out), so
every row it returns carries `started`, saying whether this call is what launched
that test.

### Waiting for tests

Polling `get_managed_process_status` costs a turn per check, and an agent that
stops polling never learns the result. The server sends no server initiated
messages, so instead it answers a plain HTTP long poll beside `/mcp`, on the same
loopback only port:

```
GET http://127.0.0.1:7433/tests/wait?id=<test-id>[&id=<test-id>...]&timeout=<seconds>
```

It is not an MCP tool. An agent starts its tests with `run_test` or
`run_all_tests`, then runs the wait as a background shell command (in Claude Code,
a Bash call with `run_in_background`), keeps working, and is notified when the
command exits:

```sh
curl -sS --fail-with-body "http://127.0.0.1:7433/tests/wait?id=<test-id>&timeout=1800"
```

The request returns as soon as no listed test is in flight (starting, running, or
stopping), or when the timeout expires. `timeout` is in whole seconds, defaults to
600, and is capped at 3600; 0 reports the current statuses without waiting. A
repeated id is waited on once.

The body is JSON: `tests`, one row per id in the shape `list_tests` returns (`id`,
`name`, `type`, `status`, `running`, `exit_code` when failed, `project_id`,
`project_name`), and `done`, true when every test reached `finished` or `failed`.
The HTTP status carries the outcome, so `curl --fail-with-body` exits non zero for
everything but a pass:

| Status | Meaning |
|--------|---------|
| 200 | Every test finished. |
| 422 | Every test ended and at least one failed. |
| 409 | Nothing is in flight, but at least one test is idle: it was never started, or it was stopped or staled before the wait. |
| 504 | The timeout expired while a test was still running. The rows carry the current statuses. |
| 404 | An id names no test (unknown workspace or test name). The body lists them in `unknown_ids`. Nothing is waited on. |
| 400 | No id, a malformed id, a process id rather than a test id, or a timeout that is not a whole number of seconds. |

When several apply, 504 wins over 409, and 409 over 422. An idle test never blocks
the wait, so a wait cannot hang on a test nobody started. A test that already
finished or failed in an earlier run returns at once with that result, which only
matters when the wait is called without starting the test first. A test whose
definition is dropped from `wietty.json` while it runs is killed, and the wait
reports it as idle (409).

The wait is event driven: `TestSupervisor.waitUntilSettled` suspends on each
test's state changes rather than polling. If the client disconnects, the request
may still be held until its timeout, which the cap bounds.

Tools that act on one workspace fall back to the workspace set with
`select_project` when `project_id` is omitted. The `list_*` tools do not:
`list_processes`, `list_managed_processes`, and `list_tests` span every workspace
unless scoped. Send a trailing newline in `send_input` text to submit a command.

## Notes

Workspace ids are persisted, so they stay stable across app restarts. A session id
is opaque: a `gt:` id the app mints when it spawns the terminal. It is stable for as
long as that terminal lives, which is at most as long as the server
(`wietty-server`) runs: the terminal is a pseudo terminal the server owns, so
stopping the server ends it and a session opened by an earlier server is gone.
Quitting the window does not end it.

What invalidates a session id is the terminal going away: the row being closed, the
command exiting, or the server stopping. The id then
resolves to nothing, the app drops or reopens the row, and tools that target it
report that the session was not found. A client that caches session ids should
treat "not found" as "re-list", not as a transient error to retry.

A managed process or test id is a different shape:
`<workspace-id>:process:<name>` or `<workspace-id>:test:<name>`. Unlike a session,
a managed process has no minted handle. Its identity is the workspace, the kind,
and the name it has in `wietty.json`. The kind and name come from the file and the
workspace id is a persisted `Project` id, so none of the three is tied to a running
instance and the id is stable across app restarts. A process and a test may share a
name without colliding. It stops resolving when the workspace is removed, or when the
definition is dropped from `wietty.json` and the process is not still alive (a
running process whose definition is dropped is kept as `orphaned` and keeps resolving
until it stops; it is dropped as it stops, not at the next read of the file).

## `select_process` and the Mac's pane

`select_process` asks the store for a row and answers whether it is alive and what it
is running. It also puts that row in the window's pane, which is what the name
promises.

How it does that changed with issue #84 and is worth knowing, because the old shape is
the one most people would guess. The service used to select the row as a side effect of
being asked about it, so the answer and the pane move were one call. `GhosttyService`
no longer decides what is displayed: `probe` answers, and `ProjectStore.focus` raises
`StoreEvent.showTerminal`. With no frontend listening nothing moves and the row is still
answered for, which is what lets the server run without a window in phase 5.

On the control channel that request is the `show_terminal` event (`docs/remote-access.md`,
"Events"), which names the row. `spawn_process` and `restart_process` move the pane too:
the store raises the request for the new session once its row has it, never before, and
the service is never asked to show what it opens. The channel writes the event after the
state that holds the row, to the Unix socket's connections only, so a client over the
WebSocket is sent nothing. The window reads it from its local store's events
(`ControlEventRouter`) and selects the row at once, since its state already has it; a
selection takes away what covers the terminal (Settings, a log, a row of another Mac),
since MCP asked for a terminal to be shown. The pane moves when the window reads the
event, a main actor turn or more after the tool call has answered.

A client of the control channel never moves the window's pane: its open, activate and
restart ask for nothing. `RemoteServer` has no other route that acts on a terminal, so
MCP is the only outside caller that moves the pane: a tap on an iPad, in a browser or
on another Mac leaves this Mac's window where it is. Closing the
terminal on screen with `close_process` asks for nothing either. The row leaves the
state, and the window picks the row that takes its place (the nearest running row below
it in its workspace, then the nearest above, then the first running row of the section,
then nothing). None of this changes what a tool answers.
