# The terminal

A terminal or Claude session is a pseudo-terminal Wietty spawned and owns, rendered by a
libghostty surface in the pane of the app's own window. Nothing has to be installed for it: not
iTerm2, not tmux, not even Ghostty.app. The pane is a viewer of the terminal's stream, the same
stream a browser, an iPad or another Mac attaches to; `docs/remote-access.md` is the reference for
that stream and its two transports.

**A terminal ends with its server, not with the window.** A PTY is a child of `wietty-server` (see
"The server process"), so quitting the window leaves it running and the next window finds it again.
It dies with the server's process, and every session id a server minted is therefore wiped when the
next server starts, by `ProjectStore.clearDeadSessions()`, which `CoreRuntime.start` calls before the
session monitor starts, so no event can arrive for an id that is about to be wiped. The rows survive
and can be reopened; only the ids go. That wipe is deliberately not reported to the user: nothing is
lost that they did not choose by stopping the server, it happens on every start of a server, and a
notice each time would be noise.

**The wipe takes only `gt:` ids.** A workspace stored by an older version can still hold rows whose
ids iTerm2 or a tmux server minted. Those are left exactly as they are, because they cost nothing:
`ProjectStore.activate` asks the service to probe one, is told it is gone, and opens a real terminal
in its place. Stored `Project.windowId` values are left alone for the same reason. Nothing acts on
them.

## What the app is built from

The terminals have two halves, one per target, and each is built by one type.

| Half | Built by | What it holds |
| --- | --- | --- |
| The core's | `CoreRuntime` (`WiettyCore/CoreRuntime.swift`) | the `GhosttyStack` (`GhosttyService`, the `PaneStreamHub`, the `GhosttyMonitor` and the stream's `LocalStreamServer`), the `ProjectStore` on that service, and `CoreServers` |
| The window's | `TerminalStack` (`Wietty/TerminalStack.swift`) | the libghostty surface host, the `TerminalPanes` that make every surface, the bundled helper's path, and the two settings kept in `ghostty.cfg` (`DesktopNotificationSetting`, `GhosttyColorSettings`) |

`CoreRuntime` first takes the settings directory's lock (`ServerLock`, the file `server.lock` in
it), before it writes or binds anything, then raises the descriptor limit, names both of its sockets
(`CoreRuntime.defaultEndpoints(in:)`, handed out as `LocalEndpoints`), builds the stack with the
terminal profile saved last (`TerminalProfileFile`), makes the store on the stack's service and job
poll, points the store's scrollback setting at the stack, makes the profile's keeper, and last sweeps
the sockets a dead run left. It runs in `wietty-server`, a process of its own (see "The server
process"), and the frontend makes none: `ServerRuntime` (`Wietty/ServerRuntime.swift`) finds that
server or launches it, and no file of the frontend names a core object (`FrontendBoundaryTests`).

**One server per settings directory.** The lock is an exclusive `flock`, which the kernel drops when
the process ends however it ends, so nothing stale is ever left to clear; the core holds it for as
long as it lives. The sockets have fixed names in the settings directory, `control.sock` and
`stream.sock` (`LocalSocketPaths.fixed(in:)`). When either does not fit a socket address, both move
to the temporary directory as `wty-d<hash>-ctl.sock` and `wty-d<hash>.sock`, the hash taken from the
directory's path, which is what a test host's sandbox gets. A window and its core name the two paths
from the same inputs (`SettingsDirectory.url` and the temporary directory), and nothing else guards
that they agree: a differently spelled or symlinked directory long enough for the fallback would hash
to other names. A socket file a core that died left at either path is replaced when the next core
binds, since binding renames the new socket onto the path, and the lock makes that core the only
server. Every window on the same settings directory is a client of that one server: a window that
finds it answering launches nothing, and two launched at the same moment each launch one, of which
one takes the lock and the other exits 75 (see "The server process"). A window sweeps nothing. Two
windows share the window's own files (`frontend`, `ghostty.cfg`, the prompt templates) with no
coordination, so the last write wins, and each window rings a bell of the shared server, so one bell
can notify twice.

`TerminalStack` is handed the stream socket's path and a way to read the server's startup failure,
and nothing else of the core. It builds the surface host, checks the helper, and makes the panes on the stream's
socket. `GhosttyStack` holds no
surface host: the core makes no surface. The protocols (`TerminalService`, `ScreenStreaming`,
`SessionMonitoring`) stay because they are test seams: a fake service, a fake hub and a
`FakeSurfaceHost` (the panes' `PaneSurfaceHosting` and Settings' `GhosttyConfiguring`) are how most
of this is exercised without a Metal device. `UnavailableTerminalService` is what every terminal
action reaches when the core's stream socket could not be made or bound, so the failure is one
actionable message rather than a crash at each call site.

**The launch**, in `WiettyApp.init` and then the window's `task`: the window raises its own
descriptor limit (its panes hold several each), and `ServerRuntime` names the server's two sockets
from the settings directory as the server does (`LocalSocketPaths.fixed(in:)`); the local section's
`WorkspaceStore` is made on `endpoints.control` (an empty path, one that could not be named, is a
section that is unreachable); `TerminalStack` is made on `endpoints.stream`, reading the server's
setup error from that store's `settings`. The window then runs its own steps (the memory monitor,
the setup error, its wiring) and calls `ServerRuntime.start`, which makes the quit teardown once,
finds the server or launches it and waits for its control socket (see "The server process"), then
calls the window's `whenControlIsUp`, which starts the local section's store, also when no server
came up. The server's own launch (`CoreRuntime.start`: the periodic refresh, clearing the dead
sessions, the monitor handed the store's `handle`, the control socket, then the MCP host and the
remote server) runs in its own process.

**The quit.** `TerminalQuitTeardown`, made by `ServerRuntime.start`, closes the window's panes and
nothing else. The server keeps running, and so do its terminals. It stops on `server.stop` or a
signal (`CoreRuntime.stop`, which stops the control channel, ends every managed process, test and
check, closes every terminal and stops the stream server, unlinking both sockets), and the lock is
freed when its process ends.

**Two startup failures, each its owner's.** libghostty that would not start or a missing helper is
the window's: the window says so and its pane shows nothing, and the core's terminals run all the
same, so rows still start and the iPad and the browser still show them. A stream socket that could
not be made or bound is the core's (`CoreRuntime.setupError`): every open is refused with that
reason, and the control channel still serves and carries it to every window as the `settings` part's
`server.setupError`, since the core is a process of its own. `TerminalStack.setupError` is the first of
the three, in this order: libghostty, the helper, the server's socket, the last read from the local
store each time. That one sentence is what the pane shows in place of a terminal. The
server's part of it reads
nothing while the local store is not connected, so a dead server's old error does not hide the
pane's "The server is not reachable." The window shows
its own two at launch, and the server's once its `settings` arrive.

The pane in the main window (`RightTerminalView`, drawn in
`docs/AsciiScreens/ContentView.md`) is not only for local terminals: a remote session tapped
in the sidebar is shown in the same pane, by a libghostty surface of its own fed from the other
Mac (see "A terminal on another Mac" below), and so is a process's log.

## What a terminal is

A terminal is a pty and its child, read by the core into its screen model and served as a stream.
The pane in the window is one viewer of that stream, joined to it by a bridge in the app. The core's
parts are made when a terminal opens and go when its row is closed or reopened; the app's parts are
made when a pane shows the terminal and go when it is hidden (D3 of the step 2b design):

| Part | File | Target | What it is |
| --- | --- | --- | --- |
| The pty | `WiettyCore/RawPTY.swift` | core | The master fd, the child's process group, one serial queue that reads the master and one that writes it. |
| The reader | `WiettyCore/TerminalRelay.swift` | core | Starts the pty's read and hands every chunk to the stream hub. It only reads: input reaches the pty through the writer `GhosttyService` registers for the session. |
| The screen model | `WiettyCore/TerminalScreenModel.swift`, `GhosttyVtTerminal.swift`, `TerminalProfile.swift` | core | libghostty-vt parsing the same bytes with no window, and what it answers a program; see "The server's own terminal". |
| The surface | `Wietty/GhosttySurfaceHost.swift` | app | One `ghostty_surface_t` and the `NSView` it renders into, made by the pane (`TerminalPane`) while it shows the terminal. |
| The bridge | `Wietty/TerminalBridge.swift`, `LocalSocketLink.swift` | app | A socket the helper connects to, and a link from it to the local stream server, made by the pane; see "The link and the bridge". |
| The pane's grid | `Wietty/PaneGrid.swift` (`PaneGrid`, carried out by `OwnPaneGrid`) | app | Decides when the pane claims the grid and which grid its view shows; see "Sizing". |
| The helper | `wietty-pty/main.swift` | its own executable | Run as the surface's command. It connects to the bridge's socket and copies bytes. |

Two more pieces are shared by every terminal and live as long as the server: the stream hub
(`PaneStreamHub`), which serves every viewer of every terminal and drops their answers to queries from
their input (`ViewerAnswerFilter`, one per viewer; see "Viewers are silent"), and the local stream server
(`LocalStreamServer`), which serves the hub to the app's own panes on a Unix socket. Both are in the
core and are built by `GhosttyStack`, whether or not remote access is on. The one `ghostty_app_t` is
the surface host's.

`GhosttyService` (`WiettyCore/GhosttyService.swift`) keeps the parts of one terminal in step and is the
only type that knows a terminal is not a single object. It mints the session id itself, as
`gt:<uuid>`, because there is nothing to ask for one: the PTY belongs to Wietty's own server. It
makes no surface
and asks nothing of the app: a pane that shows the terminal builds its own surface, bridge and the
helper's command (`TerminalPanes`).

**A pane's surface lives while the pane is shown, and its `NSView` with it.**
`ghostty_surface_new` takes the view in its config (the macOS platform union is `{ void *nsview; }`),
so a surface without a view does not exist. The main window's pane (`TerminalPaneView`) opens a
pane in `TerminalPanes` for the selected row's session when it appears and closes it when it goes, for
a terminal of this Mac as for one of another Mac: the surface is made on show and destroyed on hide, and
showing the terminal again builds a new one from the model's snapshot, history included. Nothing of
the terminal is lost meanwhile, because its pty and its model are the core's. While the pane is
shown, SwiftUI may still rebuild the container around the view, and a live surface survives being
removed from its superview and added into another one, so `SurfaceContainer.dismantleNSView` frees
nothing. A terminal no pane shows has no surface at all.

## Why there is a helper process

**libghostty spawns and owns its own child, and exposes neither a byte feed nor an output callback on
the backend this app uses.** `ghostty_surface_config_s` carries a `command`, a `working_directory` and
an environment, and on `GHOSTTY_SURFACE_IO_BACKEND_EXEC` there is no way to hand bytes in or to be
handed bytes out. A terminal built on that alone would leave Wietty owning no byte stream, and with
no byte stream there is nothing to serve a remote viewer with and nothing to read a terminal's output
from.

So Wietty owns the pty and the surface runs the helper. The surface's command is
`'<wietty-pty>' '<bridge socket>'` (each path in single quotes, an embedded quote written `'\''`,
because libghostty runs the command through a shell), never the user's shell. The pane builds it
(`TerminalPanes.command`), after it has made its bridge, before the host creates the surface. That is
the entire reason `wietty-pty` is a second target in `project.yml` and is copied into
`Contents/MacOS` of the app bundle. A build where the copy phase did not run has no helper, which
the window's `TerminalStack` reports as a startup error rather than failing per surface, because every
surface's command would be missing. The core's terminals do not need it and run all the same.

**What the helper is connected to.** The helper's socket belongs to the pane's `TerminalBridge`,
not to the pty. The bridge is a client of the terminal's stream: its `LocalSocketLink` connects to
the app's `LocalStreamServer` and attaches to the hub as the session's local viewer. So the surface
renders what the stream carries (a snapshot, then the child's output), and its keystrokes travel the
stream back as input, exactly as a browser's do. The helper knows nothing of the stream and copies
raw bytes.

The helper interprets nothing. Ghostty's VT is the only VT in the path and the pty Wietty owns is
the only line discipline, so anything the helper did to the stream would be wrong twice. It does put
its own tty into raw mode, because otherwise that outer line discipline echoes every keystroke a
second time and translates carriage returns before the shell sees them. Its exit statuses are
meaningful, since the surface displays them: 64 for usage, 69 for a socket nobody is listening on
(the terminal is already gone), 70 for a socket that could not be created.

## The byte path

**Output**, hop by hop, with the thread each hop runs on:

1. **The child** writes to the pty's slave. The master is read from the terminal's open, whether or
   not a pane shows it (see "The read from open" below).
2. **The pty's read queue.** `RawPTY.startReading` reads the master on one serial dispatch queue per
   pty, and `TerminalRelay` hands each chunk, on that queue, to the closure `GhosttyService.open` gave
   it. The closure feeds the terminal's `ProgramStatusTap` first, which answers an `OSC 7501` support
   query on the spot (see "Program status" below), and then calls `PaneStreamHub.write`.
3. **The hub, on the same queue.** Under the session's lock, `write` writes the chunk into the
   terminal's screen model (see "The server's own terminal") and, when the session has queued
   viewers (a browser, an iPad, another Mac), appends it to their buffer, which the hub's delivery
   queue sends on (see "Serving the stream"). Then it writes the chunk to each local viewer of the
   session, still on the pty's read queue and before `write` returns: no batch and no hop.
4. **The local stream server, on the same queue.** The pane's local viewer is a connection of
   `LocalStreamServer`. Writing to it frames the chunk as a `data` message and writes the frame to
   the connection's socket with a blocking write.
5. **The link's reader thread.** The pane's `LocalSocketLink` reads that socket on a thread of its
   own, decodes the frame and calls `onMessage`, and reads again only once that has returned.
6. **The bridge, on the link's reader thread.** Inside `onMessage`, `TerminalBridge` writes the
   payload of a `snapshot`, a `repaint` or a `data` message to the helper's socket, unchanged, with a
   blocking write. A `resize` goes to the pane's grid instead (see "Sizing").
7. **The helper.** `wietty-pty` copies what arrives on its socket to its standard output, on a
   thread of its own. Its standard output is the tty of the pty libghostty made for the surface.
8. **The surface.** libghostty reads its own pty and parses the bytes, and the view redraws on the
   main thread when libghostty asks (see "Drawing").

Every write from step 4 to step 7 blocks, and nothing between them holds more than the sockets do
and the frames one read of 64 KiB carried into the link. A surface that stops reading therefore
holds back the helper, the bridge, the link and the server's write, and with that the pty's read
queue: the child waits on a full pty as it would behind a slow terminal. The pane loses nothing.
What this costs the other viewers is under "Serving the stream".

**Input** converges on the pty master, whatever its source:

- A key typed into the pane reaches `ghostty_surface_key` on the main thread, and libghostty
  writes it to its own pty, which is the helper's standard input. The helper copies it to the
  bridge's socket on its other thread. The bridge's helper thread reads it and hands it to
  `LocalSocketLink.send`, which queues it as `data` frames of at most 64 KiB, and the link's writer
  thread writes them to the server. The server's connection thread reads them and calls
  `PaneStreamHub.send(connectionId:bytes:)` with the viewer's id. The hub hands the bytes through
  that viewer's `ViewerAnswerFilter` (below), and its `onInput` hands what passes, on that same
  thread, to the writer `GhosttyService.open` registered for the session in `SharedTerminalState`:
  the pty's own `write`. libghostty's answers to a program's queries (device attributes, a cursor
  position report) take the same path, and the filter drops them there.
- A remote viewer's keystrokes arrive on the attach route's reader and take the same `send` (through
  its `AttachedViewer`, which holds its id), filter, `onInput` and writer.
- MCP and the sidebar reach `GhosttyService.send`, which writes the same master, unfiltered.

**Viewers are silent.** Every emulator viewing a terminal answers the queries it sees in the stream:
this Mac's pane, another Mac's, SwiftTerm on the iPad, xterm.js in the browser. The terminal's model
answers them too (see "The model can answer the program"), so the program would read one answer per
viewer behind the model's (issue 91). `PaneStreamHub` keeps one `ViewerAnswerFilter` per viewer,
made at `attach` and `attachLocal` and dropped with the viewer (`detach`, its ending, `stop`), and
`send` scans that viewer's input with it under the filter's own lock. It drops the answers the
model gives and nothing else: device attributes (`CSI ? … c`, `CSI > … c`, `DCS ! | … ST`), the
cursor position (`CSI r ; c R` except `CSI 1 ; 2..16 R`, and `CSI ? r ; c (; p) R`), the status,
colour scheme, mode and keyboard reports (`CSI 0 n`, `CSI 3 n`, `CSI ? 997 ; n n`, `CSI (?) … $ y`,
`CSI ? … u`), the colours (`OSC 4`, `10`, `11`, `12` with a value, and kitty's `OSC 21`), XTVERSION
(`DCS > | … ST`), DECRQSS (`DCS 0 $ r … ST` or `DCS 1 $ r … ST`), XTGETTCAP (`DCS 0 + r … ST` or
`DCS 1 + r … ST`), kitty graphics replies (`APC G … ST`, as `ESC _ G i=31 ; OK ESC \`, ended
by `ST` only, whatever follows the `G`), and the sizes (`CSI 4`, `6`, `8`, `9`, `48 ; … t`). Any other
APC passes. The model answers a kitty graphics query (`a=q`) with `ESC _ G i=31 ; OK ESC \`, as
`GhosttyVtTerminalTests` pins. The model answers DECRQSS
for any setting (`0 $ r` for one it does not know), XTGETTCAP for the capabilities it knows (`TN`
from the profile's `terminfoName`, which is the `TERM` the pty hands the child,
`RawPTY.terminalType`), and `OSC 21` with its own colours, as `GhosttyVtTerminalTests` pins. Keys,
mouse reports (SGR, and X10's `CSI M` with its three bytes), focus (`CSI I`, `CSI O`) and a
clipboard reply (`OSC 52`, which this Mac's pane still gives its program) pass, and so does
everything between the bracketed paste markers in the viewer's own input (`CSI 200 ~`, `CSI 201 ~`, never the terminal's mode 2004, which can change
between the viewer's encoding and the hub). A sequence that starts with `ESC [`, `ESC ]`, `ESC P` or `ESC _`
and is not complete at the end of a read is held, and the rest of it in the next read is scanned
with it; when `ViewerAnswerFilter.holdLimit` (50 ms) passes first, a timer on the hub's
`answerScheduler` hands what is held on unfiltered, under the same lock, so it cannot overtake that
viewer's later input. A lone `ESC` at the end of a read is the Escape key and is never held, and a
sequence still incomplete after `maxHeld` (4 KiB) goes on as it is. The limit counts from the last
read: a read that still leaves the sequence incomplete starts it again. Input of an id that is not
attached is logged and dropped.

Nothing on these paths waits for the main actor past the keystroke itself, so a busy UI does not hold
input back. A terminal whose child has exited has no writer, and its input is logged and dropped. The
pane's input waits in one place: `LocalSocketLink.send` waits while 256 KiB of input is already
queued for a server that is not reading, which holds back the bridge's helper thread, the helper and
the surface rather than letting input pile up.

**No write to the master happens on the caller's thread.** `RawPTY.write` hands the bytes to that
pty's own serial write queue. A master write parks once the child stops reading and the queue fills,
so a write performed on the caller's thread holds that thread until the foreground program reads its
stdin, which it need never do. `GhosttyService.send` is main actor code reached from MCP and from the
window's actions over the control channel, and performing the write there held the main actor
(measured at 5.17 s for a paste into a `sleep 5`, when the core still ran in the app and froze its
window): in the server that would hold every control request and MCP call. The hub's writer is
called on a socket's reader thread, which would be held the same way.

Two details, if you go probing. The block needs a completed line and not merely a full queue, because
`ptcwrite` parks when the queue is full and either the canonical queue is non-empty or the tty is
non-canonical, so a paste of one enormous line into a canonical tty does not park at all. And the queue
has to be serial: input order is as load bearing as output order, so a concurrent queue would scramble a
paste that arrives as several chunks.

**Where ordering is guaranteed, and why it is arranged that way.** Output order is the read queue's:
one serial `DispatchSourceRead` per pty, and the hub writes each chunk into the model, into the
queued viewers' buffer and to every local viewer from inside that handler, so the model and every
viewer see the same bytes in the same order. What the hub's delivery queue has for a local viewer (a
`resize`, a `repaint`, a claim's answer, the ending) is ordered against that output by the session's
lock (see "Serving the stream"). Terminal output delivered out of order is corrupt on screen, and a
caller that fanned these chunks onto unstructured `Task`s would corrupt it, since two Tasks created
in order can still run in either order. Input order is the pty master's. Bytes are handed to the
pty's writer on the thread that read them from a socket, one message after another, and the writer
queues them on the pty's serial queue in that order; the pane's link writes its frames from one
thread in the order `send` queued them. So a paste arriving as several messages cannot be
reassembled scrambled. A `Task` per keystroke anywhere on that path would break it.

## The read from open

**A terminal's pty is read from its open** (step 2b, which replaced decision P2's deferred read).
`GhosttyService.open` builds the model, spawns the pty, registers the model, the writer and the
resizer in `SharedTerminalState`, puts the session in the census, and then starts the relay, last, so
the first chunk finds all of them. Every byte goes to the hub and into the model whether or not a
pane shows the terminal, and whether or not this Mac has a window at all.

A pane that shows the terminal later is given what came before in its snapshot, which is the model's
history and screen with colours, modes and the cursor (see "The server's own terminal"); what follows
reaches it through the stream. A query the shell asks at startup is answered by the model (see "The
model can answer the program"), so nothing waits for a surface to answer it. Nothing is buffered for a
pane: the model is what holds the past.

Nothing after the pty can fail, so an open that throws has spawned nothing (the model is built first)
or failed to spawn. A terminal closed or stopped at once ends its read with it.

## Sizing

**The server is the only thing that resizes a terminal** (decision P4). A viewer says "I am active,
this is my grid" by sending a `resize`, which is a claim. The hub handles each claim on its delivery
queue (`PaneStreamHub.claim(connectionId:cols:rows:)`). For a grid other than the one it last
announced, it calls `onClaim`, which reaches the resizer `GhosttyService.open` registered for the
session and resizes the pty (`TIOCSWINSZ`) and then the model, and only then tells every viewer the
grid with a `resize`, `own` true in the claimant's and false in everyone else's. A claim for the
grid already in force resizes nothing and is answered to the claimant alone. Either way the claimant
gets exactly one `resize` with `own` true per claim, and it carries the grid in force, which is the
model's and can differ from the grid claimed (issue 92, under "Limitations"). A grid outside 1 to
10,000 per side is ignored and not answered. The wire side is in `docs/remote-access.md`.

**The hub holds each viewer to one claim per 50 ms** (`PaneStreamHub.claimInterval`, issue 93), the
pace the pane already keeps. A claim that reaches the delivery queue sooner than 50 ms after the same
viewer's last handled claim is held, and a later one replaces it, counted. A held claim always
replaces: a claim arriving after the 50 ms while one is still held does not overtake it. One timer per
held claim fires on the delivery queue when the 50 ms are over, and the held claim counts as handled
at the moment it was due, so a timer that runs late does not push the viewer's next 50 ms back. Then
each claim it replaced is answered with one `resize`, `own` true, carrying the grid in force. As for
any claim for the grid in force, the bytes accepted before it go to every queued viewer first, so the
answer never overtakes output; otherwise nothing happens for it (no reflow, no signal to the child,
no message of its own to the other viewers). Then the held claim is handled as any claim, which may
make it a claim for the grid in force. So a burst of claims costs at most two
reflows, the first's and the last's, and the claimant still gets one answer per claim, in order. A
local viewer's claims are held the same way, and its answers reach it in order behind whatever it was
left (see "Serving the stream"). Detaching the viewer, the end of the session and `stop()` drop a held
claim unanswered and cancel its timer. The bounds above are checked before a claim is held, so a grid
out of bounds neither starts a hold nor replaces one. The clock and the timer are injected for the
tests, as `ResyncThrottle`'s are. During an unbroken run of claims from one viewer (no pause of 50
ms), a delay met on the delivery queue carries over to the run's later claims, because a held claim
counts as handled when it was due and an immediate one when it was handled: they are held by the
difference, up to one interval, until the viewer pauses for 50 ms. The last claim always lands.

**Who claims, and when.** For this Mac's pane, `PaneGrid` decides and `OwnPaneGrid` carries it out
on the main actor, through the pane's bridge, its link and the local socket. What the pane claims is
its own grid: the largest grid that fits the pane at the surface's metrics
(`SurfaceMetrics.grid(fitting:)`, below), worked out from the container's bounds and never from the
view's own frame, which an imposed grid changes. The pane claims:

- its first own grid, as soon as the surface is on display and its metrics are known;
- a change of its own grid (the window, the sidebar, a font size, another scale) while it owns the
  grid, at most one claim per 50 ms and always the latest value: the first change after a quiet
  period goes out at once, and later ones inside the interval fold into one sent when it ends;
- its own grid on a key, a press of any mouse button, a paste, or text that did not come from a key
  (a dropped file's path, dictation, a Services item), while another viewer owns the grid;
- its own grid when the surface comes back on display, if it owns the grid and its own grid is not
  the grid in force;
- once after its link was lost and made again, on the new link's first `resize`, if it owned the
  grid when the link was lost and that `resize` names the grid the pane itself claimed last (see
  "After a lost link" below).

It never claims because of what it received otherwise: not on output, a snapshot, a repaint or any
other `resize`. A pane that does not own the grid does not claim when its window changes either; it
shows the grid in force. Ownership is the package's `GridOwnership`: the pane owns the grid while a
claim it made is unanswered, or when the last `resize` it received was its own answer. It starts over
when the link is lost, since a claim sent on a link that ended may never be answered.

**After a lost link** (decision Q3) the pane claims nothing at first. Another viewer may have claimed
while the link was down, and only the new link can say so: its attach sends a `resize` with `own`
false, carrying the grid in force, before the snapshot, whenever a snapshot frame or a grid is known
(a terminal that some viewer has claimed always has one). `PaneGrid.linkEnded` remembers whether the
pane owned the grid and which grid it claimed last, and `PaneGrid.resizeReceived` decides on that
first `resize`:

- The pane owned the grid and the `resize` names the grid it claimed last: nobody took it, as far as the pane can tell (another viewer
  that claimed exactly the pane's last grid is taken from), so it
  claims its own grid, the grid that fits the pane now, which may differ when the window changed
  while the link was down. A surface that is not on display claims the grid in force instead, which
  keeps the grid without a reflow; shown again, it claims its own grid as an owner does.
- Otherwise (it did not own the grid, or the `resize` names another grid) it claims nothing, is not
  the owner, and shows that grid until the user acts, as any pane that does not own the grid.

A claim unanswered when the link was lost counts as the grid claimed last (a claim the bridge
refused does not count, it never left the pane): if the hub carried it out, the attach names it and
the pane claims again; if not, the attach names the grid before it, which the pane cannot tell apart
from another viewer claiming that grid, so it claims nothing. The likeliest way for that to happen
is a claim the hub was still holding (it holds a viewer's claims to one per 50 ms, above), which is
dropped with the link when the viewer detaches. While the link is down the pane claims only on a
user action, which goes to the new link and is outstanding when its first `resize` arrives, so that
`resize` decides nothing and the claim stands for itself. A claim the user made while the link was down is kept for the next link; if
that link is lost too before the server read the claim (it reads claims only after the attach has
been written), the pane gives up the grid on the link after it, until the user acts again. Claims
the bridge held from the end until the pane heard of it, and a claim waiting for the debounce, are
dropped and never sent. A second
loss before the new link's first `resize` keeps what the pane remembered at the first, unless it has
claimed since. Meanwhile a pane that owned the grid keeps filling the pane and follows its window,
as an owner with a claim outstanding does, and any other shows the grid in force.

**Before the first claim the grid is 120 by 34** (`GhosttyService.initialSize`). The pty is spawned
at that size as `forkpty` creates it and the model is built at it: a full screen program lays itself
out from the size it finds at startup, so a terminal is spawned with a size rather than resized into
one, and the pane's first claim corrects it moments later. A terminal no pane shows has no surface
and nothing claims for it, so it stays 120 by 34, or at the last grid a viewer claimed, until some
viewer claims; a pane that shows it later is given that grid in its attach (see below). The hub keeps no record of a grid
until the first claim, so the first claim is handled as a new grid even when it is 120 by 34.

**What the pane shows** follows one rule in `PaneGrid`:

- While the pane owns the grid and nothing is outstanding, the surface's view fills the pane, and the
  surface's grid is the grid in force.
- While another viewer owns the grid, the view shows the grid in force through
  `impose(grid:on:)`, even when that is the grid that fits the pane, so that a drag or a font change
  cannot let the surface reflow by itself for a layout pass before the impose lands. That costs a
  margin of a few pixels at most.
- An owner whose last claim was answered with a grid other than its own, with no claim waiting,
  shows the grid in force too: the server's word stands until the own grid changes again.
- A terminal never shown runs at the last claimed grid, or 120 by 34 if none was ever claimed: no
  pane shows it, so it has no surface to size. A surface exists only while its pane shows the
  terminal; in the turns between the show and its first layout it is not on display yet, and then
  shows the grid in force whenever the pane decides its view (a `resize`, a lost link, a claim's
  answer), whoever owns the grid, once no claim of the pane's own is outstanding.

An imposed grid sits at the top left of the pane. A smaller one has a margin around it in the
terminal's background colour, and a larger one is cut off at the right and bottom edges. The view
never scrolls. `docs/AsciiScreens/ContentView.md` draws both.

**Between a claim and its answer**, as built (`PaneGrid.viewWhileClaimsOutstanding()`), an owner's
view fills the pane. A claim the bridge accepted makes the pane the owner at once, so during a drag
the view follows the window without waiting for the round trip: the surface reflows by itself, and
the pty and the model are resized only when the hub handles the claim. For that round trip, plus up
to 50 ms of debounce, the surface's grid and the model's differ. Output written meanwhile is the same
bytes for both, but cursor addressed output (a full screen program drawing at absolute positions) is
laid out by the surface for a grid the program did not draw for, so the surface and the model can
disagree about the screen until the program redraws, which a full screen program does once it is
told the new size. The other rule, which the code names in the same place, keeps showing the grid in
force until the answer arrives: no such disagreement, but a view that lags the window by a round trip
on every drag, with a margin or a clipped edge meanwhile. The choice is kept in that one function.

**The surface's own grid report is not a claim.** `GhosttySurfaceView` still sends the surface its
content scale and then its pixel size (in that order, because libghostty derives the grid from size
divided by scale) and reports the grid it reads back through `GhosttySurfaceHost.onResized` (and to
the pane that made it, `observeGrid`), but nothing resizes the pty from it. The first grid and metrics
reports arrive one main queue turn after `createSurface` has returned, so a handler that resolves
the surface through its own registry finds it. The first metrics report is what lets the pane work
out its first own grid.

A surface that is not in the view hierarchy is not laid out and claims nothing, with one exception:
once after a lost link, if the pane owned the grid and the new attach names the grid it claimed
last, it claims the grid in force to keep it (see "After a lost link" above). Such a surface exists
only for the turns between its pane's show and its first layout, or while SwiftUI moves it: a surface
lives while its pane shows the terminal, so no hidden surface has to be kept at the grid in force,
and a view that no container holds keeps its frame. A terminal no pane shows runs at the last grid a
viewer claimed, or 120 by 34 if none ever did (`GhosttyService.initialSize`). A pane shown before it
is on display shows the grid in force the attach names, and holds the snapshot until its surface has
that grid ("A snapshot waits for the grid" under "A terminal on another Mac", which a pane of this
Mac's terminal does the same way). A pane that owns the grid and is shown in a window
that changed size since claims the grid that fits it.

### Metrics and an imposed size

The pane can also show a grid that is not the one that fits it. `GhosttySurfaceHost.metrics(id:)`
answers the surface's cell size in pixels, its configured padding in pixels (both sides together) and
the backing scale it renders at, as a `SurfaceMetrics`, which turns a grid into the size in points of
a view that shows exactly it, `(cols * cell_width + padding_x) / scale` by the same for rows, and a
pane size back into the largest grid that fits. The padding in that formula is the configured
padding, both sides together, in pixels at the scale (each side's points times the scale, rounded
down, as libghostty rounds them), and not the pixels a surface has left over beyond its whole cells,
which also hold up to a cell of slack. The size is always rounded up to the next device pixel: a view
one device pixel smaller loses a column or a row, and one up to a cell less a pixel larger keeps the
grid. `impose(grid:on:)` gives the surface's view that size, pinned to the top left of the pane (see
"The local terminal in the pane" in `AsciiScreens/ContentView.md`); nil returns it to the pane's
size. The host keeps the grid and sizes the view again whenever the metrics change, and reports such
a change through `onMetricsChanged`, which is separate from `onResized` because moving to a display
with another scale changes the metrics and not the grid. The arithmetic was measured exact in a real
window (`scripts/imposed-grid-check.sh`), for seven grids, with the default padding and with another,
at scale 1 and at a simulated scale 2; a real scale 2 display has not been measured.

The padding is read from the configuration files the host loads (`GhosttyPadding`: Ghostty's default
files, then Wietty's overlay), because `ghostty_config_get` does not expose `window-padding-x` or
`window-padding-y`. Ghostty's default is 2 points per side, and `config-file` includes are not
followed. One value sets both sides, two set left and right (or top and bottom).
`window-padding-balance` does not change how many cells a size holds. The configured value is checked
against what the surface itself reports: every report bounds the true padding (the pixels beyond its
whole cells are the padding plus less than a cell), each surface keeps the intersection of those
bounds across reports (`PaddingWindow`), and a configured value outside them is logged once and
replaced by the upper bound, which is never below the true padding, so the pane never claims a column
or row more than it can show. The bounds start over when the cell size, the scale or the configuration
changes. With a grid imposed, a surface that shows another grid at its imposed size is logged and
sized again from the narrowed bounds, at most twice per grid and per metrics key
(`ImposedSizeCorrections`: the cell size, the scale and the configuration, the same key the bounds
start over on), so a surface that used its two corrections at one scale has two again at the next.
The padding the bounds narrow is not part of that key, since every correction moves it.

A reload reads the padding again and every surface takes its metrics again; a surface without a
window keeps the scale it last rendered at. Measured with the imposed grid check: libghostty does not
change the padding of a surface that already exists, so after a reload that changes it, an open
terminal's reports disprove the new value and its metrics keep the padding it really uses.

`impose(grid:on:)` holds a grid to what can be shown: at least 1 by 1, at most the stream protocol's
10,000 per side, and at most what fits Metal's largest texture side, 16384 pixels (measured on an M4:
a 16385 wide texture is refused), at the surface's cell size and scale. Past that bound the view shows
fewer columns or rows than the grid in force, which looks the same as clipping, and the first such
grid per surface is logged as an error.

The margin around a smaller grid is the colour the terminal draws its background in: the configured
`background` at the configured `background-opacity` (both read through `ghostty_config_get`), or the
colour a program set with `OSC 11`, which libghostty reports as a colour change action per surface
(and reports the configured colour again on `OSC 111`). It is painted only where the surface leaves
the pane uncovered; with nothing imposed the container paints nothing.

## Drawing

Redraw only when libghostty asks, coalesced onto one main queue turn. Measured idle CPU over five
seconds with a live shell and no output: draw on demand 0.06 s, a 60 Hz `DispatchSourceTimer` 0.48 s,
a display link 1.12 s. All three render correctly; the clocks just burn that per pane, and a workspace
can hold eight. `ghostty_app_tick` runs on the main thread, in response to `wakeup_cb` and once more right
after a surface is freed (`destroySurface`, see "A terminal on another Mac"), and every other call in this
API is main thread only.

The view supplies no layer of its own. libghostty replaces `view.layer` with its own `IOSurfaceLayer`
on the first frame, so a host-supplied `CAMetalLayer` survives only as a detached object and every
metric written to it is silently invisible. Write to `view.layer`, never to a cached layer.

**The user's own Ghostty configuration is loaded, deliberately** (`ghostty_config_load_default_files`).
The font, theme, and cursor they already chose for Ghostty are the right defaults for a Ghostty terminal
inside another app. It also means their keybindings are live, which is why
`onSurfaceCloseRequested` carries libghostty's `process_alive`: a `close_surface` binding (the helper
alive) closes the row of a pane of this Mac's terminal, and a helper that exited closes no row and
is the pane's helper gone (`TerminalPanes.closeRequested`).
`ghostty_init` is called with argc 0 on purpose, and `ghostty_cli_try_action` must never be called;
either would make this process behave like the `ghostty` CLI rather than like Wietty.

**Wietty's own overlay is loaded after it** (`~/.config/wietty/ghostty.cfg`, `GhosttyOverrideFile`), so a
setting Wietty offers in its Settings window wins over the user's own config for Wietty's terminals while
Ghostty.app is untouched. Two things ride on this overlay: `desktop-notifications` (see notifications.md)
and the terminal's colours (`background`, `foreground`, `cursor-color`, `cursor-text`,
`selection-background`, `selection-foreground`), which the General tab's "Ghostty colors" section writes
through `GhosttyColorSettings`. A colour left unset writes no line, so the user's own theme decides it;
a colour set here overrides that theme. Every write is followed by a reload, so a colour reaches terminals
already open (see `reloadConfig`).

## What the terminal asks of the store

Almost nothing. There is no workspace object anywhere to name, because the PTY belongs to Wietty's
server itself rather than to a multiplexer or another terminal app, so there is nothing to derive,
nothing to bring up before an open, and
nothing that can belong to something else. Two things are worth stating:

- **The job name is polled.** The terminal's model on the server reports titles and bells as they
  happen, but nothing reports a terminal's foreground command, so it has to be asked for. The poll is
  `JobPoll`, an app-wide check (see `docs/periodic-checks.md`), and it is cheap: one
  `tcgetpgrp` on the master plus one `proc_name` per live terminal, with no fork. `ProjectStore` is
  handed it as a closure, `GhosttyStack.pollJobs`, because the answer needs a live `GhosttyService`
  and the store is built before one exists.
- **The launch wipe runs once per server.** `CoreRuntime.start` calls it before the session monitor
  starts, and a second call of `start` in the same process wipes nothing: by then the rows hold the
  live sessions of this server, and wiping them would orphan their PTYs and make running terminals
  look closed. It is a per process flag rather than a `UserDefaults` one, because the wipe must run
  again on every start of a server.

`Project.windowId` has no effect: the store hands it to `GhosttyService.open`, which echoes it back
(an empty string for none) rather than minting one, and nothing acts on it.

`GhosttyService` also owns retiring a dead terminal itself rather than leaving it to whoever wired the
callback. The service's own dictionary is the source of truth, so a corpse left in it makes the census
report a dead terminal as attachable and polls a closed master. Note
the ordering that follows: the terminal is reaped before `onTerminated` fires, so a handler asking what
is live never sees the terminal it is being told about.

**Removing a row closes its terminal.** "Remove" reads as "forget this row, leave its terminal
alone", and there is nothing here for that to mean: a session id is recorded nowhere but on its row,
so the row is the handle, and dropping it silently left a live shell, its pty and its model running with nothing in the UI able to name any of them until the server
stopped. `ProjectStore.releaseOrphaned` closes them instead, on the row removal and on the workspace
removal alike.

## What happens to a terminal that stopped

The entry survives its child, and everything that acts on a terminal therefore has to ask whether
there is still a terminal to act on. Three answers follow, and they are what make a stopped row behave
like the closed row it is:

- **`probe` answers not found.** `ProjectStore.activate` reopens whatever `probe` reports not found, so
  this is what lets the play button on a finished Claude row start it again. Answering `found: true`
  for a corpse left that button doing nothing at all: the row could not reopen, and `jobKnown` was
  false because the master was closed, so the store had nothing to act on either.
- **`send` throws.** The master is closed, so the bytes went nowhere and nothing said so. An MCP
  `send_input` and a remote keystroke both looked delivered.
- **`readOutput` keeps working.** The terminal's screen model outlives the child, so the last screen
  and the scrollback above it stay readable.

The pane shows no surface for it. A selected session that has ended gets the stopped screen with a
Restart button instead (`TerminalPaneContent.stopped`, issue #70); see
`docs/AsciiScreens/ContentView.md`. A pane that was showing the terminal when it ended keeps its
surface under that screen until it is hidden. None of this costs a reader anything: `readOutput`
answers from the model, which does not care what is displayed.

While the local store is not connected (the server is gone or not reached) a row of this Mac draws
`TerminalPaneContent.serverGone`, "The server is not reachable.", before anything its stale state
says, the stopped screen included. The pane and its link stay open underneath and go on
reconnecting. A row of another Mac is drawn as before.

The reopen is what frees the model, through `TerminalService.discard`. It is a protocol method with a
default that does nothing, and `ProjectStore.activate` calls it on the old id before opening the
replacement.
It deliberately does not happen in `probe`: `probe` also answers the MCP select
(`ProjectStore.focus`), and a query must not destroy the screen it was asked about. The moment of
revival is the one moment that screen is finished
with, and without the call a revived row cost a leaked model, megabytes of scrollback, for the life
of the process. A `discard` naming a live terminal does nothing, so a caller that reached it by mistake cannot
turn a click on a running row into a silent close.

## Where events come from

`GhosttyMonitor` is the server's single listener, and its three kinds of event have three different
sources, which is not arbitrary:

- **Titles, bells and desktop notifications** come from the terminal's own model, which reads
  `OSC 0` and `OSC 2`, BEL, and `OSC 9` and `OSC 777` off the output inside `vt_write` and reports
  them through its effects (`TerminalModelEvent`). `GhosttyService` passes each on with its session
  (`onModelEvent`), and `GhosttyStack` turns it into its `MonitorEvent` and hands it to the main actor
  in one main queue block per event, FIFO with the program status reports below, which are read on
  the same thread. The surface's own reports of the same three are not listened to, so each is
  reported once whether a terminal has a surface or not. `PaneStreamHub` can count bells in the byte
  stream, but the model has already parsed them, so the hub's bell hook is left unwired here, and
  while it is unwired the hub does not scan the stream for bells at all.
- **Terminations** come from `GhosttyService`, because a child exiting is what a termination means here
  and the service is what reaps it.
- **Job names** are polled, as above.
- **Program status** (`OSC 7501`, with the `OSC 133 ; A` prompts and `RIS` resets that end its
  records) is read off the byte stream by `ProgramStatusTap`, because libghostty does not report it at
  all. It reaches the monitor from the terminal's read queue through one main queue block per event,
  which is FIFO, so a `done` cannot be overtaken by the `working` before it the way it could with a
  `Task` per event.

A close request can arrive on libghostty's own thread, so it hops to the main queue carrying the
session id rather than the view: after the hop the surface may already be gone, and a stale object
pointer would be a use after free where a missing dictionary entry is simply nothing to do.
The runtime callbacks are C function pointers and cannot capture, so they reach the one host through a
weak static; a callback that has hopped must find nothing rather than resurrect a released host.

One subtlety in that C API is easy to get wrong and silent when you do: **the userdata of a surface
scoped runtime callback is the surface's own userdata, not the app's.** libghostty passes
`surface.userdata` to `close_surface_cb`, `read_clipboard_cb` and `confirm_read_clipboard_cb`, and the
app's userdata only to `wakeup_cb`.

## Program status (OSC 7501)

The [Program Status Protocol](https://gist.github.com/mitchellh/7acae3abd8355c1c00287d67e96c913a)
lets a program say whether it is working, waiting on the user, finished, or failed, and why. Claude
Code reports it from 2.1.295. What the app does with it (the row's indicator, banners, the setting)
is in `notifications.md`; this is how it gets read.

**libghostty does not help, and a newer one would not either.** The pinned build does not parse the
sequence, and upstream Ghostty's app runtime ignores it (`stream_handler.zig`); only the standalone VT
library exposes it, through a callback this embedding API does not have. So Wietty reads it from the
byte stream it owns. `ProgramStatusScanner` finds the reports, the support query, `OSC 133 ; A` and
`RIS` in raw output, keeping its state across chunks because a sequence can be split between two
writes, and applies the protocol's limits and validation (`ProgramStatusReport`) before anything is
stored. It is a per byte state machine that buffers only while inside an `OSC 7501` or `OSC 133`,
because it sees every byte every terminal prints.

**The support query has to be answered, and answered first.** A program that implements the protocol
asks `OSC 7501 ; ?` before it reports anything, and Claude Code puts a device attributes request right
behind the query so that every terminal answers something. Whichever reply comes back first decides:
if the model's answer to the device attributes request arrives before ours, the program concludes the
terminal has no support and stays silent for the rest of its run. The model answers when the hub
hands it the chunk, later on the same read thread, so `ProgramStatusTap` writes the reply (`OSC 7501 ; ? ST`, the only bytes the
protocol ever lets a terminal send back) while the relay still holds that chunk, before the hub has
it and so before the model or any viewer can read it. The reply goes through `RawPTY.write`'s serial
queue, which is also the queue the model's replies reach the master through (the service's writer),
so ours is queued ahead of anything the model can say about the same chunk. That ordering is by
construction, and `GhosttyStackTests.theStatusAnswerStillPrecedesTheDeviceAttributes` shows it.
`GhosttyServiceTests` shows that a child asking the question reads the exact reply. Viewers' own
answers are dropped by the filter (see "Viewers are silent"), so they cannot race either.

**`Pst` in the bundled terminfo** advertises support too, as the protocol suggests. It is a hint only:
the query is authoritative, and over ssh or inside a multiplexer the entry may be missing.

## The server's own terminal

Every terminal has a second emulator beside the surface: a `TerminalScreenModel`, which is
libghostty-vt parsing the same bytes with no window, no renderer and no child. The surface can only
say what is on a terminal's screen while that terminal is displayed, in plain text and with no cursor.
The model answers for any terminal at any time, with colours, modes, the cursor and the scrollback.
Two things read it: the frames every viewer is sent, this Mac's pane included, and `readOutput`.

`GhosttyService.open` builds one model per terminal, at the grid the pty is spawned with and with
the service's `profile` (whose grapheme clustering is the surface's), and registers it in
`SharedTerminalState` before the relay starts, so the first chunk and the first viewer find it. It
is resized by the same claim that resizes the pty, right after the pty, so
its grid is the grid in force (issue 92, under "Limitations", is the exception). It is released when
the row is closed or reopened. An exited terminal keeps it.

**The model can answer the program.** A terminal replies to queries by writing to the pty. A model
built with a `TerminalProfile` and `TerminalModelEffects` answers them itself, inside `vt_write` on
the thread that wrote the bytes and under the model's lock: device attributes (`CSI c`, `CSI > c`),
XTVERSION, ENQ, the colour scheme (`CSI ? 996 n`), the colours (`OSC 10`, `11`, `12` and `4`, ending
as the query did), the sizes (`CSI 14`, `16`, `18` and `19 t`, and the in band report of mode 2048 on
every resize) from the profile, and the cursor position, the device status and the mode reports from
its own state. libghostty-vt also answers DECRQSS (`DCS $ q`), XTGETTCAP (`DCS + q`) and kitty's
colour protocol (`OSC 21`) by itself. It reports titles (`OSC 0`, `OSC 2`), bells and desktop
notifications (`OSC 9`, `OSC 777`, nothing while the profile's `desktopNotifications` is off, a bell
for one with no body) the same way. The `desktop-notifications` gate therefore gates the model's
reports, and `osc-color-report-format` is not followed: the model always answers a colour query in
the `16-bit` form (`rgb:rrrr/gggg/bbbb`), which is the setting's default. The profile holds what the surface answers: `TerminalProfile.ghosttyDefault` is libghostty's
defaults with no user configuration, and `apply` replaces it, under the lock. `DA3` (`CSI = c`) is
always answered with libghostty-vt's own `DCS ! | 00000000 ST`, and `CSI 14 t` is the grid times the
cell, with no padding; `CSI 19 t` is answered from the grid, where a surface answers nothing.
Whether the surface answers those three differently is measured, not followed.

`GhosttyService.open` builds each model with effects that answer through the terminal's pty writer
(`SharedTerminalState.writer(for:)`, looked up at each answer, so a reaped terminal answers nothing)
and report through `onModelEvent`. The writer queues the bytes on the pty's serial queue and returns,
so nothing waits under the model's lock or the hub's. `ProgramStatusTap` answers `OSC 7501 ; ?`
through the same queue earlier on the same thread, so a program's `CSI c` behind that query is still
answered second. The model is the one reporter of titles, bells and notifications (see "Where events
come from"). It is the one answerer: every viewer's answer, this Mac's pane's surface included, is
dropped by the hub (see "Viewers are silent").
`GhosttyService.profile` (and `GhosttyStack.profile`) is read by `open` and applied to every open
model when set; `apply` changes what a full reset restores for grapheme clustering and leaves the
mode in force.

**The profile comes from the ghostty configuration, with two exceptions that are read from the
files** (below). `GhosttySurfaceHost.terminalProfile` reads it
with `ghostty_config_get` (`foreground`, `background`, `palette`, `clipboard-write`,
`grapheme-width-method`, `desktop-notifications`), each key measured before it was relied on.
`cursor-color` and `enquiry-response` are not exposed by the getter (it answers false), so they are
read from the configuration's files (`GhosttyConfigText`, sharing `GhosttyConfigLine`'s line parser
with `GhosttyPadding`), understanding `#rrggbb`, `rrggbb` and `#rgb` for the colour and plain text
for the response. A `theme` is resolved as libghostty does at finalize: the theme's keys first, the
user's lines over them; a bare name is looked up in `$XDG_CONFIG_HOME/ghostty/themes` (else
`~/.config/ghostty/themes`, the sandbox's home under the test host), an absolute path is used as it
is, and `light:X,dark:Y` takes the light one. The app ships no themes directory (it does not set
libghostty's resources directory). The cell size is that of the last own surface to report its
`SurfaceMetrics`, in device pixels. The version in XTVERSION is
the linked libghostty's own (`ghostty_info()`), `ghostty ` and the version, with
`TerminalProfile.ghosttyDefault`'s literal as the fallback when it reports none.

**The profile reaches the server over the local control channel.** The window reads it and the
terminals are the server's, so it travels as a request like any other (`terminal.set_profile`, local
only, see "The terminal profile" in `docs/remote-access.md`). `TerminalProfileSender`, made by
`WiettyApp` and following the local store's state from the window's `task`, sends the host's
`terminalProfile` each time the local store becomes connected and each time the host calls
`onProfileChanged`: after every `reloadConfig()` (a colour or the notifications switch in Settings,
so no setting needs its own path to the core) and when a surface's cell size first becomes known or
changes. One request is out at a time, the latest profile wins, and a profile the server already
confirmed on this connection is not sent again. The wire form cuts `enquiry` and `xtversion` to the server's 256 bytes,
so a long `enquiry-response` is answered cut rather than refusing the whole profile, and a refusal
is logged once per connection with the server's code and message. On the server, `ControlDispatcher` checks the values
and hands the profile to `TerminalProfileKeeper`, which sets `GhosttyStack.profile` (so it reaches the
models of open terminals and of new ones) and then saves it as `terminal-profile.json` in the settings
directory (`TerminalProfileFile`). The stack starts with the profile of that file, or with
`ghosttyDefault` when there is none or it cannot be used, so a terminal opened before the window has
connected answers with the profile saved last: the defaults on the very first launch, the previous
colours after a change made outside Wietty. `CoreRuntime` reads the file as it builds the stack and
wires the keeper to the dispatcher before the control socket listens. The surface itself reports
no title, bell or notification: `RING_BELL` and `DESKTOP_NOTIFICATION` are accepted and ignored, and
`SET_TITLE` only sets the view's accessibility label.

**What a model can produce**, every read answered from the same parse:

- The paint frame (`paintFrame()`): the visible viewport as VT, with colours, the cursor, modes, the
  scrolling region and the tab stops, for a terminal that has just had `TerminalPaint.reset` (a soft
  reset, an erase and a home). What a viewer that asked for repaints is sent after a resize
  (`repaintFrame()` gives it with its grid, both read under one acquisition of the lock, so a resize on
  the main actor cannot pair the frame of one grid with the size of another).
- The snapshot frame (`snapshotFrame()`): every row of history the model still holds, oldest first,
  then the active screen, then the same cursor, modes and the rest, as VT for a terminal that has just
  had `TerminalPaint.hardReset` (`ESC c`). It comes as one value, `TerminalSnapshotFrame`, with the grid
  and the screen it was taken on, all read under one acquisition of the lock, so a write can never land
  between the bytes and the flag. Written behind that reset into a terminal of the same grid, even one
  left on another program's alternate screen with mouse reporting, a scrolling region and kitty
  keyboard flags on both screens, it leaves the same history row for row, the same screen and the
  cursor on the same cell. A line the terminal wrapped arrives wrapped at the same column rather than
  as two lines, and the blank rows at the bottom of the screen are kept, so the history is neither a
  row short nor a row long. Measured at 120 columns with a full default scrollback of coloured log
  lines: about 630 KB in about 2 ms. At 100,000 lines of such log lines: 6.4 MB in about 17 ms for the format alone, in the debug test
  host (a different content and span from the 12.3 MB snapshot of 100,000 full lines under "Serving
  the stream", where the delivery queue is held 40 to 60 ms).
  What a viewer is sent on attach and on a resync.
- Whether the alternate screen is the active one (`isAlternateScreen`).
- The plain text `readOutput` returns (`text(maxLines:)`), and the library's own binary snapshot
  (`snapshot()`), which is for restoring a terminal and not for painting one.

**The snapshot frame lays down its content with default modes and sets the modes after it.** The
library's own order is modes and tab stops in front of the content, and the scrolling region, the
cursor, the pen, the keyboard protocols and the character sets behind it. In front does no harm to a
viewport, but it does to wrapped history: with autowrap off on the source, every joined line would be
cut at the last column. So the frame is assembled from parts: grapheme clustering (mode 2027) stated
outright, because it decides how many cells a joined emoji takes and the reset puts back the
receiver's default rather than the source's; then the modes that must be in force before the content,
in the library's order (the switch to the alternate screen, and the column modes 3 and 40); then the
content with no extras; then the other modes and the tab stops; then everything the library writes
behind the content. The parts in front of and behind the content are cut out of the library's output
for the last row alone, and the part behind is taken from a pass that also wrote the modes, because
the cursor position the library writes is relative to the scrolling region only when that same pass
wrote origin mode.

Two tests guard this construction. The autowrap test is the only one that fails against the library's
single pass. The scrolling region test guards the cut: it fails when the part behind the content comes
from a pass that did not write the modes, since the cursor then lands two rows low. The tests for line
drawing and for left and right margins pass either way; they pin behaviour, not the order.

Modes 3 (132 columns) and 40 (allow the switch) are tracked by the library, which really changes the
grid and clears the screen. The library writes 3 before 40, so on a receiver just reset the 3 finds the
switch not allowed and does nothing: the receiver keeps the grid it was told and is left allowing the
switch, as the source is, but without mode 3 set. Not every receiver turns 40 off on a reset (SwiftTerm
keeps it, and honours mode 3), so the frame writes `?40l` in front of the 3 as well, and the library's
own 40 still follows it.

A frame that cannot be cut is a bug and says so. When any formatter pass fails (a failed pass is never
mistaken for an empty row), when the library's output does not have the expected shape, or when the
part in front holds a sequence the cut does not understand, the fault is logged as an error and the
frame is the library's single pass with mode 2027 stated in front of it, which is wrong only for a mode
that changes how content is laid down. Only the test host stops there, on an assertion
(`TerminalFrameFault`): a Debug build is what the app is run as day to day, and a terminal state nobody
foresaw must not take it down. Every failed formatter pass is logged too, wherever it happens, because
the empty paint or text it falls back to looks like a terminal with nothing to show. No test reaches
the fallback itself: it cannot be reached without a seam in the code, and none was added. The policy
(log always, stop only the test host) is tested on its own.

Two limits of the snapshot frame are known and not handled here:

- A frame taken on the alternate screen leaves the receiver's primary screen empty, and its saved
  cursor wherever the receiver had it. The hub answers that by sending a fresh snapshot when the
  terminal leaves the alternate screen (see "Serving the stream"), which is the only remedy: the
  formatter has no documented way to write the screen that is not active.
- A cursor in the pending wrap state (a line written to the last column, nothing after it yet) is not
  restored, so on the receiver the next character overwrites the last column instead of wrapping. The
  paint frame has the same limit.

Both frames leave out the palette, for the reason given under "Serving the stream". Both paint
the active screen only: on the alternate screen the snapshot frame is that screen with no history,
because the alternate screen has none, and the primary screen underneath is not in it. libghostty-vt's
formatter is documented to read the active screen. It will in fact format the primary screen while the
alternate one is active when handed a selection of tracked grid references taken on the primary screen
before the switch, but that is outside what the headers promise, and the cursor and modes it would add
are the alternate screen's. The other route, decoding the binary snapshot into a second terminal and
leaving the alternate screen there, works within the contract at the cost of copying the whole
terminal. Neither is used.

**One lock per model**, held for the whole of each call, because libghostty-vt is not reentrant and
its callers are on three queues: the pty's read queue for a write, the hub's delivery queue for a
paint or a claim's resize, and the main actor for a text read. What is called often is cheap (a parse
runs at hundreds of megabytes a second, a paint frame formats one viewport). One call is not: **a
change of column count reflows the whole scrollback under that lock**, and on a full scrollback that
is slow enough to hold the terminal's own output behind each claim of a window drag (at most one per
50 ms per viewer, which the hub enforces, see "Sizing"). The resize runs on the hub's delivery queue,
so while it reflows no queued viewer of any terminal is delivered to either. It is a known cost and
not yet solved.

**History is a setting**, `scrollback-lines` in `~/.config/wietty/config`
(`ProjectStore.scrollbackLines`, `TerminalScrollback`), with a control in Settings, General: a stepper
of 1,000 lines under "Terminal history" (`ScrollbackStepper` and `ScrollbackControl`, drawn in
`docs/AsciiScreens/SettingsView.md`). The default is 10,000 lines
per terminal and the range is 1,000 to 100,000; a value outside it, typed into the file by hand, is
brought to the nearer end. The number is a memory decision. A retained row costs roughly 1 KiB at 120
columns whatever is written on it, and the cost is only paid once the rows exist. Measured on ten
models at 120 by 40, each filled past its limit with plain lines: 10.2 MiB per terminal at 10,000
lines, 1.2 MiB at 1,000 and 99 MiB at 100,000. Thirty full terminals at the default are about 300
MiB. The library prunes a whole page at a time, so a full scrollback holds between its limit and about
one page under it, depending on where in a page the last line fell: with short log lines, 9,605 to
10,000 rows at the default and 120 columns, and 409 to 1,000 at the floor and 80 columns.

**The limit is read when a terminal opens.** `GhosttyService.open` asks for it once, on the main
actor, and builds the model with it, so a change applies to terminals opened afterwards and one that
is already open keeps what it started with. Neither the pty's read queue nor the hub's ever reads the
setting. The service is built before the store that holds it, so `GhosttyStack.followScrollbackSetting(of:)`
is what points one at the other, called by `CoreRuntime.init` as it makes the store, before any
terminal can be opened. A restart or a reopen of a row builds a new model, so that is how an
open terminal takes a changed limit. Below the floor of 1,000 lines there is under a megabyte per
terminal to save, less than one terminal's surface already costs, and an MCP read, which may ask for
200 lines, would come back short more and more often (see "Reading a terminal's output" for when it
still can); the ceiling is where a typo in the file stops being able to take the machine with it.

**What the setting bounds.** Three things, all of them the model's:

- What a viewer on another device is sent. A `snapshot` is every row of history the model holds and
  then the screen, so the setting is how far back the browser, the iPad and the pane of another Mac
  are given on an attach and on a resync. What each of them can do with it is its own emulator's
  business, and only two of the three can scroll into it:
  - The pane of another Mac keeps what that Mac's Ghostty `scrollback-limit` allows (see
    "Limitations"), which with Ghostty's default was about 46,000 to 48,000 of 100,000 log lines.
  - The browser page gives xterm.js a `scrollback` of 100,000 lines, the setting's ceiling, because
    the page cannot know the setting (`Wietty/remote_index.html`). Without it xterm.js keeps its
    default of 1,000 lines, the setting's floor, and no value of the setting would have changed what
    a browser shows. A test reads the served page for the option; what a real browser then keeps
    was not observed.
  - The iPad receives the history and shows the screen only: its terminal view has scrolling turned
    off. For the iPad a higher setting costs a larger snapshot and buys nothing.
- The memory per terminal given above.
- The size of a snapshot, and the cost of a reflow on a change of column count. Nothing else caps a
  snapshot: see "Snapshot sizes" under "Serving the stream".

**What it does not bound.**

- The history this Mac's own pane scrolls through. The surface keeps its own, sized by Ghostty's
  `scrollback-limit`, which is a number of bytes and not of lines, in the user's Ghostty
  configuration. Wietty never writes that key: `GhosttyOverrideFile` writes only the lines it manages
  into `~/.config/wietty/ghostty.cfg`, and `scrollback-limit` is not one of them, so there is no
  control for it and a line the user adds by hand is kept. A pane is made when it shows the
  terminal, and its first snapshot holds the model's history and screen, as after a lost link (see
  "After a lost link, the pane's history is the model's" under "The link and the bridge"), so what
  the pane can scroll back to starts from the model's history, bounded by this setting, and grows
  from the live stream while the pane is shown. A full screen program's screen comes with no history
  under it.
- Output that arrives while a pane shows the terminal, on this Mac or on another. It goes into
  the pane's surface as it arrives and stays there up to that surface's own limit, whatever the
  setting is. With the setting at 1,000, `seq 1 200000` in a shown pane could be scrolled back
  about 46,000 lines (seen by hand on 2026-11-27). The setting shows only in a viewer that opens
  the terminal afterwards.
- The surface history of a terminal on another Mac shown here, which is this Mac's
  `scrollback-limit` again. The other Mac's `scrollback-lines` bounds what is sent, this Mac's
  `scrollback-limit` bounds what is kept.
- How far an MCP read reaches, at the default and above. `readOutput` could reach every line the
  model keeps, but its one caller, `get_process_output`, returns at most 200 lines
  (`MCPToolRouter.maxOutputLines`). Only near the floor can the setting shorten such a read, and only
  for long lines: see "Reading a terminal's output".
- Terminals that are already open.

A line of the setting is a row of the model's history at the grid in force, so a line the terminal
wrapped counts once per row it takes.

The two libraries share several hundred symbols. `scripts/coexistence-check.sh` is the run that shows
they agree in one process, under the address sanitizer, with a real surface; `CLAUDE.md` describes it.

## Serving the stream

Every viewer of a terminal is served by `PaneStreamHub`: a browser, an iPad and another Mac through
`RemoteServer`'s attach route, and this Mac's own pane through `LocalStreamServer`. The producer is
`TerminalRelay` writing into `PaneStreamHub.write`, so the bytes on the wire are the child's own,
exactly: the hub delivers `StreamMessage` values (from `wietty-shared`) and a `data`
message carries the bytes as they were read, with nothing decoded, replaced or held back. A viewer's
terminal decodes them, as it would from any pty. `docs/remote-access.md` is the protocol reference. The
things worth stating here follow.

**A viewer is first sent the grid and a snapshot.** On attach the hub sends a `resize` with the grid,
then a `snapshot` (on the wire both come after the server's `hello`, which the route queues before it
attaches): `TerminalPaint.hardReset` (`ESC c`) and the model's snapshot frame, which is the
history the model holds, the screen, the cursor, the modes, the scrolling region and the tab stops.
The reset is the hub's and appears once; the frame carries none of its own. Two things are deliberately
not in it:

- The palette. The formatter can restore all 256 entries with `OSC 4`, but what it would write is the
  model's own table, which is the profile's palette (the `palette` lines of this Mac's configuration
  and what a program set with `OSC 4`), not the theme of the viewer and not the colours a theme gives
  the surface, which the model's profile does not carry. Sent, it would replace the viewer's colours
  with a third set. Left out, a viewer draws indexed colours with its own theme, as it does for the stream.
- The screen underneath an alternate screen. A viewer attaching while a full screen program runs gets
  that program's screen. The hub remembers such a viewer, and sends it a fresh snapshot when the
  terminal leaves the alternate screen (see below).

**A grid that moves** is told to every viewer with a `resize`. What else a viewer gets depends on the
mode it attached with (`ResizeMode`). A `repaint` viewer is also sent a `repaint`: the model's paint
frame of the visible screen behind `TerminalPaint.reset`, a soft reset, an erase and a home, because the
frame itself erases nothing and it lands on a viewer that already shows something. It is not a hard
reset, which would also throw away the viewer's history, on every notch of a window drag. A `reflow`
viewer reflows by itself and gets nothing more.

**A viewer that lost its place is resynchronised.** `resync(connectionId:onUnavailable:)` makes the
same join as an attach for one viewer that is already there: the other viewers get the outstanding
bytes, and this one gets a `resize` and a `snapshot`. It is what a `ViewerQueue` asks for when it
overflows. It is always answered: either the snapshot comes, or `onUnavailable` is called, when the
viewer or its session is gone or no snapshot could be built. The answer comes later, on the delivery
queue, because the request comes from inside a delivery to that very viewer, while the bytes of that
delivery are still on their way to the viewers after it. Run on the spot, the join would hand those
viewers the next bytes before the current ones.

**Between the hub and a socket.** `RemoteServer`'s attach route gives each viewer an `AttachedViewer`:
a `ViewerQueue` bounded at 4 MiB that `onMessage` pushes into, so a slow socket never holds up the
delivery queue, and one writer task per socket that drains it in order. The server's `hello` is pushed
before the attach, so it is the first frame. An overflow asks for a resync through `ResyncThrottle`, at
most one per viewer per 250 ms, because each one formats the whole history on the delivery queue under
the session's lock; requests in between fold into one that runs when the interval is over. The writer
and the reader of a socket are two child tasks, and whichever ends first ends the other, after which
the viewer is detached and its queue finished. `docs/remote-access.md` has the wire side.

**The alternate screen rule.** A viewer whose last snapshot was taken on the alternate screen holds an
empty primary screen underneath it. While such a viewer exists, the hub asks the model after each
write, under the session's lock, whether the alternate screen is still active (`onAlternateScreen`). When
it is not, every viewer it remembered is resynchronised and forgotten. A viewer that attached on the
primary screen already has the screen underneath and is never resynchronised by this. There is no
documented way to have the formatter write the screen that is not active, so a fresh snapshot once the
program has left is the design, not a stopgap.

**The frames and the stream meet at one byte.** An exact snapshot only helps if the stream picks up at
the very byte the snapshot stops at. One chunk early and a build log shows lines twice; one chunk late
and lines are missing. So the hub is the single place that knows the offset, and it holds one lock per
session to keep it:

- `write` appends a chunk to the session's buffer and writes it into the model (`onIngest`) under
  that lock, as one step. Whenever the lock is free, what the model has parsed and what the hub has
  accepted for delivery are the same bytes.
- `attach` takes the lock and does three things before releasing it: it takes what is buffered, asks
  for the snapshot (`onSnapshot`), and registers the viewer. The bytes taken go to the viewers that were
  already there and not to the new one, whose snapshot already holds them. Everything accepted
  afterwards goes to all of them.
- A resync makes the same join for one viewer, and a resize the same join for the repaint: what was
  accepted before the frame is delivered ahead of it, and everything after follows it.

Nothing is delivered under a lock. What a join or a flush takes under the session's lock is handed to
the viewers after the lock is released, on one serial delivery queue for the whole hub: the flush
timer, a quiet flush, an attach, a resync, a resize and an ending each take bytes and then hand them to
viewers, and two of those running at once could take in one order and deliver in the other. `attach`
runs on that queue synchronously, which is what puts a viewer's snapshot ahead of its first stream
bytes. A viewer's `onMessage` is therefore always called on that queue with no lock of the hub held, so
it may ask for a resync; it must not call `attach` or `flush`, which wait for the queue.

The lock is per session because a parse runs under it, and one terminal printing a build log must not
hold up the bytes of the terminal next to it. For the same reason the flush is cheap under it, a swap
of the buffer and the list of viewers and nothing else, and the flush timer does not simply wait for a
session's lock: a session whose model is busy (a reflow after a resize can hold a write for a long
time) is skipped for that tick and its bytes go out on a later one, so the viewers of every other
terminal keep receiving. Skipped, but not without limit. A writer parsing a flood holds the lock chunk
after chunk, and `NSLock` is not fair: a thread waiting for it loses to the thread that unlocks and
locks again, so a timer that only tried the lock could miss such a session for as long as the flood
lasted. After three ticks in a row on which the lock was held, the flush asks the session's writer to
stand aside at the start of its next write (`Stream.standAsideForAFlush`) and tries for the lock for up
to 4 ms. A session that is merely busy is flushed then. When the flush gives up, its request stays up,
so the writer stands aside at the start of its next write and the next tick finds the lock free: a
session is skipped at most five ticks in a row, as long as no single write holds its lock for longer
than a tick and those 4 ms together. One still stuck costs everyone else 4 ms per tick rather than a
delivery queue parked for as long as it is stuck. A session without a queued viewer is never asked to
stand aside, since its flush would hand the bytes to nobody. Until phase 3 of issue #84 the flush also
decoded the bytes into text under that lock, byte by byte, and that alone capped a terminal at about 3
MiB/s.

**Coalescing, and a quiet terminal.** Output is delivered on an 8 ms timer, so a burst coalesces into
one message, of at most 256 KiB: a larger batch, which a flood can build in one interval, goes out as
several `data` messages in order, because a single message over the 4 MiB a `ViewerQueue` holds would
overflow it even when it was empty. A write into an empty buffer when the session's last flush is more
than 8 ms old is delivered at once instead, so the echo of a keystroke on a quiet terminal does not
wait for the next tick. A steady stream still goes out on the timer. The rule applies only to a session
with a viewer: a write nobody watches would be flushed to nobody, so it stays in the buffer for the
next tick, which empties the buffer of every session, watched or not.

Two things keep the join honest at its edges. A character cut by the moment of a join reaches the
viewer whole: the model has its first bytes and has drawn nothing of it, so the frame does not hold it,
and the rest arrives in the stream after the frame. So the hub keeps the last bytes of the stream when
they start a character that has not finished (at most three, found from the last four bytes of each
write) and puts them behind a snapshot or a repaint. An escape sequence cut by that moment is not
protected in the same way: the model has consumed its first half, and the viewer receives the second
half as text. It takes a join landing between two reads that cut a sequence, and the next redraw
corrects it.

**Two kinds of viewer** (decision P1). Everything above is about a queued viewer, the kind the
WebSocket route attaches: its output is batched, handed over on the delivery queue, and dropped and
resynchronised when it falls behind. `PaneStreamHub.attachLocal(session:resize:write:)` attaches the
other kind, a local viewer, which is what the Mac's own pane is: `LocalStreamServer` attaches one for
each connection of a pane's link, with the resize mode the link's `hello` names (`reflow`). A local
viewer is written to with a blocking write on the thread that reads the pty. Its attach is the same
join as any viewer's (a `resize`, a `snapshot` with the started half of a character behind it, then
the stream), and after that each chunk is written to it by the thread that called
`write(session:bytes:)`, before that call returns: no 8 ms batch and no hop to the delivery queue.
`write` may block, and while it does the pty's read thread waits with it, so the child waits on a full
pty as it would behind a slow terminal. Nothing is ever dropped, so it is never resynchronised: the
alternate screen rule does not apply to it, and a `resync` asked for its id answers `onUnavailable`. A
session whose only viewers are local keeps nothing in its buffer and schedules no quiet flush.

The messages for one local viewer come from three threads: output from the writer's, the attach (the
grid and the snapshot, or the ending of a session that is gone) from the thread that called
`attachLocal`, and a `resize`, a `repaint`, a claim's answer and `ended` from the delivery queue. The
delivery queue takes the snapshot under the session's lock, as for any join, and reserves the viewer
for the attaching thread, which writes it once the queue has let go, followed by whatever the queue
left with the viewer meanwhile, until nothing is left, as the queue itself does as a writer. Until it
gives the viewer up, the writer thread waits for it before accepting a chunk, and waits with the
session's lock released: the chunk is in neither the model nor the stream yet, so it follows the
snapshot and what was left, and the delivery queue can still take the session's lock for a claim, an
attach or an ending. Waiting under that lock instead would let a pane that does not read its snapshot
hold the delivery queue the moment the queue wanted this terminal's lock. At most one thread writes
to the viewer at a time, the one that made it busy, and who that is gets decided while the session's
lock is held. A thread with messages for an idle viewer becomes its writer, releases the session's
lock and writes. When the viewer is busy, the writer thread waits for it, still holding the session's
lock, because that wait is the backpressure; the delivery queue never waits: it leaves its messages
with the viewer and goes on. Whoever becomes the writer next writes what was left first. The writer
thread does not stay to write what was left while it wrote, since a pane that reads slowly during a
window drag could keep it from its next chunk for as long as resizes came; it hands that to the
delivery queue, which writes it once the viewer is idle. Checking for a left message and giving the
viewer up happen in one critical section, so nothing is stranded. The order the viewer sees is
therefore the order in which the session's lock was held for its messages, which is the stream's: a
repaint taken from a model that has parsed a chunk cannot be written ahead of that chunk, and a resize
left during a chunk goes out after it and before the next one. What is left is control messages only,
never output, and it is coalesced: with no output between two left messages, a later repaint replaces
earlier repaints and resizes that are not a claim's answer, and for a viewer that reflows a later
resize replaces earlier ones. Every claim's answer is kept.

`detach` of a local viewer marks it gone and then waits until its `write` is not running, and for
nothing else: not for the session's lock, which the writer thread may hold while it waits for that
very write. After it returns, the viewer's `write` is not running and is never called again, unless
`detach` was called from inside that `write`, when it returns at once. A blocked write must therefore
be released first: the owner shuts its socket down, then detaches, then closes the descriptor. The
thread that drains a local viewer's transport must never wait on the hub (no `attach`, no `detach` of
a queued viewer, no `detach` of that local viewer either, since it waits for a write in progress,
nothing that waits for the delivery queue or a session's lock), directly or through anything it
waits for (the main actor, the cooperative pool, another thread), because those can be waiting for a
write that only its reading lets return.

The cost comes in two cases. When a pane stops reading while output is being written to it (the
usual case, the writer thread is the writer): that terminal's pty read waits and so does its child;
its other local viewers get nothing until it reads; a resize, a claim's answer and an ending for its
local viewers are left with the viewer and delivered when it reads; nothing else waits. `detach` of
that viewer waits for the blocked write, so its owner shuts the socket down first.

The attach costs the same as output, and no more. A pane that reads its snapshot slowly or not at
all holds the thread that attached it (in `LocalStreamServer`, its own connection's thread) and its
own terminal, whose output waits for the snapshot: the terminal's other local viewers and its queued
viewers (a browser, an iPad, another Mac) get no new output meanwhile. A resize, a claim's answer
and an ending for the pane are left with it, and the attaching thread writes them too before it lets
go, so grid changes arriving meanwhile lengthen the wait, at most one per 50 ms per claiming viewer.
Nothing else waits. A pane that has stopped holds its terminal until 5 seconds after it last read,
when the server drops it; a pane that reads slowly but steadily holds it for as long as the whole
snapshot takes (3.8 seconds measured for 1.2 MB at 320 KiB/s). What the delivery queue still pays is
the format of the snapshot: measured with a full default history of 1.2 MB, 5 to 11 ms whether the
pane read at once, slowly, after 4.5 seconds or never (before, the queue was held for 3 to 5 seconds
by the last three), and about 40 to 60 ms for a snapshot of 12.3 MB, with 100,000 full lines of
history.

**Snapshot sizes.** A snapshot is one message holding every row of history the model keeps, so its
size follows the `scrollback-lines` setting and what the rows hold. Measured at 120 columns with the
history full:

| history | content | snapshot | source |
|---|---|---|---|
| 1,000 lines (the floor) | synthetic log lines | 0.1 MB (97,982 bytes) | gated check, `hist1k` |
| 10,000 lines (the default) | synthetic log lines | 1.2 MB (1,200,362 bytes) | gated check, `hist10k` |
| 100,000 lines (the ceiling) | synthetic log lines | 12.3 MB (12,312,356 bytes) | gated check, `hist100k` |
| 100,000 lines (the ceiling) | synthetic dense lines | 34.3 MB (34,288,049 bytes) | gated check, `dense100k` |
| 10,000 lines (the default) | "coloured log lines", not recorded further | about 630 KB | a source comment only |
| 100,000 lines (the ceiling) | the same | about 6.4 MB | a source comment only |

How far each figure can be trusted differs, so the table says where it comes from.

- **Gated check.** `scripts/remote-surface-check.sh` runs `RemoteSurfaceMeasurementTests`, whose
  sessions (`showCases`) are filled with generated content: a log line is about 90 characters with a
  dimmed timestamp and a green level (`logLines`), a dense line is 119 characters with a 256 colour
  change every eight cells (`denseLines`). The byte counts are what that run reported on 2026-11-26.
  They are exact for that content and say nothing certain about any other. The suite is skipped in an
  ordinary test run, so nothing reproduces them without running the check.
- **A source comment only.** The 630 KB and 6.4 MB stand in the comment on
  `GhosttyVtTerminal.snapshotFrame()`, as measured on the model alone. No committed test produces
  them and the comment does not say what the lines held beyond "coloured log lines". That they are
  about half the gated figures suggests shorter lines, which is a guess.

Read together: a snapshot of log output is somewhere around 0.6 to 1.2 MB at the default and 6 to
12 MB at the ceiling, and output that changes colour all along every line was 2.8 times the larger
figure. Real terminal output was not measured, and neither was content denser than the dense lines.

Every show of a terminal costs its snapshot, this Mac's own pane included, since a pane's surface is
made on show (step 2b). The same check times it for a terminal of this Mac with 10,000 lines of
history (`snapshotOnShow`): 20 shows through `TerminalPanes`, each from `open` to the pane's first
`live` and to the snapshot written to the helper, printed as `STEP5 SHOW-LOCAL` lines with the median
and the worst. Above 150 ms at the median is one of the step 2b design's stops (its section 10).

Nothing but the setting caps a snapshot on the server. An upper size reached by sending less history
was planned for step 4b of phase 3 and was not built: the hub sends all the model holds, to every
viewer, on every attach and every resync. The only other bound is the receiver's:
`StreamProtocol.maxMessageSize`, 64 MiB, above which the package's client fails the message and the
viewer sees a lost connection. The largest snapshot measured is a little over half of that. What a
large snapshot costs a slow link is in `docs/remote-access.md`, "The terminal stream".

When the delivery queue itself is the writer (a resize, a claim's answer, an ending or a drain sent
to a viewer that was idle) and the pane stops reading in the middle of that write, the delivery queue
is parked until the pane reads or the owner shuts the socket down. While it is parked no queued
viewer of any terminal receives anything, nobody can attach, other terminals' buffers grow, and their
WebSocket viewers are resynchronised afterwards. This needs the viewer's transport to refuse a
message of a few dozen bytes, which means a socket buffer that is already full on a terminal that is
producing nothing. The transport's owner should therefore give the socket a send buffer large enough
for control messages; `LocalStreamServer` gives each accepted socket 256 KiB. It also bounds the
rest: the connection is ended if the client reads nothing for 5 seconds while a message other than
`data` is being written to it, so a pane that stopped reading parks the delivery queue for 5 seconds
at most after it last read, and holds its own terminal as long during its attach. That bounds a client
that has stopped, not one that reads very slowly, and several stopped panes cost 5 seconds each.
`data` has no such deadline, by design: it waits for as long as the pane does not read, because that
wait is the backpressure, and it runs on the pty's read queue rather than on the delivery queue.

A pane the server dropped this way is not lost for good. Its link ends as a lost connection, and the
pane (`TerminalPane`) makes a new one while the terminal lives: at once, then after 250 ms, doubling
up to 5 seconds, the count starting over once a link has stayed live for 10 seconds
(`RemoteReconnectPolicy`, with `ReconnectBackoff`); for a pane of this Mac's terminal without end and
without a bar. The new link's attach brings a snapshot, which begins with a full reset, so the surface starts over from
the server's screen. The backoff is there because a pane that is still stalled is dropped again
within the deadline, and each attach costs a snapshot it cannot deliver: formatted on the delivery
queue, and held for its terminal for up to 5 seconds.

`PaneStreamLocalViewerTests`
covers the thread, the backpressure, the order under a race with an attach and with grid changes into
a slow viewer, messages left with a busy viewer and that the delivery queue does not wait for it, the
ending, `detach`, a claim, and the two bounds above. Its attach tests block the attaching thread's
write and show that the delivery queue stays free, that what arrives meanwhile (another viewer's
resize, the viewer's own claim's answer, output, an ending) follows the snapshot in order, that
`detach` keeps its contract, and two local viewers of one session.

`PaneStreamJoinTests` races a writer against an attach and against repaints, plays everything the
viewer was sent into a terminal of its own, and asserts every numbered line is there exactly once.
`PaneStreamResyncTests` covers the resync, the alternate screen rule, the quiet flush and input.
`ViewerResyncTests` covers the rate limit, and `RemoteAttachRouteTests` the route on a real socket.

**A viewer is also told when the grid moves.** The grid moves only by a viewer's claim, through
`PaneStreamHub.claim(connectionId:cols:rows:)`: the own pane's through its bridge and the local socket,
a browser's or an iPad's through the attach route. A claim for a new grid is handled on the hub's
delivery queue: the hub calls `onClaim` (wired to the resizer `GhosttyService` registers in
`SharedTerminalState`, which resizes the pty and then the model) and only then takes the repaint, which
comes from the model and would otherwise paint the screen as it was before the reflow. Every viewer is
told the grid, with `own` true in the claimant's `resize` only. A claim for the grid already in force
resizes nothing and is answered to the claimant alone, with one `resize` whose `own` is true; a
queued claimant is first sent the bytes accepted before it, as a flush would send them. "Already in
force" is judged against the grid the hub last announced, and it has announced none before the first
claim. The grid announced is the repaint's when there is one, which is the model's and can differ
from the grid claimed; it then becomes the record. Claims are handled one by one in the order they
arrive: each claim for a new grid resizes the pty, reflows the model under its lock, takes a repaint
for the viewers that asked for repaints and sends every viewer a message, all on the delivery queue.
That is why the hub holds each viewer to one claim per 50 ms, the pane's own pace: a claim sooner
than that is held and the claims it replaces are answered with the grid in force and not applied
(see "Sizing").

A claim's resize runs on the hub's delivery queue and reaches the pty and the model through
`SharedTerminalState`, never through the service. The census, the model feed, the frames and the input
writer are asked by the hub from the pty's read queue, from its own, and from the thread a viewer's
input arrived on, and answer from `SharedTerminalState` and the model, both lock guarded. Nothing on a
hub queue reaches back into the main actor isolated service.

**A viewer is told when the terminal ends**, and that also takes wiring here. The census answers an
attach that has not happened yet; a browser or an iPad already watching a session has nothing else to
learn from, because the terminal is a PTY in this process. So `GhosttyService` reports a stream that
is over through its own hook, which `GhosttyStack` wires to `PaneStreamHub.endViewers(ofSession:)`.
Both ways a terminal ends are reported: the child exiting, and the row being closed. The bytes still
buffered are delivered ahead of the ending. Without the hook a viewer went silent forever, which is
indistinguishable from an idle terminal and is exactly the state the census exists to prevent for a
viewer arriving later.

A frame that could not be built is never an empty screen: a session whose model is gone gives no
snapshot and no repaint, and the hub logs it. A new viewer then starts from the stream alone, a resync
answers `onUnavailable`, and on a resize the viewer is sent the bare `resize`.

## The link and the bridge

The pane makes this Mac's own terminal a local viewer of the stream, as it makes another Mac's a remote
one (`TerminalPanes`, see "A terminal on another Mac"). When it shows the terminal it makes a
`TerminalBridge` whose socket the surface's `wietty-pty` connects to, with a `LocalSocketLink` to the
app's `LocalStreamServer` for that session, and an `OwnPaneGrid` that claims the grid through the
bridge; when it is hidden it stops the grid and the bridge and destroys the surface. What it does on
each end of a link is its policy's (`TerminalPanePolicy.local`, carried out by `RemoteReconnectPolicy`):
a link that ends as `.connectionLost` while the terminal lives is made again, at once, then after 250
ms, doubling up to 5 s, the count reset once a link stayed live 10 s, without end and without a bar.
Before the new link the pane's grid drops the claims the bridge held since the end and starts its count
of unanswered claims over; whether it claims again is decided by the new link's first `resize` (see
"After a lost link" under "Sizing"). On `.sessionEnded` the pane keeps its bridge, helper and surface
under the stopped screen until it is hidden. A `.refused` link (the server is at its cap and answered
`busy`) is final: the pane shows the refusal with a Reconnect button. The helper going away is the
pane's too: it shows `TerminalPane.helperGoneText`, its surface and bridge go, and `TerminalPaneView`
makes the pane again once by itself (`TerminalPanePolicy.reopensRefused`); the terminal keeps running
throughout. The pane learns of it from the bridge for a helper that had connected. For one that exits
before it connects (a crash at start, a socket it cannot reach), which the bridge never accepted and so
never reports, it learns of it from libghostty's close request for the exited child (below), which
libghostty sends with the next key typed into the pane (see "An exited shell leaves a notice on its
surface" under "Limitations"), not by itself. Until that key the pane keeps trying links no helper
carries.

**After a lost link, the pane's history is the model's.** A fresh link is attached like any viewer:
`LocalStreamServer` calls `PaneStreamHub.attachLocal`, which answers with a `resize` and a
`snapshot`, and the snapshot is `TerminalPaint.hardReset` (`ESC c`) followed by every row of history
the model holds and the screen. The bridge writes that payload to the helper unchanged, so the
surface is reset, its own history with it, and rebuilt from the server's. Here `scrollback-lines`
does bound what this Mac's own pane can scroll back to: a pane that had kept more than the model
(Ghostty's `scrollback-limit` allowing it) has the model's rows afterwards, as every pane has when it
is shown (see "What it does not bound" under "The server's own terminal"). A local link is lost when
the server
drops a pane that stopped reading for 5 seconds (see "Serving the stream") or when its socket fails;
it is not part of ordinary use. Two things follow from the pane being a local viewer. If the terminal
is on the alternate screen at that moment, the snapshot carries that screen and no history, and
since the alternate screen rule does not apply to a local viewer, no second snapshot follows when
the program leaves: the pane's primary screen and history then stay empty of everything from before
the loss, while the model still holds it for other viewers. And none of this was observed on a real
own pane: it is read from the code path, and the reset and rebuild of a surface that already holds
history is what `scripts/remote-surface-check.sh` measures for the pane of another Mac, which is fed
through the same kind of bridge. What the same check measures on a real own pane is the show: a
terminal of a real stack, shown through `TerminalPanes`, its new surface built from the model's
snapshot and compared with the model, again after a hide and a show (`localPaneThroughTerminalPanes`,
`STEP5 LOCAL` lines).

`LocalSocketLink` is a client of `LocalStreamServer` for one session, behind the protocol
`TerminalStreamLink`. `start()` returns at once: a reader thread of its own connects and then decodes
frames and calls `onMessage` with each, in order, reading the socket again only once the callback has
returned; a writer thread writes what `start`, `send` and `claim` queued, the `hello` first. The
server's `hello` is consumed. An `ended`, an `error`, a closed socket and a first frame that is not a
`hello` each end it, once, through `onEnded`, with the package's `TerminalEndReason`. `send` queues
input in frames of at most 64 KiB, and waits while 256 KiB of input is already queued, so a server
that does not read holds back the thread giving it input (the bridge's helper thread, and through it
the surface) rather than letting input pile up; a stop or an end releases it. `claim` queues one
`resize` and never waits, whatever input is queued. `stop()`
fires no `onEnded`, and from outside a callback it returns only once no callback runs, so nothing
arrives after it.

`TerminalBridge` owns the raw socket `wietty-pty` connects to (bound by `PrivateSocket.listen`, which
the server uses too: mode 0600, close on exec, no SIGPIPE) and accepts one client. It starts its link
only when the helper has connected, writes the payloads of `snapshot`, `repaint` and `data` to the
helper unchanged, hands `resize` to `onResize` and the link's end to `onEnded`, and sends the
helper's bytes to `link.send` (dropped while no link is live). Claims made while no link is live are
all kept, in order, up to 4096, and sent to the next link that starts; they are not folded, because
the server answers each one and the owner counts the answers. A claim outside 1 to 10,000 columns or
rows, which the hub would ignore without an answer, is refused: `claim` returns false, and the owner
counts only a claim for which it returned true. The owner resets that count in `onEnded`, and at a
`reconnect` no `onEnded` preceded, since a claim sent to the old link may never be answered. The helper going away stops the link and
calls `onHelperGone`; the link ending keeps the helper, so `reconnect(with:)` can attach a new link to
the same surface. The owner calls `stop()` in every case.

It is meant to be called from the main actor, so `init`, `claim` and `reconnect` never wait for a
write, to the helper or to the server. `reconnect`, meant to be called from `onEnded`, stops the old
link on a queue of the bridge's own, and decides which link may write to the helper under the lock
every helper write holds, so no message of the old link is written after the new link's first write.
A callback of the old link already running may still finish after `reconnect` returns. `stop()` waits only for an `onResize` or `onEnded`
that is running. The callbacks run on the bridge's and the link's threads and must hop to the main
thread asynchronously: the surface's pty read thread can wait on a mailbox only the main thread
drains, and while it waits the helper is not read.

Neither buffers the stream. The bridge writes to the helper inside the link's `onMessage`, with a
blocking write, so a surface that stops reading fills the helper's socket, which holds the link's
thread, which fills the link's socket, which holds the server's blocking write on the pty's thread.
What the link holds meanwhile is the frames that one read of 64 KiB carried and at most one partial
frame. The pane is therefore lossless end to end, at the cost the local viewer section above
describes. `LocalSocketLinkTests` and `TerminalBridgeTests` cover both, the latter once end to end
with the real server, link, bridge and bundled helper.

## A terminal on another Mac

A row of another Mac, selected in the sidebar's remote section, has its session drawn in the same pane by a
libghostty surface of this Mac, fed through the same kind of bridge the own pane uses. The pieces, all
in the app target:

| Piece | File | What it is |
| --- | --- | --- |
| `TerminalPanes` | `Wietty/TerminalPane.swift` | The registry, built by `TerminalStack` on the app's surface host, keyed by section and session (`PaneSessionRef`), for a terminal of this Mac as for one of another. Opens a pane when `TerminalPaneView` shows a session and closes it when it disappears, counted per session; `closeAll` at quit, after which nothing opens. Hears every surface's close request (`closeRequested(surface:)`), and hands a local pane's to the local section's close (`onCloseRow`). Built whenever the real host and the helper exist. |
| `TerminalPane` | `Wietty/TerminalPane.swift` | The owner of one shown session: its surface, its `TerminalBridge`, its grid, the current link, the reconnect policy and its timers. |
| `TerminalPanePolicy` | `Wietty/TerminalPane.swift` | What a pane does differently by its source (below). |
| `RemoteSocketLink` | `Wietty/RemoteSocketLink.swift` | The link: the package's `TerminalStreamConnection` (`WS /attach`, `resize` mode `reflow`) behind `TerminalStreamLink`. Used once, then a new one is made. |
| `ObservedLink` | `Wietty/TerminalPane.swift` | Wraps each link so the owner hears of its snapshot, its `resize` and its end, and holds a snapshot (below). |
| `SizeAnswerFilter` | `Wietty/SizeAnswerFilter.swift` | Takes the answers to the pane's own size queries out of the input before it reaches the other Mac. |
| `RemoteReconnectPolicy` | `Wietty/RemoteReconnectPolicy.swift` | When the next link is made and what the pane shows meanwhile. Pure. |
| `TerminalPaneView`, `TerminalPaneContent` | `Wietty/TerminalPaneView.swift` | The view of a selected row, of this Mac or of another. It reads the row's session from its section's `WorkspaceStore` each time it is drawn and shows a pane keyed by that session, so a row that got another session (a restart, by anyone) gets another pane with nothing told to do so. A row with no session gets the stopped screen and no pane. |
| `RowAddress`, `SectionSource` | `Wietty/PaneSelection.swift` | What a selected terminal is, of this Mac or of another: its section (local, or a connection) and the row's id, never a session. `PaneSessionRef` is only what a pane is keyed by. |
| `SelectionAfterRemoval`, `SelectedRowTrack`, `RowTap` | `Wietty/SelectionAfterRemoval.swift` | Pure. Which row takes the pane when the selected one left its section, what is remembered of the selected row between states (nothing is decided while the section's store is not connected), and whether a tap shows a row before or after `activate`. Fed by `TerminalPaneView` for every row, whose decision is acted on for a row of another Mac, and by `TerminalSelection` for a row of this Mac. |
| `ViewerSurfaceGate` | `Wietty/TerminalPane.swift` | Puts every create of a pane's surface on a main turn queued after every pane surface destroy. |

**It exists only while it is shown.** Showing the session makes the pane, which makes its surface, its
bridge and its first link on the next main turn; hiding it (another row selected) destroys all three. Showing it again makes new ones and attaches again, and the server paints its history and
screen. Each surface has an id of its own, `rv:<connection>:<session>:<n>`, with `n` counting every
creation (`lv:<session>:<n>` for a pane of this Mac's own terminal). The bridge's socket is named from
the same sequence as the own pane's bridges (`TerminalPanes.nextSequence`).

**What differs by source.** One owner serves a terminal of this Mac and one of another; what differs
is `TerminalPanePolicy`, and nothing else:

| | This Mac | Another Mac |
| --- | --- | --- |
| Grid claim | on show | on a user action |
| Clipboard (`OSC 52`) | allowed | denied |
| A lost link | made again for ever, with no bar | the bar, two minutes, then the button |
| A close request of a live surface | closes the row (`onCloseRow`) | nothing |
| The stopped screen of an ended link | held back 250 ms, and nothing while this window acts on the row | at once |
| A refused pane | offers Reconnect, and is made again once by itself after its helper went | the message only |

The view reads three of the fields (`TerminalPaneContent.resolve`, `PaneSessionModel`): the bar
(`showsReconnectBar`), the stopped screen (`holdsBackStoppedScreen`) and the refusal
(`reopensRefused`). `TerminalPane` reads the rest: the claim, the clipboard, how long a lost link is
made again (`retriesForever`) and the close request. Not a difference: every stopped screen draws its
Restart disabled while an action of its section is awaited.

A surface whose helper went away asks to close too. libghostty says so (`process_alive` false, the
helper being the surface's child), and such a request closes no row: it is the pane's helper gone
(`TerminalPane.childExited`), for a pane of either Mac, and whichever of it and the bridge's own report
lands second does nothing. libghostty sends it when the user types the next key into the dead
surface, not when the child exits, so for a helper that never connected that key is what fails the
pane. One with the helper alive is the
`close_surface` binding: it is decided on the main turn after it arrives, so the end of a helper
already on its way lands first and leaves the pane not live, and it closes the row once however often
the binding is pressed. Host side the request reaches `onSurfaceCloseRequested` with that flag, the
one close hook there is, since every surface is a pane's.

**The viewer surface.** `GhosttySurfaceHost.createSurface(id:command:grid:clipboard:)` makes a pane's
surface, with the clipboard closed for a terminal of another Mac. No surface reports titles, bells or
desktop notifications to the app: the server's model does (piece A). Every surface reports a typed key
(`onUserTyped`), which for a pane of another Mac clears the row's bell there (`TypedKeyAttention`,
`docs/notifications.md`), and a close request (`onSurfaceCloseRequested`), which `TerminalPanes` decides
on. A program's title still becomes the surface view's accessibility label, for a terminal of another
Mac too, and reaches nothing else. A bell or a notification of a session on another Mac still reaches
Notification Center, as an event of the control channel that Mac's model reported
(`docs/notifications.md`). A viewer surface runs under a configuration of its own: the app's, with
`clipboard-read = deny` and `clipboard-write = deny` loaded last, so libghostty itself refuses a
program's `OSC 52` read and write. The host reads both keys back from the configuration it built, and
makes no surface with the clipboard closed at all if either is not `deny`; a reload gives those surfaces
a configuration that passed the same check. The one decision the host still takes by surface
(`passesOn(_:clipboard:)`) is that a program's clipboard request on such a surface is never put to the
user. For a write the configuration is the only line: the write callback is not told whether a program
or a copy binding of the user's own asked. What the user does works as in the own pane: select and copy,
paste, drop a file. Everything else is this Mac's: font, theme, padding and the `scrollback-limit` of
this Mac's Ghostty configuration.

**The grid.** The pane's grid is an `OwnPaneGrid` made as a viewer: showing the session claims
nothing. The surface shows its own size until the first `resize`, then the grid in force, imposed as
for the own pane (with a margin, or clipped). The pane claims on a key, a press of a mouse button, a
paste or a drop, as the iPad does, and from then on claims as the own pane does while it owns the grid.

**A snapshot waits for the grid.** The `resize` that comes before a snapshot is imposed on the main
queue, and libghostty resizes the surface's terminal later still, on its IO thread, while the
snapshot would reach the surface through the helper at once. Parsed at the old grid and then resized,
a snapshot is not the other Mac's screen (measured: the cursor and the scrolling region reset, rows
shifted, lines of an alternate screen lost). So `ObservedLink` holds every `snapshot` on the link's
thread until the pane releases it. Only snapshots are held; a `resize` during live output holds
nothing. When the view shows the pane's own size the snapshot passes at once. Otherwise, once the
surface has reported the imposed grid, the pane asks the terminal its size in band: the held callback
writes `CSI 18 t` to the helper as if it were output, and the terminal answers `ESC [ 8 ; rows ; cols t`
in the surface's input. An answer naming the grid releases the snapshot; any other answer asks again
after 10 ms; after 1 second the snapshot passes anyway and the pane logs it. Measured holds are 5 to
50 ms. A close, a replacement of the link and the attempt timeout drop a held snapshot.

The answers never reach the other Mac. `SizeAnswerFilter`, one per pane and shared by its links (the
answer comes back on the helper's stream, whichever link the bridge has by then), removes exactly one
`ESC [ 8 ; rows ; cols t` per query outstanding, and nothing when none is. Every other byte passes
unchanged and in order; with a query out, at most 25 bytes that could start an answer are held until
the next read. One query is out per pane at a time, across links. Queries are numbered and an answer
counts only for the hold that asked it. A query that is never written is withdrawn; one whose write
the bridge skipped, or that the terminal does not answer, is given up 1 second after its hold ended.
Either way the bytes held for it pass first on the next read, and an answer arriving after that
reaches the other Mac as input.

**Reconnecting** (`RemoteReconnectPolicy`). A lost link is made again on the same bridge and the same
surface: at once, then after 0.25 s, doubling to 5 s, for 2 minutes counted from the loss. An attempt
that would start after the 2 minutes is not made, and the pane waits for its button. The doubling and
the 2 minutes start over only after a link stayed live for 10 seconds, so a link that delivers its
snapshot and drops at once cannot reconnect at once forever. An attempt that has delivered no snapshot
15 seconds after it was handed to the bridge counts as lost; for the first link that runs from the
show, so it also covers a helper that stays alive without connecting (one that exits is the pane's
helper gone, once its close request comes; see "A surface whose helper went away" above). Each
attempt reads the connection the store holds at that moment, so an edited host or token is used, and
a removed connection ends the pane. Input typed while no link is live is dropped. A wrong token arrives as a lost connection (the other Mac
refuses the HTTP upgrade and the package cannot see why), so it is retried like one.

**Ends.** The session ending on the other Mac keeps the bridge, the helper and the surface until the
pane is hidden, so libghostty draws no notice of its own. The pane does not show that surface: it
draws the stopped screen with Restart in its place, the one view (`TerminalStoppedView`) the own pane
draws for a terminal that has ended. It has no Restart when no row of the connection's last state
has the selected id, since the other Mac could only answer `not-found`. A session stopped from its sidebar row
(`WorkspaceStore.stop(terminal:)`, the stop button a local row has) ends like any other: the other
Mac keeps the row, so this screen has its Restart. Restart asks the other Mac to restart
the selected row (`WorkspaceStore.restart(terminal:)`), which is awaited: the
connection's section is busy until the answer (`SectionBusy`), the button is drawn disabled, and a
second press is not started. A restart that fails is shown in the window's alert.

**The selection is a row.** A remote selection is a `RowAddress`: the connection and the row's id.
`TerminalPaneView` reads the row's session from the connection's store each time it is drawn
(`TerminalPaneContent.session`) and keys the pane under it by that session. A restart
gives the row a new session id in the next state, so the view of the ended session disappears, which
closes its pane, and one for the replacement appears, which opens a new pane. Nothing follows the
row, and it does not matter who restarted it. A row that has no session gets the stopped screen with
Restart and no pane at all. While the connection is not connected the row is looked up in the last
state the store was sent, and when the store itself was replaced (an edited connection) the pane
stays on the session the row last had.

**A row that left.** `TerminalPaneView` exists exactly as long as its row is the selection, wherever the
sidebar is scrolled to, so it is also where a closed row is noticed. It feeds each state to a
`SelectedRowTrack`, which keeps the last state that had the row. When a state of a connected store
no longer has it, `SelectionAfterRemoval.next` picks the nearest row below it in its workspace that
has a running session (`running` and a session that is not empty), then the nearest above, then the
first such row of the connection, and `PaneRouter.rowGone` selects it. With none, the override is
cleared and the local terminal is back. A row that no state has carried yet is not a row that left.

A helper
that goes away after the end stops the bridge and still keeps the surface. A refusal (the
other Mac refused, runs an older or a newer Wietty, the connection was removed, this Mac could not make
the surface or the bridge, or the helper went away before the session ended) keeps nothing: the bridge
is stopped and the surface destroyed at once. What the pane draws in each state is in
`docs/AsciiScreens/TerminalPaneView.md`.

**A destroy and the next create.** A surface created in the main turn of another's destroy often gets
the freed `ghostty_surface_t` address, and the messages the destroyed surface's IO thread had queued
(a title, a bell, a background, a program's clipboard write) were then handled as the new surface's
own: in the final runs of the step 5 measurement (R8, 50 cycles a run), 2 to 14 crossed titles, and a
viewer's `OSC 52` write reaching an own pane's pasteboard in 2 to 10. `destroySurface` therefore ticks
libghostty's mailbox right after the free, while no surface has that address, and libghostty drops them
(0 in 18 runs, 900 cycles). As a second line, a viewer surface is created no sooner than a main turn
queued after every viewer destroy (`ViewerSurfaceGate`), which on its own also measured 0 in 18 runs.

## Reading a terminal's output

`GhosttyService.readOutput` answers an MCP read of what a terminal has printed, from the terminal's
screen model: `TerminalScreenModel.text(maxLines:)`. It returns the last `maxLines` lines, most recent
last. A line the terminal wrapped comes back as one line, which is how the surface reported its text
and what a reader counting lines means by one. Trailing spaces are removed, and the blank rows below
the last line with text are not lines.

**It does not matter what is displayed.** This is the reason the read moved. The surface only answers
while it is on screen, and in a one window app that is one terminal: every other read, which is nearly
every read an agent makes, used to fall back to a single recorded viewport however many lines were
asked for. The model holds the scrollback for every terminal, displayed or not, running or exited, and
reaches as far into it as the caller asks, up to the lines it keeps (the `scrollback-lines` setting,
10,000 by default). Its one caller asks for little: `get_process_output` clamps the request to 200
lines (`MCPToolRouter.maxOutputLines`). At the default that cap, and not the setting, decides how far
an MCP read reaches. It is not so at every value. A line of a read is a joined line and a line of the
setting is a row, so 200 lines can need many more than 200 rows, and a full history holds fewer rows
than its limit: at the floor, 605 to 1,000 at 120 columns and 409 to 1,000 at 80. A read of 200 lines
that wrap over three or four rows each can therefore come back with fewer than 200 from a terminal
set near the floor, where the same read at the default would not.

The read formats only the rows it needs. It starts from the active screen plus one row per line asked
for, and widens while wrapped lines leave it short, so a small read stays cheap on a deep scrollback.
A window that does not start at the top of the history can start in the middle of a wrapped line; that
first partial entry is dropped and never returned.

**The surface can still be read, by one caller.** `GhosttySurfaceHost.readText` wraps
`ghostty_surface_read_text` and is not part of `PaneSurfaceHosting`. It exists for the coexistence
check, which has to ask the surface itself what it drew in order to compare it with the model. Two
facts about it are worth keeping. The coordinate mode decides the span, not the point tag:
`GHOSTTY_POINT_COORD_EXACT` addresses a row, while `TOP_LEFT` and `BOTTOM_RIGHT` mean "the extreme of
this space", so a `GHOSTTY_POINT_SCREEN` selection between those two is the whole screen with its
scrollback, and `EXACT` clamps to the grid and cannot address history at all. And the two reads cost
very differently: measured on a 50,000 line scrollback, the viewport read is 0.14 ms and the whole
screen read 29 ms plus 5 ms to decode, which is why a read of exactly the grid's own height takes the
cheap path (`GhosttySurfaceHost.readsScrollback(maxLines:gridRows:)`, with a test at the boundary).

## Spawning the shell

`RawPTY.spawn` uses `forkpty`, and that is not a style choice. Four findings sit behind that file, and
every one of them fails silently, which is what makes them expensive to rediscover.

**`posix_spawn` cannot give a child a controlling terminal.** `POSIX_SPAWN_SETSID` makes the child a
session leader, but acquiring the ctty needs `ioctl(TIOCSCTTY)` and there is no spawn file action for
an ioctl. The failure is silent and does not look like a spawn bug: the shell reports `tty = ??` and
`tpgid = 0`, cannot open `/dev/tty`, and has `monitor` off, so `^C` reaches nothing. The foreground
command keeps running while the session echoes keystrokes and executes none of them, which reads as a
hang. `forkpty` does the `setsid` and the `TIOCSCTTY` itself. A managed process is started the same
way, through the one `PTYFork` that `RawPTY` uses too: `forkpty`, a session of its own and the pty
as its controlling terminal. That is what ends it with a server that is killed (see "Limitations"): the
master closes with the server and the kernel hangs the session up, which a child with no controlling
terminal (zsh included) is not. The server is a session leader with no controlling terminal, and
such a process acquires a terminal it opens without `O_NOCTTY`, which would make the first managed
process's pty the server's controlling terminal and every managed process a background group of it
(a program that sets raw mode on its input could then be stopped with SIGTTOU or SIGTTIN).
`forkpty` opens the slave in the child, so the parent acquires no terminal of its own. The session
and the group are in place when a launch returns: `PTYFork.spawn` waits, by the clock and for 100 ms
at most, until the child leads its session, because a caller may signal the group at once and reads
ESRCH as gone.

**`killpg` fails with ESRCH until the child's `setsid` lands.** `forkpty` performs it inside the
child, so between the parent returning from the fork and the child reaching that call the child is
still in Wietty's own process group and `killpg(pid, ...)` signals nobody. Before `PTYFork.spawn`
waited, a `terminate()` issued straight after `spawn` missed 5 times out of 5 with no delay and 0
times out of 5 with a 300 ms delay, leaving a live login shell with no terminal, which is the shape
of `GhosttyService.open`'s two failure paths. `PTYFork.spawn` now waits, by the clock and for 100 ms
at most, until the child leads its session, so the window is closed before `spawn` returns.
`RawPTY.hangUp` still signals the group and the pid, for a child slower than that bound, the second
being harmless otherwise (the child has no descendants yet in that window, and later it is a second
`SIGHUP` to a process already being hung up). The hang up as a whole is skipped once the child has
been collected, because signalling a reaped pid aims at whatever the kernel handed that number to
next, and on this substrate that is the common case rather than an edge: `GhosttyService.reap`
terminates a terminal precisely because its child just exited.

**A child inherits the parent's signal mask and dispositions across both fork and exec.** So the child
resets every disposition to `SIG_DFL` and clears the mask before the exec, using only
async-signal-safe calls. This is measured, not defensive: the `xcodebuild test` host blocks `SIGHUP`,
`SIGINT` and `SIGQUIT`, and a shell inheriting that mask can be neither interrupted nor hung up, which
made `terminate()` a no-op under the test host. In production it would leak whatever signal state the
process that launched Wietty happened to leave behind into the user's shell. A managed process,
test or check (`PTYProcessLauncher`) gets the same, since it is started through the same `PTYFork`,
and git and the other probes run through Foundation's `Process`, whose child starts with default
dispositions and an empty mask by itself (`InheritedSignalTests` checks all three). Without that, a
stop's `SIGINT` and `SIGTERM` would reach nothing that inherited them ignored, and the stop would
wait out its grace.

**A child inherits every descriptor that is not `FD_CLOEXEC`, and almost none in Wietty are.** So the
child closes every descriptor from 3 up to `getdtablesize()`, read before the fork, and keeps only the
pty on 0, 1 and 2. Before that, a shell started with `[0, 1, 2]` plus the app's listening sockets, its
viewers' connections and its open files, and so did everything the shell ran (issue 85). That matters
most for the local stream socket, which serves terminals with no token: a child holding its listener
could accept a viewer's connection, and one holding an accepted connection could read a terminal. The
new sockets do set `FD_CLOEXEC`, but Darwin has no `SOCK_CLOEXEC`, so a fork on another thread between
the `socket` (or `accept`) and the `fcntl` would still hand the descriptor over; closing in the child
makes that window irrelevant. On Darwin `getdtablesize()` is the soft `RLIMIT_NOFILE` clamped to
`kern.maxfilesperproc`, and no descriptor can be numbered above it. The loop costs about 10 ms at the
61440 a developer machine allows and about 1.2 ms at the 8192 the app raises its limit to at launch
(see "The sockets, and what they cost"). It is deliberately not capped lower, since a cap would leak
whatever is numbered above it.

The other spawn sites get the same answer by other means. `PTYProcessLauncher` (managed processes,
tests and checks) goes through `PTYFork`, whose child closes the same descriptors, so it keeps only
the pty on 0, 1 and 2. `ProcessCommandRunner` (the git probes) uses Foundation's
`Process`, which already closes everything above 2. `InheritedDescriptorTests` holds all three to it
with a listening socket and a file open and not `FD_CLOEXEC`. The one spawn Wietty does not control is
libghostty starting the `wietty-pty` helper: what the surface library passes on is its own choice, and
it passes on everything. So the helper, Wietty's own binary, closes every descriptor from 3 up to
`getdtablesize()` as its first act, before it opens its socket, and then uses no descriptor but its
standard streams and that socket. It starts nothing. `WiettyPtyHelperTests` spawns it holding the
write end of a pipe and shows the reader sees the end of the pipe while the helper still runs.

**`proc_name` refuses a `MAXCOMLEN + 1` buffer.** It copies all 32 bytes of `proc_bsdinfo.pbi_name`,
so it needs `2 * MAXCOMLEN` plus a terminator; handed less it returns 0 with `ENOMEM` and no name for
any process on any machine, which reports every terminal's foreground job as unknown and silently
freezes every agent's status in the sidebar.

**The child is told what this terminal is, not what launched it.** `TERM` names what may be drawn
(above, and `RawPTY.terminalType`, which reads `BundledTerminfo`), `TERM_PROGRAM` and
`TERM_PROGRAM_VERSION` name who is drawing it: `Wietty` and the bundle's version. All three are set
unconditionally, because the child's environment starts as Wietty's own and every one of them would
otherwise carry an answer about a different terminal. Both `TERM` and `TERM_PROGRAM` decide whether an
agent announces itself, and recognition is by an exact value. A program reads `TERM_PROGRAM` to learn
what its host is (iTerm2 answers `iTerm.app`, Ghostty.app `ghostty`, Apple's Terminal
`Apple_Terminal`). Some tools read `TERM` instead: Claude Code treats `TERM` of `xterm-ghostty` as a
Ghostty terminal and only then emits a desktop notification (`OSC 777`), answering a host it does not
recognise with a bare bell. That is why the bundled `xterm-ghostty` terminfo matters past rendering
(`BundledTerminfo`, `docs/notifications.md`): under the `xterm-256color` fallback the agent sees an
unknown terminal, emits no notification, and the user gets no 🔔 and no banner. An app launched from
the Finder inherits no value at all, so setting all three is the ordinary case rather than the
exception. `COLORTERM` is set to `truecolor` for the same reason `TERM` is `xterm-ghostty`: libghostty
draws 24 bit colour, and a program that reads `COLORTERM` rather than the terminfo capability to decide
whether to emit truecolor would otherwise fall back to 256.

Everything the child needs is built before the fork, because between fork and exec only
async-signal-safe calls are legal: the child inherits one thread but every lock the parent held, so
touching the Swift runtime there can deadlock. That is why argv and the environment are already C
arrays and why the child block calls nothing but `signal`, `sigprocmask`, `close`, `chdir`, `execve`
and `_exit`.

`nil` from `foregroundJobName()` is an answer callers must respect rather than read as "no job".
`ProjectStore.activate` types `claude` into a Claude row whose agent it believes is idle, so a failed
query read as an absence submits that text into a live agent as a prompt. `jobEvents()` contributes
nothing for a terminal it could not query, and `FocusResult.jobKnown` encodes the same rule.

## What a Claude row is

A shell with `claude` typed into it, never a shell replaced by `claude`, and the
difference is two separate faults.

`RawPTY.spawn` runs a command as `zsh -l -c <command>`, which is a login shell but
not an interactive one, so it reads `.zprofile` and never `.zshrc`. A normal setup
puts its `PATH` additions in `.zshrc` (`~/.local/bin`, a version manager, a
language toolchain), so the command ran with a different `PATH` than the terminal
the user opens themselves. `claude` was not found, the child exited 127 within
milliseconds, and the terminal ended before it had shown anything but a launch
failure. Nothing in that pointed at a `PATH`.

The second fault outlives the first. A command that exits takes its pty with it,
so the row became a dead surface: no prompt, nothing to type into, and no way to
recover it in place. A shell outlives its command, so a Claude row whose agent
exits falls back to a prompt and can be used or restarted.

`ProjectStore.openSessionThrowing` therefore opens every row with no command and
types the command in afterwards. That is also what `ProjectStore.activate` already
did to revive a stopped agent, so both paths now mean the same thing by "a Claude
row". Typing ahead is safe: the pty's line discipline buffers the bytes until the
shell reaches its first read, exactly as typing into a slow terminal does.

## The sockets, and what they cost

Two kinds of Unix socket carry a terminal to its pane:

- **The server's socket**, one for the settings directory: `LocalStreamServer` listens at
  `stream.sock` in it, or at its fallback `wty-d<hash>.sock` in the per user temp directory when that
  path is too long (`LocalSocketPaths.fixed(in:)`, see "One server per settings directory" above), and
  speaks the stream's framing (`docs/remote-access.md`, "The local socket"). `GhosttyStack` binds and
  starts it when the server starts, whether or not remote access is on, and stops it when the server
  stops. Every pane's link connects to it, of every window on the same settings directory.
- **Each bridge's socket**, one per pane, in the per user temp directory: `TerminalBridge` listens at
  `wty-<pid>-<n>.sock` (`LocalSocketPaths.bridge(_:)`, with a sequence number per process) and accepts
  one client, the
  surface's helper, with raw bytes and no framing. A second client is closed.

A third socket sits beside the server's and carries no terminal: `LocalControlServer` listens at
`control.sock` in the settings directory, or at its fallback `wty-d<hash>-ctl.sock`, for the control
channel, the workspace list and the terminal actions, in the same framing with JSON frames only. `CoreServers` starts it when the server starts,
whether or not remote access is on, and stops it when the server stops. It is bound privately and checks every
peer as the stream's server does, and each of its connections costs
the server one descriptor and one thread. A write to a client that reads nothing for 5 seconds ends
that client's connection, and never holds the main actor, which only queues what it writes.

The app's own window is a client of that socket. Its Local section is drawn from a
`WorkspaceStore` on `LocalControlLink` (`WorkspaceStore.local`), started by `ContentView` once
`ServerRuntime.start` has found the server or launched it (`whenControlIsUp`), and the terminal actions that
have a method go over it: open terminal, open Claude, activate, restart, stop, close, the refresh
of git state, and every action on a process, a test or a check (the `job.*` methods) with the
log the pane shows (`log.subscribe`). Their failures come back as a `ControlError` and are shown in the window's alert.
A failure nobody waits for (a save that failed after an action succeeded) is raised as one of the server's notices (`ProjectStore.notices`). The link reads on a thread
of its own, so the server's 5 second rule never meets a main actor that is busy. The store has no
probe: a link that closes (the server stopped, `ENOENT` or `ECONNREFUSED` on the connect, or a
refusal at the server's cap of 256 connections) makes the section say that it is unreachable, and
another link is asked for every second (`LocalWorkspaces.retryDelay`). The store stays
`unreachable` through every retry until a handshake completes, and never flips to `connecting`
while it waits. A request is given the 15
seconds a store of another Mac gives. `git.refresh` does not come near that: `ControlDispatcher`
starts the refresh and answers at once, and what the refresh finds arrives as state. Requests of
one connection are answered one at a time, so an awaited refresh would have held every terminal
action behind it. One pass runs at a time for all clients: a `git.refresh` that arrives while
one runs starts none beside it, and one further pass follows when it ends.

The control channel shows nothing in the pane of the Mac that serves, so the window selects for
itself what its own actions mean, by the rules a section of another Mac has and through the same
function (`SectionActions.selecting`): a tap selects the row (at once when it has a running
session, and when `activate` has answered otherwise), an open selects the row its answer names, and
a restart needs nothing. Whatever is selected after an answer is selected only when the pane still
shows what it showed when the action was started. The terminal byte path is not part of any of
this: the pane's surface is fed by `LocalStreamServer` as before.

**A local selection is a row.** `TerminalSelection` holds the id of the selected row of this Mac,
and the pane's selection is then a `RowAddress` with the local section as its source
(`PaneSelection.row`), the same shape a row of another Mac has. The session the pane shows is
derived: it is the session that row has in the local store's state, read again for every state, by
the pane's view itself (`TerminalPaneInputs`), with the session it last had when no state has it.
`TerminalSelection.current` derives the same session. The core is not told it: which terminal a
window shows is the window's own business. So a restart or
a revival of the selected row, from this window, from another client of the channel or from MCP, is
followed with nothing asked and nothing kept, and what covers the terminal (Settings, a log, a row
of another Mac) stays where it is. The selection follows the store by observation and not from a
view, because the pane's view is not drawn while something covers the terminal. Only a row the local
store's state has can be selected.

The pane's view reads the row's session from the store where it is drawn
(`TerminalPaneContent.session`, the rule a row of another Mac has), so it is on a restarted row's
new session in the draw the state causes. A selected row never draws the "No terminal selected"
placeholder. A selected row with a session that has not exited is the terminal
(`TerminalPaneContent.resolve`), shown by `TerminalPaneView`; a row with no session draws nothing
while an action of this window on it is awaited (`SectionBusy.actingOn`). When the pane's link ends
(the server's `ended`: the session went), the pane draws the stopped screen, held back for 250 ms
(`HeldBackModel`) and not at all while this window's action on the row is awaited: a restart or a
close is settled by a state long before that, and a restart that could not open its replacement is
left with a Restart to press. A row no state has gets that screen without the button. A refused link
or a failed pane draws its reason with Reconnect, which makes the pane again
(`TerminalPanes.reopen`); a helper that went away is made again once by itself, since the session
still runs. An awaited action on another row changes nothing of this. While any action of the local
section is awaited, a stopped screen's Restart is drawn disabled, as on a row of another Mac, and a
stopped screen held back during this window's action on the row starts its 250 ms when the action
ends. The pane's link ending gives the held back screen, and the local store's state (the row's empty
job name, `TerminalPaneInputs.ended`) gives the stopped screen; see "An exited shell leaves a
notice on its surface" under "Limitations".
`docs/AsciiScreens/ContentView.md` has the table.

A row of this Mac is the selection that is covered, never a cover: `PaneRouter.show(_:local:)` is
the one way in for a row, and sends a row of another Mac to the override and a row of this Mac to
`TerminalSelection`. A row put in the pane that way takes away what covers the terminal, also when
it was the selected row already (`TerminalSelection.onSelected`). A selection that only follows
does not.

**When the selected row leaves** (closed, by anyone), `TerminalSelection` picks what takes its
place by the rule a section of another Mac has (`SelectedRowTrack`, `SelectionAfterRemoval`): the
nearest row below it in its workspace that has a running session, then the nearest above, then the
first such row of the section, then nothing. While the local store is not connected nothing is
decided, and the pane keeps the session the row last had.

**A request from the core** is MCP's alone: `StoreEvent.showTerminal`, which the store raises
once the row has the session, and which the control channel sends the local store as
`show_terminal`, naming the row, after the state that holds it. The window reads it from the
local store's events (`ControlEventRouter`) and puts the row in the pane through
`PaneRouter.show(_:local:)`, at once, since the row is there (`docs/mcp.md`). The service asks
for nothing, also when everything is torn down as the server stops.

A bell's target is the same address (`BellTarget.row`), for a row of this Mac and of another, so a
tapped notification selects what it names. What a notification carries on disk kept its two forms.

The same channel is served to other devices on `RemoteServer`'s `WS /control?protocol=1`
(`ControlWebSocket`), while remote access is on. Both transports are handed the one
`ControlStateSource` and the one `ControlDispatcher` that `CoreServers` makes, so they differ
only in what carries the messages. The protocol, both transports and their limits are in
`docs/remote-access.md`, "The control channel".

**`sockaddr_un.sun_path` is 104 bytes including the terminator**, and the per user temp directory
spends roughly half of it. The names are short for that reason. A path that does not fit, or is not
absolute, fails loudly rather than binding a truncated one, which would leave a client connecting to
a socket nobody listens on; the check covers the temporary bind path below as well, which is the
longer of the two. The settings directory's two fixed names move to the temp directory together when
either does not fit, and only when the fallback does not fit either are both paths empty. A server
socket that cannot be made or bound is a startup error (see "Failing to start").

**Both are bound privately** (`PrivateSocket.listen`). The mode of a socket file comes from the
process wide umask at `bind`, and `fchmod` does not reach a socket's file on macOS. So the socket is
bound inside a fresh directory of mode 0700 next to its path (`mkdtemp`, named `.wty-` and six
characters), set to mode 0600 there, listened on, and only then renamed onto its public name, which
also replaces a stale file atomically. Nobody else can reach the file while its mode is wider,
because nobody else can enter the directory, and from the moment it has its public name a connect
finds a listener. An owner unlinks its socket only if the file at the path is still the one it bound.
The server also checks every peer: one that is not this user (`getpeereid`) is closed before a byte
is read. The bridge has no such check; it relies on the mode and accepts one client.

**No child inherits them.** The listener, every accepted socket and the link's socket are set
`FD_CLOEXEC` straight after they are made, and since Darwin has no `SOCK_CLOEXEC` the children Wietty
spawns close everything above 2 themselves (see "Spawning the shell"), so they inherit nothing. The
one exception is `wietty-pty`: libghostty spawns it (through `login` and the shell) and closes
nothing on the way, so it arrives holding every descriptor of the app that is not close on exec, the
pty masters of other terminals among them. Its first act, before it opens its socket, is to close
every descriptor from 3 up to `getdtablesize()`. That matters because the
server serves terminals with no token: a child holding its listener could accept a pane's connection,
and one holding a connection could read a terminal.

**The sweep at launch.** Because the names carry the owner's pid, `LocalSocketPaths.sweep`, which
`CoreRuntime` runs as it is made (in the temp directory, and in the settings directory when it names
its own sockets), removes exactly the `wty-` sockets whose process is gone (`kill(pid,
0)` fails with `ESRCH`), and never those of a window or another server running alongside. The server's and the
control channel's sockets of older builds had such names; the fixed names and their `wty-d`
fallbacks carry no pid and are never swept, and a stale one is replaced by the next bind instead. A
window makes no core and so sweeps nothing. It removes only a
socket whose name is exactly one of the three forms (the server's, a bridge's, the control
channel's), and follows no symbolic link. It also removes a
`.wty-` bind directory a crash left behind, when it is older than an hour and holds nothing but at
most its socket, and the `ipx-` sockets of older builds, which carry no pid and are swept by age (one
hour, `LocalSocketPaths.staleAge`). At quit `TerminalQuitTeardown` closes every pane, which stops
every bridge, so a clean quit leaves no bridge socket to sweep. A window that crashed leaves its
bridge sockets, and the sweep of the next server removes them, since their owner's pid is gone;
because a server now runs for a long time, across many windows, those stay in the temp directory
until the next server starts. A server that stops (`CoreRuntime.stop`)
stops the control channel's server, ends every managed process, test and check, closes every
terminal and stops the stream's server, so a clean stop leaves nothing either.

**Each live local terminal a pane shows costs four descriptors**, two in each process: in the server
its pty's master and its end of the pane's link, in the app the link's socket and the socket its
bridge accepted from the helper, plus what libghostty's surface holds. The bridge's listener is
closed as soon as the helper has connected, since it accepts only one
(its file stays until the bridge stops). An app launched from the Finder gets a soft limit of 256 open
descriptors, which a few dozen terminals would reach, so the app raises the soft `RLIMIT_NOFILE` at
launch (`DescriptorLimit.raise`, called by the server in `CoreRuntime.init` right after the lock is
taken, and by the window first thing in `WiettyApp.init`, for its panes) to 8192, or to the hard limit or
`kern.maxfilesperproc` when either is lower, falling back to lower values when the system refuses
one, and logs the limit before and after. A limit already above 8192 is left alone. A spawned child
closes every inherited descriptor up to that limit (`RawPTY.spawn`), which costs about 1.2 ms at 8192.
Out of descriptors, the server and the bridge stop accepting for 100 ms rather than spin, and a
client waits in the backlog meanwhile.

**The server serves at most 1024 connections at once** (`LocalStreamServer.maxConnections`). A pane
holds one while it shows its terminal and lets it go when it is hidden, so the connections are the
panes on screen, and the limit is set far above what a person opens. One more is answered `error`
with code `busy` once its
first frame has arrived, and closed; its link ends as refused and is not made again (the pane shows
the refusal with a Reconnect button), and its terminal is read all the same, since it is read from its
open (see "The read from open"), so remote viewers still have it.
Each accepted socket gets a send buffer of 256 KiB, so the hub's control messages fit without
waiting for a pane that is momentarily not reading.

**Writing to a vanished peer raises `SIGPIPE`, whose default disposition kills the process.** Measured
as exit status 141 on a one byte write, and the peer vanishing is routine rather than exotic, since the
helper is a child of the surface and goes away whenever a terminal is closed. Darwin has no
`MSG_NOSIGNAL` and an accepted socket does not inherit the option from its listener, so the bridge,
the server and the link set `SO_NOSIGPIPE` on every socket they write; the write then fails with
`EPIPE`, which the writer already reads as the peer being gone. The helper cannot use the same option,
because its other write target is its own stdout rather than a socket, so it ignores `SIGPIPE`
process wide instead.

Descriptor lifetime is the other hazard on this path, and it is not a theoretical one: descriptors are
recycled, so closing one out from under an in-flight syscall does not fail, it writes a screenful of
terminal output into whatever the process opened next. `RawPTY` therefore closes a watched
descriptor only in its `DispatchSource` cancel handler, and reference counts the uses that can overlap
a cancel so the last one out performs a deferred close; `TerminalBridge`, `LocalSocketLink` and
`LocalStreamServer` close a socket only on the one thread that reads it, and everything else only shuts
it down. The rules are written out around `RawPTY.withMaster` and at the top of each of those types;
read them before touching any.

## Failing to start, and reporting it

`GhosttyStack` always constructs. One thing of the core can be missing (the local stream socket
cannot be made or bound), and it is reported through `setupError` rather than thrown, so the server
starts and can explain itself, through the `settings` part, instead of failing at every call site.
The reason is passed into the
stack rather than patched on afterwards (`startupFailure`, from `CoreRuntime`), so one error both
reaches `setupError` and is thrown by every terminal action through `UnavailableTerminalService`.

libghostty that would not initialise and a bundled helper that is absent are the window's, and no
longer reach the core: `TerminalStack.setupError` says the same sentence it always has, the window
has no panes, and the core's service is the real one. When both are wrong, libghostty is reported
first, because it is the more fundamental failure and a build with that problem usually has the
helper problem too.

`TerminalStack` is handed a way to read the server's failure (`coreSetupError`, in the app the local
store's `settings.server.setupError`, since the server is a process of its own) and reports the
first of the three: libghostty, then the helper, then the server's socket, since without a helper no
surface would reach the socket anyway. The server's is read each time, because it arrives over the
control channel after the window has connected. `ContentView` surfaces the window's own sentence on
launch rather than waiting for the first click, and the server's once its `settings` arrive
(an `onChange`, when no failure of the window's own comes first), and `TerminalPaneView` shows the
one sentence in place of a terminal.

A server that did not come up (`ServerRuntime.failure`: it could not be launched, it exited with a
status other than 75, or its control socket did not answer within 5 seconds) is said once the wait
is over, after the launch's sentence, as "Could not start the server.", joined by a blank line to a
sentence still shown (`WindowNotice.serverFailed`). Why it failed is the server's own: it logs the
reason to the unified log (subsystem `eu.kloosterman.wietty`, category `server`) and writes it as
one line on standard error, which the launch sends to `/dev/null`. The window logs a launch that
failed there too.

A stack that failed to build still answers the hub's session census, with an empty set rather than
leaving the hook nil. The distinction matters: `.unknown` means the query failed and must not end a
viewer, while an empty answer here is not a failed query but the truth. Without it an attach upgrades
a socket that then stays silent forever.

## Limitations, each with its cause

- **Terminals do not survive their server.** The PTYs are the server process's children. Quitting
  the window leaves them running. A server that stops (`server.stop`, SIGTERM or SIGINT) closes every
  terminal (`CoreRuntime.stop`, `GhosttyStack.shutDown`) and ends every managed process, and one
  killed takes some of them with it: the kernel hangs up each terminal's shell and what runs in its
  foreground, and a managed process's shell and what runs in its foreground. A program that ignores
  SIGHUP survives, and so does a job put in the background (`sleep 300 &`) or started with `nohup`,
  because the shell the hangup kills forwards nothing. The window's quit closes its panes on
  `NSApplication.willTerminateNotification`, synchronously, since an object still alive at exit gets
  no `deinit` and every bridge's socket file would otherwise sit in the temp directory until a
  server's sweep found its owner gone (`TerminalQuitTeardown`).
- **A viewer's snapshot does not carry the screen beneath an alternate screen.** A viewer that
  attaches while a full screen program runs gets that program's screen with no history, and a fresh
  snapshot when the program leaves it. Causes above, under "Serving the stream" and "The server's own
  terminal". This Mac's own pane, a local viewer, gets no such second snapshot: a pane shown while a
  full screen program runs, or after a lost local link, keeps that program's screen with no history
  once the program leaves it. See "The link and the bridge" and "What it does not bound" under "The
  server's own terminal".
- **A pane's history is the server's when it is shown and after a lost local link**, at most
  `scrollback-lines` rows, whatever a surface kept before. See "The link and the bridge".
- **The palette is left out of the paint frame, on purpose.** A viewer draws indexed colours with its
  own theme, for the paint as for the stream, so the same terminal can look different on the Mac, in the
  browser and on the iPad. What the model could send is its own table (the profile's palette, with a
  program's `OSC 4` changes), which is neither the viewer's theme nor always the surface's, so
  sending it would be a third set of colours rather than the right one. A program that changes the
  palette itself with `OSC 4` reaches a viewer attached at the time, through the stream, and not one
  that attaches later.
- **An escape sequence cut exactly at the moment a viewer attaches shows its second half as text.**
  The model has consumed the first half, so the snapshot cannot hold it, and the new viewer's stream
  starts in the middle of the sequence. It takes an attach landing between the two reads that cut a
  sequence, it affects only the viewer that attached, and the next redraw corrects it. A character
  split the same way is protected: the hub puts its first bytes behind the snapshot. An escape
  sequence is not.
- **A column change reflows the whole scrollback under the model's lock**, so the output of the
  terminal being resized waits behind it, on each claim of a window drag once its scrollback is full.
  The resize runs on the hub's delivery queue, so the queued viewers of every terminal wait for it
  too. The cost grows with the `scrollback-lines` setting. See "The server's own terminal".
- **A viewer that claims as fast as it may still costs every terminal one reflow per 50 ms.** The
  hub holds each viewer to one claim per 50 ms (issue 93, solved, see "Sizing"), so a burst costs at
  most two reflows, but every viewer has its own 50 ms: several viewers claiming at once, or one
  claiming steadily at that pace on a full scrollback, still hold the delivery queue for a reflow each
  time.
- **A pane that stops reading holds back its terminal** (decision P1). Output is written to the pane
  on the pty's read queue with a blocking write, so a surface that does not read stops the child at
  a full pty, and the terminal's other local viewers with it. The same holds at attach: the snapshot
  is written on the attaching connection's thread (decision Q2), and the terminal's output, for its
  other local viewers and its queued viewers alike, waits for it: for as long as the snapshot takes
  for a pane that reads slowly but steadily, and until 5 seconds after it last read for a pane that
  has stopped, which the server then drops; the pane then reconnects with a backoff. A control
  message written to an idle pane that has stopped (a `resize`, a claim's answer, the ending) still
  parks the hub's delivery queue, and with it every queued viewer of every terminal, for up to 5
  seconds per stopped pane; that takes a pane whose socket buffer of 256 KiB is already full on a
  terminal producing nothing. See "Serving the stream".
- **A terminal that ends while a local viewer is being attached loses one chunk.** The chunk of
  output (at most one read of the pty) that was waiting for that attach reaches no viewer: the ending
  was queued behind everything already accepted, which did not include it, and the chunk is accepted
  only after the viewer is gone. What is still unread in the kernel is lost in the same situation
  with or without the attach.
- **A pane whose last claim was not carried out before its link was lost shows the server's grid
  until a key or a click.** The claim may have been held by the hub, in flight, or made while the
  link was down and lost with the next link too. See "After a lost link".
- **`OSC 52` from a program in a terminal no pane shows is lost.** No surface exists to take it (step
  2b, section 7 of its design); a shown pane of this Mac's terminal takes it as before. It could
  become an event of the control channel.
- **Two profile keys are read from the files, and not everything in them is understood.** For
  `cursor-color` an X11 colour name (`red`), `cell-foreground` and `cell-background` are not read, a
  theme only a Ghostty.app install carries (this app ships none) or one that cannot be found is
  ignored, and `config-file` includes are not followed. The key is then unset and `OSC 12 ; ?` is
  answered with nothing, where the surface would have answered.
- **One profile is shared by every model.** A font size change on one surface, or a surface on a
  display of another scale, moves the cell size in the size reports (`CSI 14 t`, `CSI 16 t`, mode
  2048) of all terminals.
- **Until a pane of this Mac has reported its metrics, the size reports may give zero cell pixels.**
  The cell size is known only from a surface's own metrics (`GhosttySurfaceHost.cellPixels`, set
  when a pane's
  surface with the clipboard open reports them), and a surface exists only while a pane shows a
  terminal. libghostty gives no cell size without a surface: it comes from the font grid the surface
  builds for its display's scale. A window sends its profile as soon as it connects, so from then
  until one of its panes is shown, a program (also one started by MCP's `spawn_agent`) that asks
  `CSI 16 t` is answered `CSI 6 ; 0 ; 0 t`, and `CSI 14 t` with a 0 by 0 text area. With no window
  attached the server answers with the cell size the last window sent (`terminal-profile.json`), and
  with zero on a first launch. `CSI 18 t`, which needs no pixels, is answered right throughout.
- **What a viewer types that has an answer's bytes is dropped** (see "Viewers are silent"). A paste
  without bracketed paste whose bytes are exactly an answer, and a key encoded as one (rxvt's
  `CSI 2 $` for Shift+Insert followed by a typed `y`, which none of this app's viewers send), never
  reach the program.
- **A cursor report at row 1, columns 2 to 16, reaches the program twice**: `CSI 1 ; 2..16 R` is
  also F3 with a modifier, so a viewer's answer of that shape passes the filter.
- **An answer split right after its `ESC` reaches the program as text**: the lone `ESC` at the end
  of a read goes on as the Escape key, and the rest is not an answer on its own. So does an answer
  whose next read arrives more than 50 ms after the read before it: the hold limit counts from the
  last read that left the sequence incomplete, and each such read starts it again.
- **Alt with `[`, `]` or Shift+P is held** when it ends a read: `ESC [`, `ESC ]` and `ESC P` start
  answers, so they wait for the viewer's next read, or 50 ms with no read. Keys typed within that
  time are scanned behind them, so if they complete an answer (Alt+`[` then `0n`, a device status
  report; Alt+Shift+P then a typed `1$r0m` and the Escape that ends a DCS reply) all of it is
  dropped. That is the Alt collision: a key encoded as `ESC` plus a character is, for the filter,
  the start of an answer until the next read shows otherwise.
- **Escape followed by `[` can be held too.** The pane's link coalesces input into frames of up to
  64 KiB, so the Escape key and a `[` typed right after it can reach the hub in one read as `ESC [`.
  That is held as above: delayed, and dropped only if the keys behind it complete an answer.
- **XTGETTCAP for a capability the model does not know gets no answer.** The model sends nothing
  for it, and a viewer's `DCS 0 + r` is dropped like every other XTGETTCAP reply. A program that
  waits for a reply to an unknown capability waits for its own timeout.
- **The model's `TN` can differ from a surface's `term`.** The model answers `TN` with the `TERM` the
  pty gave the child (`RawPTY.terminalType`), which is `xterm-256color` in a build without the
  bundled terminfo entry, while a surface answers from its configuration's `term`. In an ordinary
  build both are `xterm-ghostty`.
- **A theme's light and dark halves are not told apart.** For `light:X,dark:Y` the profile reads
  the light theme, whatever the runtime appearance is, so a dark appearance with a theme whose
  light half has other colours gives a cursor colour the surface does not show. A theme written as
  `dark:Y` alone is not understood and is ignored (the cursor colour is then unset).
- **A user's `GHOSTTY_RESOURCES_DIR` is not followed.** libghostty may find themes in a resources
  directory the user exports, which the reader does not look in (it reads `$XDG_CONFIG_HOME/ghostty/themes`
  and `~/.config/ghostty/themes`), so a theme only found there is ignored and `OSC 12 ; ?` is
  answered with nothing.
- **A colour query answers in `16-bit` form only.** A user's `osc-color-report-format` of `8-bit`
  or `none` is not followed by the model, which has no option for it, so a program reading the
  colours gets the longer form.
- **ENQ's answer is not filtered.** With `enquiry-response` set, the model answers `ENQ` and so does
  this Mac's pane's surface. The answer is arbitrary text the filter cannot tell from typing, so the
  program reads it twice while a pane of this Mac shows the terminal (only then does it have a
  surface here).
- **A paste whose end marker never comes turns the filter off for that viewer** until a
  `CSI 201 ~` arrives in its input, since everything after `CSI 200 ~` passes untouched.
- **The model follows a switch to 132 columns by itself** (issue 92). After `ESC [ ? 40 h` a program's
  `ESC [ ? 3 h` or `ESC [ ? 3 l` changes the model's column count while the pty and the surface keep
  theirs. The model keeps that width until a claim for another grid resizes it, since a claim for the
  grid already in force resizes nothing, and a viewer attaching meanwhile is told the model's grid.
- **A terminal that is never shown runs at the last claimed grid, or 120 by 34** if no viewer ever
  claimed one, until some viewer claims a grid, because a pane claims only once its surface is on
  display, and no surface exists for a terminal no pane shows.
- **A click claims the grid.** A press of any mouse button in the pane counts as using it, so a click
  that only starts a selection, or opens the context menu, takes the grid from another viewer.
- **The imposed size is measured at scale 1 and at a simulated scale 2 only.** No real scale 2
  display was available, so how AppKit aligns a frame to device pixels there, and the layer's
  contents scale on such a screen, are unchecked.
- **A changed padding does not reach a surface that is already open.** libghostty keeps an existing
  surface's padding through a reload, so its reports disprove the new value and its metrics keep the
  padding it really uses. See "Metrics and an imposed size".
- **The scrollback limit is read when a terminal opens.** A terminal that is already open keeps the
  history limit it started with after `scrollback-lines` changes, so a change reaches terminals opened
  afterwards. Grapheme clustering follows a reload (the profile is applied to every open model), but
  only the mode's default and what a full reset restores change, so a program that set mode 2027
  itself keeps its choice.
- **The stream carries whatever `RawPTY.terminalType` resolved**, which is `xterm-ghostty` in the
  ordinary case: the app compiles that terminfo entry into its own bundle and points the child at it
  with `TERMINFO_DIRS` (`BundledTerminfo`, and "Spawning the shell" above), so no other terminal has to
  be installed for the truthful name to be usable. It falls back to `xterm-256color` only when a build
  did not produce the bundled entry. Either way a remote client may receive sequences it does not
  implement, because the bytes are the child's own; see `docs/remote-access.md`.
- **A terminal on another Mac has no clickable links and no audible bell** in its pane. The host handles
  no link action, for local panes either (whether libghostty opens a URL by itself when the host leaves
  that action unhandled is not verified), and its bell reaches Notification Center through the control
  channel.
- **A terminal on another Mac keeps only the history this Mac's `scrollback-limit` allows** in its
  pane, whatever the other Mac holds (about 46,000 to 48,000 of 100,000 log lines with the default).
  The other Mac's `scrollback-lines` setting bounds what is sent, and neither setting follows the
  other. With both at their defaults the 10,000 lines sent fit.
- **A wrong token for a connection shows as a lost connection**, retried, rather than as a refusal: the
  other Mac refuses the HTTP upgrade before any frame, and the package cannot read the status.
- **A pane that owns the grid passes a snapshot taken at another grid at once.** It shows its own size,
  so there is no imposed grid to wait for; it then claims its grid, and the server's reflow follows.
- **A size answer later than its 1 second reaches the other Mac as input.** See "A terminal on another
  Mac".
- **A live link that goes silent shows no bar** until a send fails or TCP gives up: the other Mac asleep,
  or its Wi-Fi gone without a close, looks like a quiet terminal. Nothing watches a live link; the 15
  second timeout covers only an attempt that has not delivered its snapshot.
- **A helper that stays alive but never connects reads as "Connection lost. Reconnecting…"**, although
  the fault is on this Mac: the pane sees no snapshot within 15 seconds and counts the link as lost, as
  for any other attempt. A helper that exits before it connects is the same until the user types into
  the pane: libghostty sends its close request for the exited child with that next key, and the request
  fails the pane with `TerminalPane.helperGoneText` (a pane of this Mac is then made again once). Without
  a key it reads as a lost connection, like any other attempt that delivers no snapshot.
- **A snapshot that takes longer than 15 seconds to arrive times out every attempt**, a long history
  over a slow link for example, so such a pane never goes live.
- **A grid the surface cannot take holds every snapshot for the full second.** Beyond the view's texture
  bound the surface never reports the imposed grid, so the terminal is never asked and each snapshot
  passes only at the 1 second bound, at the grid the surface has.
- **A claim made while no real link is current is dropped.** From a link's end until the next attempt
  resets the pane's count, and while a timed out link is retired, the pane's claims are never sent, not
  even once a link is back.
- **An exited shell leaves a notice on its surface.** libghostty draws "Process exited. Press any key to
  close the terminal." and its close request only arrives with that next key. The pane never shows it:
  once the session has ended, `TerminalPaneView` draws a stopped screen with Restart instead of a
  pane (`TerminalPaneContent.stopped`, issue #70). A pane of this Mac knows the session ended from
  the local store's `workspaces` part, whose row then has the empty job name (`TerminalRow.ended`,
  read by `TerminalPaneInputs.ended`), not from the core: `exited` on the wire is also true for an
  agent back at its shell. `GhosttyService.reap` ends the stream before the core records the end,
  so the pane's link ends a few milliseconds before that state arrives, and a terminal that ends by
  itself can show an empty pane for that moment (the held back stopped screen) before its stopped
  screen. This is a known difference from reading the core directly, accepted. Wietty does not set
  `ghostty_surface_config_s.wait_after_command`, so this is `ghostty_surface_config_new`'s default
  rather than a choice made here. It costs nothing: the row's own state comes from the pty's read
  noticing the child's exit, through `GhosttyService.reap`, which is the one path that knows whether
  the shell exited.
  `GHOSTTY_ACTION_SHOW_CHILD_EXITED` is deliberately left unhandled for the same reason, and answered
  false so libghostty knows nothing was shown. On this substrate the surface's command is the helper,
  which ends because the terminal ended rather than the other way round, and the action also fires
  when the app tears a terminal down itself, so it says nothing about whether the shell exited.
- **A pane's surface is kept after the child exits** while the pane shows the terminal, under the
  stopped screen, and is destroyed when the pane is hidden, as every pane's surface is. The terminal's
  screen model is kept past both, which is what keeps that last screen and its scrollback readable
  through `readOutput` and the MCP server; `close`, `discard` and `closeAll` are the only things that
  free it, which is to say: closing the row, reopening it, or stopping the server. See "What happens to a terminal
  that stopped".
- **Dropping files onto the pane inserts their paths.** `GhosttySurfaceView` registers for `.fileURL`
  drags, so a file dragged from Finder inserts its path at the cursor, shell quoted, several files
  separated by a single space and with no trailing newline, which is how a path is handed to a CLI
  running in the terminal. Each path is single quoted with embedded single quotes escaped, so spaces,
  quotes and newlines in a filename cannot run as shell input. The text goes through `sendText`
  (`ghostty_surface_text`), the same plain path dictation and a Services item use, not the paste
  binding: one line with no newline needs no bracketed paste and would only raise the unsafe paste
  alert. This Mac's panes only, its own terminals and those of another Mac. The browser client and the
  iPad have the same gap and are served elsewhere.

Consciously deferred, so do not read the above as a complete feature list and do not promise these:
mouse shape (`GHOSTTY_ACTION_MOUSE_SHAPE` is unhandled, so a full screen program that asks for an
arrow gets an I-beam), mouse pressure and captured mouse mode, a general Command
`performKeyEquivalent` passthrough (only control plus return and control plus slash are intercepted,
because this window is a workspace manager first and its menu items are not the terminal's to
swallow), telling left and right modifiers apart, reclaiming the allocation behind a paste request the
user cancelled (the C API has no cancel entry point), and `acceptsFirstMouse`.

## The dependency

`GhosttyKit` comes from `Lakr233/libghostty-spm`, **pinned exactly**, by the revision of its `1.3.2`
tag (`revision: 8176663…` in `project.yml`, never a range), because the libghostty embedding API is
explicitly unstable. The pin names the revision and not the version because upstream moved that tag
once, to a commit with the same tree under a rewritten history, and SwiftPM refuses a tag whose commit
changed. `GhosttySurfaceHost.swift` is the
only file in Wietty that imports it, and nothing above its protocols (`PaneSurfaceHosting`,
`GhosttyConfiguring`) may, so a breaking release lands in one file and every test in this substrate
runs against `FakeSurfaceHost` with no framework and no Metal device.

Three things about that package are worth knowing before changing anything here:

- **It is a patched fork, not upstream.** Upstream Ghostty publishes no SPM product. The wrapper builds
  from a pinned upstream commit (`Ghostty.ref`) and applies its own patch set, which among other things
  patches `src/renderer/Metal.zig` and strips the inspector and custom shaders. It pins an upstream
  commit rather than an upstream release, so the version numbers on the pin are the wrapper's own and
  are not Ghostty's.
- **A host-managed IO backend exists in that package and is deliberately unused.**
  `GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED`, with its `receive_buffer` and `receive_resize` callbacks,
  would remove the helper and the socket entirely. It comes from the wrapper's own
  `Patches/ghostty/0002-host-managed-io-modern.patch`, which creates `src/termio/HostManaged.zig`, so
  it is not in the upstream commit this pin builds from. Whether some later upstream release carries an
  equivalent is a separate question and worth re-checking when the pin moves; what is established is
  that this backend, in this pin, is the fork's. Building the byte path on it would tie the substrate
  to a single fork's out-of-tree patch, so `createSurface` leaves the backend at the default `exec` and
  the byte path depends on upstream API surface alone. Expect to find that backend and wonder why it is
  unused; this is why.
- **It is not behind a build configuration, on purpose.** libghostty is the only terminal Wietty has,
  so every build needs it. Gating it cannot make the shipped app smaller, it can only produce a second
  product that silently lacks the terminal, and it would stop the default build from compiling the one
  adapter onto an unstable pinned C API, which is the last thing that should be allowed to drift
  uncompiled. The cost is real and is accepted: a 52 MB release asset, about 127 MB unpacked in
  `SourcePackages`, and a 39 MB static macOS slice.

**When a Ghostty release breaks the build**, the change belongs in `GhosttySurfaceHost.swift` and the
pin in `project.yml` moves as one commit. Check the header of the version you are moving to for the
facts this substrate rests on before assuming they still hold: that a surface is created with an
`NSView` and cannot exist without one, that there is no title setter, and that the `exec` backend
offers no byte feed. What the surface can be asked about its own screen no longer matters to the app,
which reads the screen model instead; only the coexistence check still calls
`ghostty_surface_read_text`. `GhosttySurfaceHost.libraryVersion()` logs the linked library's own version at
startup; because the pin is exact, a mismatch between that and `project.yml` means a stale resolved
package rather than a version range.

A first resolve of this package can park indefinitely on a keychain prompt, with near zero CPU and an
empty artifacts directory. It is not the "cannot lock ref" failure and clearing caches does not help.
`CLAUDE.md` carries the workaround under "A first build can hang on package resolution".

## The server process

`wietty-server` (`wietty-server/main.swift`) is everything `WiettyCore` does as a process of its
own (issue #84, phase 5): a few lines of `main` that make a `CoreRuntime`, set its `onServerStop`,
start it and keep the main run loop. It is a `tool` target in `project.yml`, signed as `wietty-pty`
is and copied by the same kind of `copy` block into `Contents/MacOS` of the app bundle, beside the
helper. It imports `WiettyCore` and system modules only (`Foundation`, `Dispatch`, `os`), no SwiftUI and
no AppKit. It finds the framework, and the package's
`WiettyShared` framework the core links, through its run path `@executable_path/../Frameworks`, the
bundle's `Frameworks` directory, so it runs only from inside the app bundle. The app finds it or
launches it, and leaves it running when the window goes.

**How the window finds it** (`ServerRuntime.start`, in the window's launch `task`). It probes the
control socket with a real connect, closed at once (`ServerRuntime.connects`): a server that holds
the lock but does not listen yet is not up, and neither is a socket file a dead server left, which
refuses the connect (the launched server binds over it). When something answers, nothing is
launched. Otherwise it launches the server (`ServerLauncher`) and probes every 50 ms, at most 100
times (5 s), until it answers. A child that exits 75 lost the race for the lock to a server another
window launched at the same moment, and the wait goes on, for that one answers. When 10 more
probes (500 ms) find nobody after such an exit, the holder of the lock went without listening (most
often a server still on its way out, which holds the lock until its process exits, as after Restart
Server), and the server is launched again, within the same 100 probes (`ServerRuntime.relaunchAfter`),
so at most ten launches in all. A child that exits with any other status ends the wait at once. A server that did not come up (it could not be
launched, it exited, or 5 s passed) is the window's own sentence, "Could not start the server."
(`ServerRuntime.failure`, shown in the window's alert once the wait is over), and the local section
says it is unreachable. The local section's store is started when the wait is over, either way.

**How it is launched** (`ServerLauncher`): `posix_spawn` of the bundle's auxiliary executable
(`Bundle.main.url(forAuxiliaryExecutable: "wietty-server")`; none is
`ServerLaunchError.missingExecutable`) with the app's environment unchanged, which is what makes
window and server name the same settings directory (`WIETTY_CONFIG_DIR`) and the same `TMPDIR`, and
so the same two sockets, and what every terminal of the server starts from. The child gets a session
of its own (`POSIX_SPAWN_SETSID`), so it has no controlling terminal and is in neither the app's
process group nor its session; no descriptor of the app (`POSIX_SPAWN_CLOEXEC_DEFAULT`), with
`/dev/null` on its standard streams; every signal at its default action and an empty signal mask
(`POSIX_SPAWN_SETSIGDEF`, `POSIX_SPAWN_SETSIGMASK`), since an ignored signal and the mask are
inherited across `exec`; and `/` as its working directory. The server keeps the environment of the
window that launched it for as long as it runs: a first launch from a shell or from Xcode gives that
shell's environment to every terminal opened later, also from a window started from the Finder.
Stopping the server and starting Wietty again resets it. A child that exits while the app runs is
reaped (a dispatch source on its exit, then `waitpid`), so it leaves no zombie, and its status is
handed back on the main actor.

**What quitting does.** Quitting Wietty closes the window and nothing else. The window closes its
panes (`TerminalQuitTeardown`), and the server keeps serving after it: its terminals and managed
processes keep running, the MCP endpoint keeps answering, and with remote access on the LAN server
keeps listening, with no window open and no Dock icon. The next window finds all of it again.

To stop the server, choose "Quit and Stop Server" (⌥⌘Q) in the app menu, just above "Quit
Wietty" (`QuitAndStopCommand`). It sends `server.stop` on the local store, waits at most two
seconds in all (the request's answer and the control socket going), then quits the app the ordinary
way, so the panes close as at any quit (`ServerControl.stopAndQuit`). With no server to stop it is a
plain quit, and so it is when the request gets no answer in that time or the server still answers
after it. A server that did not answer then keeps running, and keeps the directory's lock, after
the app has quit: stop that one by hand (below). The stop ends every terminal, managed process, test and check of the server.
The control socket goes first, then each job's process group is sent SIGTERM, and SIGKILL when it
is still there after 800 ms (`ProcessShutdown`); the server waits for them at most one second in all
(`CoreRuntime.jobShutdownBound`), so a job that ignores SIGTERM does not outlive it, and nothing it
ran is restarted. A daemon whose start command has exited has no process of the server's to end,
and its service keeps running. While a stop
or a restart runs the item is disabled and a second one does nothing (`ServerRuntime.isControlling`),
and so it is while the window still waits for the server it found or launched at its start, so the
app never quits leaving a server that comes up after it with no window.
A server that
refuses ("This server cannot be stopped by request.") is said in the window's alert, and the app
stays. Plain ⌘Q stays what it was: the window closes and the server keeps serving. Without a
window, stop it by hand: `pkill -x wietty-server` sends SIGTERM (the server ends every managed process, test and check, closes every terminal,
removes both sockets and exits 0), or quit the `wietty-server` process in Activity Monitor. `pkill`
stops the server of every settings directory on the Mac, so with a build running beside an installed
Wietty (`WIETTY_CONFIG_DIR`) pick the one process in Activity Monitor or by its pid instead. A client
can also send `server.stop` on the local control socket.

A window whose server went while it was open (`ServerControl.lost`, when the local store drops
from connected) waits 250 ms, because a stopping server closes its connections a moment before it
removes its socket file, then connects to the control socket. A socket file that refuses a connect
is a server that died: the window launches one, once, and says "The server stopped unexpectedly and
was started again. Its terminals ended."; a second death within 60 seconds is not launched ("The
server stopped unexpectedly again and was not started."). A server that was stopped (no socket
file, as after another window's Quit and Stop Server) is not launched either: the local section
says "The server was stopped." and offers Start Server. A launch that brought none up leaves the
offer ("The server is not running."). After a launch the window waits up to 3 seconds for its
store to connect, and a server gone again by then is offered, not launched again. That wait is
part of the control: after a launch for a death or by Start Server, Quit and Stop Server and the
Start Server button stay disabled until the store connects, 3 seconds at most.
Restart Server for a server of another build that leaves no new server up offers Start Server as
well ("The server is not running."), since a store that never connects fires no drop. Start Server
says the sentence of a second death too, "The server stopped unexpectedly again and was not
started.", when the server it launched is gone again before the store connected to it, and does
nothing in a test host. It is offered only under its own line, never under the incompatible one.

While no window is open nothing becomes a notification: a bell, an OSC 9 or OSC 777 notification
and a program status reach the user only through a window, which reads them as events
(`ControlEventRouter`, `docs/notifications.md`). What the server's terminals and agents ring after
⌘Q posts nothing, and the next window shows only the row's attention marker (🔔) and its status.

**A server of another build.** The window compares the build the server names in its `settings`
part (`server.build`) with its own (`BuildIdentity.current`) once the local store is connected.
A server from another build, most often an older one still running after an update, is asked
about in the window's alert, "The server is from another build of Wietty.", followed by
"Restarting it closes 1 terminal." or "Restarting it closes N terminals." when it has open
terminals (rows with a session that has not ended), with two buttons. Keep, marked as the default and the
cancel action, leaves it running and is remembered for that build until the app quits, in memory
only. Restart Server stops it through `server.stop`, waits at most five seconds in all for it to go
(`ServerControl.restartStopLimit`), then finds or launches this app's own server and starts the local store on it (`ServerControl.restart`);
the store is unreachable for that moment and keeps the old rows, and once the new server's
state arrives, a selected row it no longer lists is replaced as any row that left is
(`TerminalSelection`). A refusal, an old server that does not go, or a new one that does not come up is
said in the alert ("Could not start the server." when the server gave no words), and nothing is
tried again. Nothing is asked for a server that names no build, nor when either identity is not
known (`BuildIdentity.isKnown`, which fails for a build that could not find its own images), since
two such identities say nothing of the code behind them (`ServerMismatch.asks`). Like Quit and Stop
Server, a restart ends every managed process, test and check as well as every terminal, though the
sentence counts terminals only. An old server whose app bundle was moved or deleted since it
started, or that ran from a translocated copy, keeps serving, but every terminal it opens afterwards
is given a terminfo directory that no longer exists (`BundledTerminfo.directory` is resolved once,
from the bundle the server was launched from), so ncurses programs fail there; a bundle replaced in
place at the same path is fine. The alert comes as soon as the window connects, and Keep is what
leaves a server in that state. Two apps of different builds on one settings directory each ask
about the other's server, and nothing settles that for them: each restart is a press of its own, so
it never loops by itself.

**A test host launches nothing.** The app is the host of `WiettyTests`, and under a test host
`ServerRuntime.start` neither probes nor launches, so the test host's window shows an unreachable
local section and no alert. A test that needs a core makes a `CoreRuntime` in the test process
(`TestCore`), with sockets and files of its own.

**One server per settings directory.** Its directory is `SettingsDirectory.url`: the one
`WIETTY_CONFIG_DIR` names, else `~/.config/wietty`. Before it makes anything else it takes the
directory's lock (`ServerLock`), an exclusive `flock` on `server.lock`, which the kernel drops when
the process ends, however it ends. It then listens on two fixed sockets in the directory:
`control.sock` (the control channel, `LocalControlServer`) and `stream.sock` (the terminal stream,
`LocalStreamServer`). When either path is too long for a socket address, both move to the temporary
directory as `wty-d<hash>-ctl.sock` and `wty-d<hash>.sock`, the hash taken from the directory's path
(`LocalSocketPaths.fixed(in:)`), so whoever connects names the same two paths from the same
directory and the same `TMPDIR`. A directory moved by `WIETTY_CONFIG_DIR` shares nothing with the
Wietty installed beside it: no `UserDefaults` are read, no old settings are migrated and no remote
access token is taken over, so its `remote-token` is its own (see `docs/settings-storage.md`).

Its terminals are its own, not a client's: a client that disconnects leaves them running, and the
next client is sent the same rows with the same sessions.

**How it ends**, by its exit status (`ServerExit`):

| Status | When |
| --- | --- |
| 0 | Stopped by request: `server.stop` on the control channel (a local session only), answered first and acted on 100 ms later, or SIGTERM or SIGINT. It stops the control channel, ends every managed process, test and check, closes every terminal and stops the stream server, which unlinks both sockets. |
| 1 | The core could not be made (the lock file could not be opened or locked), or its control socket could not be bound once it started. In the second case it stops the core first, so it neither holds the lock unreachable nor leaves the stream socket behind. The reason is logged (below) and written as one line on standard error. |
| 75 | Another server holds the directory's lock (`EX_TEMPFAIL`). It has written, bound and printed nothing, and the first server is not disturbed. |

Every signal it handles (SIGTERM, SIGINT, SIGHUP, SIGPIPE) is caught by a handler that does nothing,
never ignored: an ignored disposition is inherited across `exec` by every child, while a caught one
is reset to the default there. A dispatch source still sees a caught SIGTERM or SIGINT, a caught
SIGPIPE still turns a write into `EPIPE`, and SIGHUP and SIGPIPE do nothing more. A SIGKILL ends
the terminals with the process (their ptys close, so each shell and its foreground job are sent
SIGHUP) and leaves both socket files behind. A managed process is hung up the same way, since its
pty is its controlling terminal as a shell's is (`PTYFork`). What stays is a program that ignores
SIGHUP and a job put in the background or started with `nohup`, since the shell, killed by the
hangup, forwards nothing; that is why `stop()` still ends every managed process itself. Nothing has
to clean the sockets up: the lock went with the process, and the next server binds a new socket onto
each path, which replaces the old one. A server that starts and stops writes nothing to standard
output or standard error. It logs to the unified log as the core does, subsystem
`eu.kloosterman.wietty`, category `server`: the settings directory it serves at the start, the
cause of a stop by request or signal, and the reason it could not start, each in the clear (none names a secret). That is where the reason of a
server the app launched is found, since the app gives it `/dev/null` for its standard streams.

**Its run loop** is the main run loop (`RunLoop.main.run()`). The core runs on the main actor, which
is the main dispatch queue, and schedules its timers and file descriptor sources on dispatch queues
of its own, so `dispatchMain()` would serve all of today's core as well. The run loop serves the
main queue too, and also anything scheduled on the run loop itself, which `dispatchMain()` never
runs, so a `Timer` added to the core later fires in the server as it does in the app. Should the run
loop ever return for want of a source, `dispatchMain()` follows it and keeps the main queue served.

`ServerProcessTests` launches the real executable of the test host's bundle on a settings directory
of the test's own under the temporary directory, with an environment of four variables only (`HOME`,
a home of the test's own, `PATH`, `TMPDIR` and `WIETTY_CONFIG_DIR`). With the test host's XCTest
variables the server would take itself for a test host and use, and empty, the sandbox the suite
runs in. It checks that the build the server reports (`server.build`) is known and equals the test
process's own, that a terminal outlives its client, that a second server exits 75 and leaves the
first answering, that `server.stop` and SIGTERM each exit 0 and remove both sockets, that the
server leaves the test host's sandbox alone, though both have the same temporary directory, that a
stopped managed process (`sleep 30`) ends at once rather than after its grace, that SIGHUP and
SIGPIPE leave it serving, and that a control socket that cannot be bound (a directory with a file
in it at `control.sock`) and a lock that cannot be made (a directory of mode 0500) each exit 1 with
one line on standard error. Its terminal test types a command through each of two clients, the
second after the first has gone, and sees both commands' marks made. Through
the app's own `ServerLauncher`, with that environment injected, it checks that the server comes up,
outlives the launcher, has a session of its own and no controlling terminal, and that two launches
at once on one directory end with one server and one child that exited 75. Every server a test
starts is ended before the test ends, if need be by a SIGKILL of the pid it spawned.
`ServerLauncherTests` checks what a child is started with (the default action for a signal the launching
thread ignores and blocks, SIGUSR2 in the test, an empty mask, `/`, `/dev/null`, no inherited
descriptor) with a small
Perl program, and that a child is reaped and its status reported. `ServerRuntimeTests` covers the
probe, the wait, the launch again after a held lock and the sentence with fakes. `ServerControlTests`
covers the stop (a request never answered included), the restart, Quit and Stop Server and the
guard against two at once with the package's store on a fake link, a fake launcher and a scripted
probe, the terminate call injected, and `ServerProcessTests.aRestartThroughTheWindowEndsOnANewServer` runs
a restart on real processes: a server with an open terminal stopped through `server.stop`, a new one
launched through the app's launcher on the same directory, and the same store connected to it. That
is the ordinary path; a new child losing the lock to an old server still on its way out is covered by
the fakes only, since staging a real server that is slow to exit would take sleeps.

## Where the terminal lives

The terminal is split over the two targets along the stream. `WiettyCore`, a framework target that
imports neither SwiftUI nor AppKit, holds everything a terminal is without a window: the pty, the
relay, the screen model, the stream hub, the local stream server, the socket names and the private
bind, the descriptor limit, the arithmetic of an imposed size (`SurfaceMetrics`), the service and the
stack. The app holds the pane's side of the stream: `GhosttySurfaceHost`, the one type that touches
libghostty and an `NSView`, the panes that make every surface and its bridge (`TerminalPanes`,
`TerminalBridge`, `LocalSocketLink`), the pane's grid (`PaneGrid`, `OwnPaneGrid`) and the padding the
host reads (`GhosttyPadding`). The core holds no surface host at all. The pane's bytes reach the core's terminal only through the stream. The
split is not for reuse. It is so the compiler refuses an import of the UI on the side that is a
separate process, `wietty-server` (phase 5 of issue #84), whose executable links `WiettyCore` and
no window.

Two seams follow from it and are worth knowing before changing this code.

**The surface protocols are the app's.** The core makes no surface and holds no host, so nothing of
libghostty reaches it: what a model needs of the ghostty configuration (the colours, grapheme
clustering, whether notifications are reported) the app sends over the local control channel as
`terminal.set_profile`, read by the host and sent again after every reload. A pane makes and shows its surface through
`PaneSurfaceHosting`, and Settings and the stack read the configuration through `GhosttyConfiguring`.
`GhosttySurfaceHost` conforms to both.

**The service does not decide what the pane shows.** It used to: `focus` answered
whether a session was alive and selected it while answering, so an MCP tool call or a
tap on an iPad moved the Mac's pane as a side effect. `focus` is `probe` now and only
answers. `TerminalService.open` asks nobody to show anything either: it names a session,
and a client is told to show a row. Showing a terminal is a request the store raises:
`ProjectStore.openSessionThrowing`, `openAgentThrowing`, `activateThrowing` and `restart(sessionId:)` take `show`,
true by default, and with it raise `StoreEvent.showTerminal` once the row holds its new
session, never before. `ProjectStore.focus` raises it for a session that is asked for. MCP
is the only caller left that uses those defaults: `select_process` goes through `focus`, and
`spawn_process` and `restart_process` use the default of the open and of the restart.
`ControlDispatcher`, which carries out the control channel's methods, passes false, because
its client shows the terminal in its own pane and must not move anybody else's; the window's
own actions, Add Agent included, are requests of the channel. Nothing is requested when
everything is torn down as the server stops. The control channel sends the request to the local socket
as `show_terminal`, and the window reads it from its store's events (`ControlEventRouter`).

**The core does not choose after a close.** The service used to ask for another terminal
to be shown when the one on screen was closed, and picked whichever its dictionary
listed first. It asks for nothing now. The row leaves the state, and each client picks
the row that takes its place in its own pane (`SelectionAfterRemoval`). For the same
reason nothing is kept for a restart or a revival of the terminal on screen: the kept
place (`TerminalService.keepPlace(of:)` and the `replacing` parameter of `open`) is
gone, because the window selects a row and follows the session the row has, so there is
no session to keep a place for.

`TerminalSelection`, owned by `WiettyApp` and wired by `TerminalSelectionWiring`, holds the selected
row. It no longer turns a request into a row: on `show_terminal` the router selects the row by its id
(above, "A request from the core"). `HoldTimer` stays for the local pane's held back stopped screen only
(`TerminalPaneView`). The service is no longer told which session is displayed:
`displayedSessionChanged` and `GhosttyService.displayedSession` are gone, since nothing acted on
them, and nothing that can be read depends on what is on screen, a terminal's screen being held by
its model.
