# LAN remote access

Wietty instances can reach each other, and be reached from a browser, over
the local network. There are two related but separate pieces:

- **Served side.** Every instance can opt in to serving a browser based
  terminal (xterm.js) and a JSON/WebSocket control API on the LAN. This is
  what the rest of this document calls the remote server.
- **Controlling side.** A Wietty instance can also register other
  instances as "remote connections" in Settings. Each remote connection shows
  up as its own section in the sidebar, alongside the local one, with live
  workspace state and the same workspace cards used locally. This is the
  native macOS to macOS control path; it is built into Wietty itself, not
  a separate app.

Both are opt in and off by default, and both are scoped to a trusted local
network. The iPadOS client ([wietty-ios](https://github.com/kloostermanw/wietty-ios))
speaks the same protocol, version 2 of the terminal stream included, and shares the
controlling side with this app through the
[wietty-shared](https://github.com/kloostermanw/wietty-shared) package. On the control
channel it is a client like this app's window for a section of another Mac: it manages
workspaces and groups, acts on terminals, processes, tests and checks, reads the
events, and lowers a row's attention. What it leaves out is its own choice, not the
protocol's (it has no Edit workspace page, for one). Any client reachable outside the
LAN remains future work.

## Served side: browser based remote terminal

From a second laptop, an iPad, or an iPhone on the same wifi you can open a
token protected page, see an instance's terminal sessions, attach to one, and
get a live, colored, interactive terminal. The screen streams in real time and
the keys you type reach the session.

### How to use it

1. Open the settings panel (the gear in the bar above the pane, or ⌘,) and turn on
   "Enable LAN remote terminal" in the "Remote access (experimental)" section.
2. A reachable URL and a QR code appear. The URL looks like
   `http://192.168.1.20:7434/?token=<token>`.
3. On another device on the same wifi, open the URL or scan the QR code.
4. The page lists this instance's workspaces and their terminal sessions. Tap
   one to attach.
5. Type in the terminal. Keys, including Ctrl+C, arrows, and tab completion,
   reach the session. Colors and screen updates render live.
6. Turn the toggle off to stop the server. Open pages can no longer connect.

The LAN server runs in Wietty's server process (`wietty-server`), not in the window. With
remote access on it keeps listening after Wietty is quit with ⌘Q, so that quit does not turn it
off: turning remote access off in Settings does, and so does stopping the server, with "Quit and
Stop Server" (⌥⌘Q) in the app menu or by hand (see "What quitting does" in `docs/terminal.md`).

If the server cannot start (for example the remote port is already in use),
the Settings section shows the error instead of a URL, so you can pick a free
port.

### Architecture

Terminals and Claude sessions are pseudo-terminals Wietty spawned itself and
libghostty renders; see `docs/terminal.md`. The workspace list and the terminal
actions travel over the control channel, `WS /control?protocol=1` (see "The control
channel"). A terminal's bytes travel over `WS /attach`, which speaks version 2 of
the terminal stream protocol, described below, and a client that does not ask for
it is told to update. A session id on the wire is whatever the serving Mac calls a
terminal, and is opaque to every client. Every route the server has is listed under
"The server's routes".

The path from the browser back to the terminal, in order:

- **Browser (xterm.js).** `remote_index.html` bundles xterm.js. It fetches
  `GET /api/sessions` for the session list, then opens `WS /attach` with
  `protocol=2&resize=repaint` and `binaryType = "arraybuffer"`. Each message is
  applied in arrival order with nothing asynchronous in between, so the `resize`
  reaches the terminal before the `snapshot` is written. Binary frames are written
  without their type byte, unknown messages are ignored, `ended` and `error` stop
  the page without reconnecting (`error` shows its message in red), and input goes
  out as binary `data` frames of at most 64 KiB of payload. The page sends no
  `resize` and has no fit addon: the terminal stays at the grid the server says.
  Its terminal is made with a `scrollback` of 100,000 lines, the ceiling of the
  serving Mac's `scrollback-lines` setting, so the page keeps whatever history a
  snapshot brings; the page cannot know the setting, and xterm.js's default of
  1,000 lines would keep only the last thousand. `ScrollbackControlTests` reads
  the served page for that option; a real browser's behaviour was not observed.
  The limit is the page's own, so output that arrives after the attach also
  accumulates to 100,000 lines whatever the Mac's setting is. xterm.js keeps 12
  bytes per cell, so a tab left open on a busy terminal can grow to about 150 MB
  at 120 columns (estimated from the library's line storage, not measured),
  where the default of 1,000 lines stopped near 1.5 MB.
- **`RemoteServer.swift`.** A Hummingbird HTTP plus WebSocket server bound to
  `0.0.0.0` on the remote port (7434 by default), separate from the loopback
  MCP server. It serves the web client, the token gated session listing, the
  token gated per session socket and the control channel (`ControlWebSocket`, see
  "The control channel").
- **`ScreenStreaming`.** The protocol `RemoteServer` and `LocalStreamServer`
  are built against. It declares only `attach`, `attachLocal`, `detach`, `send`,
  `resync`, `claim` and `stop`, so neither server knows what is behind it, which
  is what lets a test back them with a fake. It speaks `StreamMessage` from
  `wietty-shared`, which each server frames with `StreamCodec`.
- **`AttachedViewer` and `ViewerQueue`.** Between the hub and one socket: the
  viewer's bounded queue, its registration with the streamer, and the rate
  limited resync that answers an overflow. See "The terminal stream (protocol
  version 2)" below.
- **`PaneStreamHub.swift`.** The one producer. A session id on the wire is a `gt:`
  id the server minted. `TerminalRelay` writes every chunk of the child's own output
  into the hub, which coalesces on an 8 ms timer (a shell echoing a typed line
  emits one notification per character) and fans it out to every viewer of that
  session: the browser and the iPad consume the same bytes, so a rendering fault in
  either is fixed once. The serving Mac's own pane is among them too, as a local
  viewer that `LocalStreamServer` attaches with `PaneStreamHub.attachLocal` (see
  "The local socket" below). The bytes are delivered exactly as they were read,
  with nothing decoded or held back; a multibyte character straddling two flushes arrives in
  two messages and the viewer's terminal joins it. A write into a quiet session
  that has a viewer is delivered at once rather than on the next tick. A viewer that attaches is
  sent the grid and a snapshot first, from the terminal's screen model: the
  history and the screen behind a full reset, because a session sitting idle
  emits no output and would otherwise show a blank screen. The hub also feeds
  that model, in the same step that accepts a chunk for delivery, which is what
  lets the snapshot and the stream after it meet at exactly one byte.
  When a terminal's child exits, every viewer of it receives an end signal and the
  client shows the session has ended. A viewer arriving after that already happened
  gets the same end signal on attach, because the session is checked against a live
  census first. That case is reachable from any client's sidebar: a terminal row
  outlives its terminal so it can be restarted, and a row that was configured but
  never opened carries no session id at all. Only a confirmed absence ends the
  viewer; a census that merely failed leaves the attach alone, because one
  transient error must not end a viewer whose terminal is fine.

Only the server resizes a terminal, and it does so when a viewer claims a grid
(see "A viewer's `resize`" below): the most recent claim of any viewer, the
serving Mac's own pane included, decides the grid for every viewer. Managed
process PTYs remain outside this path; only terminal sessions are served.

### The producer

The producer is `TerminalRelay`, which starts the read on the pty Wietty spawned
and hands every chunk to `PaneStreamHub.write`; the relay only reads. **The bytes
on the wire are the child's own**, so a rendering fault is fixed once for the
browser, the iPad, the pane of another Mac showing this session, and the serving
Mac's own pane, which is a client of the same stream on the local socket. The pty
is read from the terminal's open, whether or not any pane shows it
(`docs/terminal.md`, "The read from open"), and a viewer that attaches later is sent
what came before in its snapshot.
Remote keystrokes take the same path the pane's take, into the pty master, so
both orders are the pty's: the hub hands them to the pty's writer on the thread
they arrived on, without the main actor. Four things are worth knowing on the
client side:

- **`TERM` is `xterm-ghostty` in the ordinary case, and `xterm-256color` only
  on a build that did not produce the bundled terminfo entry**
  (`RawPTY.terminalType`, which reads `BundledTerminfo`). The app compiles
  that entry into its own bundle and points the child at it with
  `TERMINFO_DIRS`, so Ghostty.app does not have to be installed on the serving
  Mac, and nothing is looked up with `infocmp`. See terminal.md, "Spawning the
  shell". Because the served bytes are the child's own, a program
  drawing for `xterm-ghostty` can emit sequences a client does not implement:
  xterm.js in the browser page, SwiftTerm in the iPadOS client and libghostty
  in the pane of another Mac each render what they support and ignore the
  rest. Nothing translates between them.
- **The snapshot on attach is coloured and exact.** A `resize` with the grid,
  then a `snapshot`: a full reset (`ESC c`) and the screen model's history and
  screen, every cell with its colours and attributes, the modes a program has
  set, the scrolling region, the tab stops, and the cursor where the terminal
  has it. It does not carry the palette, or the screen underneath an alternate
  screen; a viewer that attached on the alternate screen is sent a fresh
  snapshot when the program leaves it. A client keeps its own theme for indexed
  colours.
- **The snapshot is taken at the instant of attach and the stream continues
  from that byte.** The server takes what it has buffered, takes the snapshot,
  and registers the viewer as one step that no output can interleave with, so
  a viewer attaching while a build log scrolls sees no line twice and misses
  none. A multibyte character cut by that instant arrives whole. An escape
  sequence cut by it does not, and shows as stray characters until the next
  redraw. A viewer that has lost its place can be given the same join again
  (`resync`). See `docs/terminal.md` for the mechanism.
- **The end signal has one source.** The terminal is a PTY in this process, so
  `GhosttyService` reports its end and `PaneStreamHub.endViewers(ofSession:)`
  delivers the `ended` message. Both ways a terminal ends reach it: the child
  exiting, and the row being closed.

A grid that moves after a viewer attached reaches it through one entry point. The
grid moves only by a viewer's claim (`PaneStreamHub.claim(connectionId:cols:rows:)`),
and the serving Mac's own pane is one such viewer: the surface's own grid report
resizes nothing. Every viewer receives a fresh `resize`; one that attached asking
for repaints also receives a `repaint` of the reflowed screen, and one that
reflows by itself nothing more. The attach route asks for what the query says
(`resize=repaint` or `resize=reflow`), and for repaints when it says neither; the
local socket takes the `hello`'s `resize`, and `reflow` when it names none, and
the Mac's own pane asks for `reflow`. A claim that did not move the grid is
answered to its claimant alone. Until the first claim the grid is the one the
terminal was spawned with, 120 by 34.

### The terminal stream (protocol version 2)

This is the reference for `WS /attach` in all three repositories. The messages and
their codec are defined once, in `wietty-shared` (`StreamMessage`, `StreamCodec`,
`StreamProtocol`); the route is `RemoteServer`, and `TerminalStreamConnection` in
the package is the client the Mac and the iPad use. The protocol version is the
integer 2 (`StreamProtocol.version`).

**Connecting.** The version and the resize mode travel in the query:

```
WS /attach?session=<id>&token=<t>&protocol=2&resize=repaint
```

- `token` is checked at the upgrade, as on every route but the page's. A wrong or missing one is
  not upgraded (the answer on the wire is 400 Bad Request, never 401).
- `protocol` missing: the client is an old one, recognised at the upgrade with no
  timer. The upgrade succeeds, and the server sends exactly two version 1 text
  frames: `{"type":"data","vt":"<text>"}`, then `{"type":"ended"}`, each with its
  keys sorted. The text is exactly these bytes: CR LF, `ESC [31m`,
  `This app is too old for this Mac. Update Wietty on this device.`, `ESC [0m`,
  CR LF, where ESC is `0x1B`. As a Swift literal it is
  `"\r\n\u{1B}[31mThis app is too old for this Mac. Update Wietty on this device.\u{1B}[0m\r\n"`,
  and in the JSON the ESC appears as `\u001b`. A version 1 client shows the line
  in red and the session as ended. These two frames, built by hand in the
  route, are the only version 1 code left. Nothing is attached.
  The server then leaves the close to the client, as it does after `ended` in
  version 2 (see "Ending" below): the client closes when it reads `ended`.
- `protocol` present and not `2`: one `error` with code `protocol`, then the
  server closes. Nothing is attached.
- `session` missing (with `protocol=2`): one `error` with code `session`, then the
  server closes. Nothing is attached. Before version 2 the socket was closed with
  nothing sent, which a client could only read as a lost connection.
- `resize` is `repaint` or `reflow` (see "The producer" above); missing or
  unknown means `repaint`.

**Messages.**

| direction | message | frame | fields | meaning |
|---|---|---|---|---|
| server to viewer | `hello` | JSON | `protocol` | accepted; always the first frame |
| server to viewer | `error` | JSON | `code`, `message` | refused; the server closes after it |
| server to viewer | `resize` | JSON | `cols`, `rows`, `own` | the grid in force; `own` is true only in the answer to this viewer's own claim |
| server to viewer | `snapshot` | binary | VT bytes | a full reset (`ESC c`), then history and screen |
| server to viewer | `repaint` | binary | VT bytes | the visible screen again, history untouched |
| server to viewer | `data` | binary | raw bytes | the child's output, byte exact |
| server to viewer | `ended` | JSON | none | the terminal has stopped; the viewer closes after it |
| viewer to server | `data` | binary | raw bytes | input, byte exact, except answers to terminal queries, which the server drops (the terminal's model answers them) |
| viewer to server | `resize` | JSON | `cols`, `rows`, `own` | a claim: "I am active, this is my grid" |

**Frames.** A JSON message is a text frame holding one object with a `type`
(`hello`, `error`, `resize`, `ended`) and the fields above, for example
`{"protocol":2,"type":"hello"}` or `{"cols":80,"own":false,"rows":24,"type":"resize"}`.
A JSON payload over 64 KiB is no message. A binary message is a binary frame whose
first byte is its type and whose remaining bytes are the payload: `0x02` `data`,
`0x03` `snapshot`, `0x04` `repaint`. (`0x01` is a JSON message, which on the
WebSocket travels as text; the codec reads it in a binary frame too.) A frame of a
type a side does not know is skipped, which is how a newer peer can say something
an older one does not need. A `resize` in either direction carries `own` as the
codec writes it, always present; a viewer sends `false`, and a reader takes a
missing `own` as `false`. A `resize` whose `cols` or `rows` is outside 1 to
10,000 is no message, and is skipped like an unknown one. The codec also defines a
framing for a Unix socket: four bytes of big endian length, which counts the type
byte and the payload, then the type byte (the same values, `0x01` for JSON), then
the payload. A length of zero is a frame the reader refuses.

**The local socket.** `LocalStreamServer` speaks that framing on a Unix socket at
`stream.sock` in the settings directory, or at `<tmp>/wty-d<hash>.sock` when that path
is too long for a socket (`LocalSocketPaths.fixed(in:)`), for the serving Mac's own panes: each
local terminal's pane is a client of it, through the pane's `LocalSocketLink`, and
renders what it receives in its libghostty surface (`docs/terminal.md`, "The link
and the bridge"). There is no token on this socket. The path must be absolute. The
file has mode 0600 (bound in a private directory and renamed into place), and a
peer that is not this user (`getpeereid`) is closed before a byte is read. A pane holds one
connection while it shows its terminal and lets it go when it is hidden (`docs/terminal.md`, "The
read from open"), so the connections are the panes on screen. At most 1024 are served at once. One
more is not attached: once its first frame has arrived it is answered
with one `error`, code `busy`, and closed (one that sends nothing is closed at the
hello timeout with no reply). The pane's link then ends as refused and is not made
again (the pane offers a Reconnect button); its terminal is read all the same, so
remote viewers still have it.

The first frame must be a `hello` carrying `protocol` 2, a `session`, and
optionally `resize` (missing means `reflow`), for example
`{"protocol":2,"resize":"reflow","session":"<id>","type":"hello"}`, which is what
the pane's link sends. The server answers with a `hello` carrying `protocol`
alone, as on the WebSocket. A first message that is anything
else is answered with one `error` and closed, and nothing is attached: code
`hello` for a first message that is not a `hello`, and for a first frame the
reader refuses (a zero length, or a length over 1 MiB); `protocol` for another
version; `session` for a `hello` without a session; `busy` over the cap, above. A frame the codec skips (an
unknown type, JSON it cannot parse, a `resize` out of range) is no message at
all: it gets no `error`, and the server goes on waiting for the `hello`. The
whole `hello` must have arrived within 5 seconds of the accept; a client that
sends nothing, trickles bytes, sends half a `hello` or only frames the codec
skips is closed at that point with no reply.

After the `hello` the order is the WebSocket's: the server's `hello`, `resize`,
`snapshot`, then `data`, and a session that names no live terminal gets `hello`
and `ended`, after which the local socket's server closes (the WebSocket
leaves the close to the viewer, see "Ending" below). The client is a local viewer of the
hub (see `docs/terminal.md`): nothing is ever dropped, and every frame is written
whole on the thread the hub writes from. `data` is written blocking with no
limit, so a pane that does not read holds back its terminal's output, and with
it the child. Every other message (the `hello`, `resize`, `snapshot`, `repaint`,
`ended`, an `error`) is written with a progress deadline: the server closes the
connection if the client reads nothing for 5 seconds while such a message is
being written. What restarts the deadline is the client reading, so a pane that
reads slowly but steadily keeps its connection however long a snapshot takes.
The rule bounds a client that has stopped, not one that reads very slowly. The
attach (the `resize` and the `snapshot`) is written by the connection's own
thread, not by the hub's delivery queue, and the terminal's output waits for it.
A pane stopped at its snapshot therefore costs the delivery queue only the format
of the snapshot, and costs its own terminal (its queued viewers included) up to 5
seconds of output after it last read, per attach. What the delivery queue still
writes to a local viewer is a `resize`, a claim's answer or `ended` sent to a
viewer that is idle, and several stopped panes cost 5 seconds each there. A
frame cut off this way is never completed: the client sees the connection lost
in the middle of a frame, never a corrupt stream, and has to connect again. This
is what keeps a pane that stopped reading from parking the hub's delivery queue,
which every remote viewer of every terminal shares. Inbound, a message may be up
to 1 MiB; a frame the reader refuses after the `hello` closes the socket with no
reply. `GhosttyStack` builds and starts this server when `wietty-server` starts,
whether or not remote access is on, and stops it when the server stops; every
local terminal's pane is one of its clients (see `docs/terminal.md`).

**Order.** `hello`, then `resize` and `snapshot`, then live `data`. A session
that names no live terminal gets `hello` and `ended`. When no snapshot can be
built for a live session, the viewer gets `hello`, the `resize` alone when the
server knows the grid, and then live `data`. Every frame after the hello
is written by one writer per socket, in the order the hub delivered it.

**Sizes.** Outbound frames are written whole, whatever their size: a snapshot of
a full history is one binary frame, 0.6 to 1.2 MB at the default of 10,000 lines
and 6 to 12 MB at the ceiling of 100,000 for ordinary output, 34 MB measured for
100,000 lines that change colour every eight cells (the `scrollback-lines` setting
of the serving Mac, see `docs/terminal.md`, "Snapshot sizes"), and a client should
accept messages up to `StreamProtocol.maxMessageSize` (64 MiB).
`TerminalStreamConnection` does. Inbound, a frame and a message may each be up to
1 MiB (`RemoteServer.maxInboundMessage`), counted in bytes as they come over the
socket; the WebSocket library's default of 16 KiB per frame used to close the socket
on any paste larger than that. A frame larger than 1 MiB makes the server close the
socket with 1009 (message too big). A message in several frames that comes to more
ends the socket too, with an ordinary close (1000). The socket's own frame limit is
the control channel's, 8 MiB (`RemoteServer.maxInboundFrame`), because the library
has one limit for every route, so this route holds its megabyte itself
(`SocketMessages`). One thing differs from when the socket's limit was the
megabyte: a frame above it, the first frame of an unfinished message included, is
taken in whole, up to 8 MiB, before it is refused. **A client sends input in `data` messages of at most 64 KiB of
payload**, splitting a larger paste into several in order; the browser page and
`TerminalStreamConnection` both do.

**The bound per viewer.** The server holds at most 4 MiB (`4 << 20` bytes) of
`data` and `repaint` payload for one WebSocket viewer, in that viewer's
`ViewerQueue`. One `data` message the server sends holds at most
256 KiB of output; a larger batch goes out as several, in order. A viewer
that reads slower than the terminal writes overflows it:
everything queued for it except the control messages is dropped, and the server
resynchronises it with a fresh `resize` and `snapshot`, which replaces everything
the viewer holds. Until that snapshot comes, further output for that viewer is
dropped, and an `ended` waits behind it. Output dropped by an overflow, or while
its resync was pending, is never sent again: the snapshot replaces it, since it
holds the screen and history the dropped bytes produced. When no snapshot can be
built, the viewer's stream carries on with the output that comes next, and the
dropped output is simply missing from that viewer's screen until something
redraws it.

**The resync is rate limited**, at most one per viewer per 250 ms
(`ResyncThrottle`). Each resync formats the terminal's whole history on the hub's
one delivery queue, so a viewer overflowing again and again would otherwise stall
the viewers of every other terminal. An overflow sooner than 250 ms after the last
resync is answered when the 250 ms are over, as one resync however many overflows
came in between. A viewer that disconnects before then gets none.

**A viewer's `resize`** is a claim, and is acted on. It means "I am active, this
is my grid"; the `own` a viewer sends means nothing and is sent as `false`. Both
servers hand it to `PaneStreamHub.claim(connectionId:cols:rows:)` with that
viewer's id: the attach route for a WebSocket viewer, `LocalStreamServer` for the
serving Mac's pane. The hub handles claims one at a time, in the order they
arrive, on its delivery queue, and at most one per 50 ms per viewer (see "Held
to one per 50 ms" below):

- A claim for a grid other than the one the hub last announced resizes the pty
  (`TIOCSWINSZ`) and then the terminal's screen model, and only then tells every
  viewer of the session the grid with a `resize`: `own` true in the claimant's,
  false in everyone else's. A viewer that asked for repaints also gets a
  `repaint`, taken after the resize.
- A claim for the grid already in force resizes nothing and signals nobody. Only
  the claimant is answered, with one `resize` whose `own` is true (a WebSocket
  claimant is first sent the output the hub had accepted before the claim). The
  hub has announced no grid before the first claim of a session, so that claim is
  handled as a new grid even when it names 120 by 34.

So every accepted claim is answered with exactly one `resize` whose `own` is true,
to the claimant, in the order the claims were sent. That answer carries the grid
in force, which need not be the grid claimed: it is the screen model's, and the
model can have changed its own width (`docs/terminal.md`, issue 92 under
"Limitations"). A client therefore takes the grid from the answer and never
assumes its claim won. A claim whose `cols` or `rows` is outside 1 to 10,000 is
no message to the codec and is never answered, so a client must not count it
among the claims it waits for; nor is a claim from a viewer whose session has
already ended.

**Held to one per 50 ms.** Each claim for a new grid costs a pty resize, a
reflow of the terminal's whole history in the model, a repaint for the viewers
that asked for one and a message to every viewer, all on the hub's one delivery
queue, which every viewer of every terminal shares. So the hub holds each viewer
to one claim per 50 ms, the pace the serving Mac's pane keeps while a window is
dragged. A claim that arrives sooner than 50 ms after the same viewer's last
handled claim is held; a later one replaces it. When the 50 ms are over, every
claim that was replaced is answered, in order, with one `resize` whose `own` is
true and which carries the grid in force at that moment, behind the output the
hub accepted before it; such a claim is not applied (no resize, no message of
its own to the other viewers). Then the last claim is handled
as above. A burst of claims therefore costs at most two reflows, and the claimant
still gets exactly one answer per claim, in order. A held claim is carried out when
its time comes, so it can be applied after a claim another viewer made later; only
the tail of a burst is exposed, for at most 50 ms. A viewer that disconnects
meanwhile gets nothing for its held claims. A client should still limit itself:
a claim that is held is answered up to 50 ms later, and an answer to a replaced
claim names a grid other than the one claimed.

**Ending.** After `error` the server closes the socket. After `ended` it leaves
the close to the viewer, which closes when it reads `ended` (the package's
`TerminalStreamConnection`, so the iPad and a remote pane on another Mac, and the
browser client all do), and drops whatever the viewer sends meanwhile. Only a viewer
that has not closed 10 seconds after `ended` is closed by the server, and a server
that stops closes it at once. The same holds for the notice to an old client. A
close sent right after `ended` could be read by the client's
`URLSessionWebSocketTask` ahead of frames it has not handed over yet. That happens
when they arrive together, as `hello` and `ended` do for a session that is gone,
and as the old client notice does with the answer to the upgrade. The task answers
the close, the server drops the connection, and the next thing the client sends (a
claim or input it held until the `hello`, or a keystroke) fails the task, which
then loses the unread `ended` and reports a lost connection instead of an ended
session. An owner that reconnects on a lost connection would then try again. A
viewer that has not closed by the end of the grace (for example an app suspended in
the background when `ended` arrived) can lose the unread `ended` in the same way and
report a lost connection. Attaching again is answered with `hello` and `ended`, which
reports the session as ended. A
refusal needs no grace: the package's client sends nothing before the `hello`, so
there is no send to fail, and a browser's `WebSocket` hands over every message
before it reports the close.

When the viewer closes, or its socket fails, the server detaches it from the hub,
and so it does when the server stops. The server pings every viewer every 30 seconds; a
viewer that has not answered a ping by the time the next one is due is closed with
1001 (going away) and detached. The 30 seconds are set explicitly in
`RemoteServer`, not left to the WebSocket library's default.

A snapshot is one message, however large, and a ping is written behind the
message being written, so the viewer can answer it only once the whole snapshot has
reached it. A link too slow to carry a snapshot within the 30 second ping period is
therefore closed in the middle of the snapshot, and a client that reconnects is sent
the same snapshot and closed again. At the default 10,000 lines of history (0.63 to
1.2 MB) that takes a link under roughly 170 to 320 kbit/s; at 100,000 lines (6.4 to
12.3 MB of ordinary output) one of 1.7 to 3.3 Mbit/s, which a VPN over a mobile link
can be, and for the 34 MB measured with densely coloured output one of about
9 Mbit/s. Nothing on the server caps a snapshot but the serving Mac's
`scrollback-lines` setting (Settings, General, "Terminal history"), which is how
much history it keeps per terminal and so how much it sends, while a client accepts
messages of at most 64 MiB (`StreamProtocol.maxMessageSize`): a larger snapshot
fails at the client, which sees a lost connection.

## The control channel

The workspace list, its terminal rows, its git state and the terminal actions travel
over one channel of messages: requests, their responses and state on one connection,
the same messages whether the client is on this Mac or on another. Its version is
`ControlProtocol.version`, 1, and is separate from the terminal stream's. The
messages, the codec and the models are in `wietty-shared` (`ControlMessage`,
`ControlCodec`, `ControlModels`), and so is the client (`WorkspaceStore` over a
`ControlLink`). The serving side is in `WiettyCore`: `ControlStateSource` encodes the
state, `ControlDispatcher` answers the requests, and one `ControlSession` per
connection holds the rules below, whatever carries the connection.

This app is a client of its own channel. Every section of its sidebar, the Local one
and one per connection, is drawn from a `WorkspaceStore` (`WorkspaceSectionView`): a
connection's over the WebSocket, and the Local section's over the Unix socket of this
Mac's own core (see "Transports"). The terminal requests and the refresh of git
state of every section are requests on that section's store. Since 2.3.0 the channel
carries processes, tests and checks and their logs (see "Jobs and logs"), and every
section draws and acts on them over its store, the Local one included. Since 2.4.0 it carries a workspace's config flags
too (the `config` part: whether it writes a `wietty.json`, whether the file changed on
disk, which lines wait for approval and why it cannot be read) and whether a row is
local only, and every section's cards draw them from its store, the Local one
included. The channel carries rename, send,
the agents and each row's status, and every section of the Mac frontend, the Local one
included, uses them. So does a card's management of its workspace (rename, reset name,
group, remove, move and collapse), on the section's store, where that store manages
(`supportsManagement`). The channel is the only way a client reads the workspace list or acts on a terminal: the
snapshot socket and the REST routes it replaced are gone (see "A client from before
the control channel").

### Messages

Every message is one JSON object with a `type`. Keys are snake case.

| Type | Direction | Fields |
|---|---|---|
| `hello` | both | `protocol` (integer) |
| `request` | client to server | `id` (integer, chosen by the client, unique per connection), `method`, `params` (object, may be absent) |
| `response` | server to client | `id`, and either `result` (object) or `error` (`code`, `message`) |
| `state` | server to client | `part` (name), `value` (the whole part) |
| `event` | server to client | `name`, `value` (object). See "Events". |
| `log` | server to client | `subscription`, `first`, `from`, `lines` (strings), optional `gone` (bool). Only to a connection that subscribed. See "Jobs and logs". |

On the wire:

```json
{"type":"hello","protocol":1}
{"type":"request","id":7,"method":"terminal.open","params":{"workspace":"...","kind":"terminal"}}
{"type":"response","id":7,"result":{"terminal":"...","session":"gt:..."}}
{"type":"response","id":7,"error":{"code":"not-found","message":"No terminal has that id."}}
{"type":"state","part":"workspaces","value":[]}
{"type":"event","name":"bell","value":{"terminal":"..."}}
{"type":"log","subscription":1,"first":0,"from":0,"lines":["one","two"]}
```

A receiver ignores a `type` it does not know and a member it does not know. A 2.0.0
client does not know `event`, and ignores every one.

### Handshake

The client's first message is `hello` with its version. The server answers `hello`
with its own.

- **The versions agree.** The server sends every state part once, and the connection
  is live.
- **They differ.** The server's `hello` is the last thing it sends, and it closes the
  connection after it. The client reports the server as incompatible and names both
  versions (`WorkspaceStoreState.incompatible(server:client:)`), and does not retry.
- **The first message is anything else** (a request, a frame that is no message). The
  server closes with no answer.

A second `hello` on a live connection is ignored.

The server sets no deadline on the handshake. The client does: a link that has not
brought the store to connected within its request timeout (15 seconds) is dropped,
and the store goes the way of any drop (see "Limits").

### Transports

| | Remote | Local |
|---|---|---|
| Carrier | `WS /control?token=...&protocol=1`, text messages | a Unix socket, `control.sock` in the settings directory (or `wty-d<hash>-ctl.sock` in the user's temporary directory) |
| Admission | the token at the upgrade | the socket's permissions (mode 0600, and a peer of another user is closed before a byte is read), no token |
| Framing | one message per WebSocket text message | four bytes of big endian length (the type byte plus the JSON), the type byte `0x01`, the JSON |
| Runs | while remote access is on | always |
| Server | the `control` route of `RemoteServer` (`ControlWebSocket`) | `LocalControlServer` |
| Client | `WebSocketControlLink`, in the package | `LocalControlLink`, in the app. The local section's `WorkspaceStore` is made on it (`WorkspaceStore.local`), with no probe: a link that closes is retried after a second |

Both transports are handed the same `ControlStateSource` and `ControlDispatcher`,
which `CoreServers` makes once, so a change is encoded once for every client of
both.

**The WebSocket route.** What `protocol` in the query says decides what the route is.

- `protocol=1`: the control channel.
- Any other value (another number, or no number at all): the server completes the
  upgrade and sends its `hello` before any message. The close is then left to the
  client, which closes when it reads a `hello` of another version. A client that has
  not closed after ten seconds is sent a close frame. The server never resets the
  connection here: a client that sees only a drop takes the server for unreachable
  and tries again.
- No `protocol` at all: the server completes the upgrade and closes the socket with
  an ordinary close frame (1000) and no message before it. Such a client is one from
  before the channel, and nothing the channel says is in a form it reads. No session
  is made for it.

A server made with no control channel, which only a test makes, refuses the upgrade
whatever the query says.

A server sends a text above 32 KiB as one message in several frames (continuation
frames) of 32 KiB. A client's WebSocket library puts them together, so a client sees
one message. A binary frame is not part of the channel, and both sides ignore one.

`GET /api/hello?token=...` answers `{"protocol":1}` to a good token and 401 to a
wrong or missing one. A client asks it after a link dropped, to tell a wrong token
from a host it cannot reach: a refused upgrade answers 400 Bad Request, never 401. A server that
has the route but was made with no control channel answers 404 to a good token, as a
server from before the channel does.

**The Unix socket.** The path is `control.sock` in the settings directory, or
`wty-d<hash>-ctl.sock` in the temporary directory when that path is too long for a
socket, the hash taken from the directory's path (`LocalSocketPaths.fixed(in:)`). It is
the settings directory's, not the process's: the one server of that directory holds its
lock (`server.lock`), and every window on the same settings is a client of that
server's socket; a window that finds none answering launches `wietty-server`
(`docs/terminal.md`, "One server per settings directory" and "The server process"). A stale file
left by a server that died is replaced when the next one binds. At most 256 connections are served at once, and one more is closed at
its accept with nothing sent. A frame with another type byte, or with no JSON, is
treated as a frame that is no message.

### State

State is divided into named parts: `agents`, `config`, `groups`, `jobs`, `notices`, `settings` and `workspaces`. The `notices` and `settings` parts go to a connection on the Unix socket only (see their entries below), so a WebSocket connection is sent the other five.
A part is always sent whole, and a client replaces what it holds. There are no diffs.

- The server sends a part to a connection when its encoding differs from what that
  connection was last sent. A client that connects again therefore gets everything.
- Each part is encoded inside observation tracking of its own on the main actor, so
  whatever its encoder reads is what is watched, a live title included, and a change
  encodes again only the parts that read it: a log line moves a row's `log_end`, which
  only `jobs` reads, so a logging process costs the encode of `jobs` alone. Within
  `jobs` each workspace's entry is watched and encoded on its own and the part is put
  together from the entries, so that encode is of the one workspace whose process
  logged. The order of the workspaces in `jobs` is watched on its own too, and read
  again only when the list of workspaces changed. The `config` part has one scope for
  the whole part, because every input of an entry belongs to the store as a whole and a
  scope per entry would fire for every workspace on every change of the list of
  workspaces: it is read again only when its own registration fired, and tells its
  entries apart by comparing the values they were encoded from, so an edit encodes the
  entry of its workspace alone and a logging process reads and encodes nothing of it.
  However many properties change in
  one turn of the main actor, a part is encoded once, on the next turn, and compared
  per connection. There is no fixed delay, with one exception, which follows.
- **A `log_end` that only moves.** A `jobs` part that differs from the one a connection
  was last sent only in rows' `log_end` is sent to that connection no sooner than 250 ms
  after its last `jobs` message (`ControlSession.logEndInterval`), so at most four such
  messages a second, and then as it is by that time. When the output stops, the last
  value still goes out once its 250 ms are up. Any other change of the part (a state, an
  exit code, a row or a workspace added or removed, a check's result) is sent at once,
  as every other part is, and carries the `log_end` values of that moment. Each
  connection is held on its own, and one that closes drops what it held. The server
  knows such a change by a number the state source moves for every change of the part
  but `log_end` (`ControlStateSource.jobsShapeVersion`), so nothing is encoded twice for
  it. The part is still encoded once per change, also when no connection sends it yet.
- While a state message is still on its way to a client, no further state is written
  for that client. When it has gone out, the client is sent the parts as they are
  then, so at most one value per part waits per connection and a newer value
  replaces an older one that waited.
- **Order.** After a request's handler returns, the server writes the parts that
  changed and then the response. A client that has a response has already received
  the state its action produced. A `jobs` part held for its `log_end` alone holds
  nothing back: a response, an event or a `log` message may arrive ahead of it.
- **Order of an event.** An event follows the state it was raised with. Before an event
  is written the server writes the parts that have changed, so a client that has read a
  bell holds the row with `needs_attention` already up, and one that has read
  `show_terminal` already holds the row. An event and a response keep the order in which
  the server produced them.
- A part whose message would be above 4 MiB is a fault. It is logged and not sent,
  and the client keeps what it had.

### Events

An `event` is something that happened on the serving Mac, told to every connection as
it happens: `{"type": "event", "name": <string>, "value": <object>}`. Events are not
state. A client that connects gets none of the past ones (what is still open shows as
`needs_attention` and `status` in the `workspaces` part), and a reconnect replays
none. A client ignores a name it does not know. `terminal` is always a row id, never a
session id.

| Name | Value | Sent to |
|---|---|---|
| `bell` | `terminal` | every connection |
| `notification` | `terminal`, `title`, `body` (OSC 9 or 777) | every connection |
| `program_status` | `terminal`, `status` (as in the `workspaces` part) | every connection, on the change into `blocked`, `done` or `error`, as the banner is, at most one per 2 seconds per row |
| `attention_cleared` | `terminal` | every connection, one event per row whose flag went down |
| `show_terminal` | `terminal` | connections on the Unix socket only |

The serving Mac raises each event where its store decides it (`StoreEventSink`), so what
rings and what is dropped (the notification source setting) is the same for every
client. Events are not coalesced. The Mac app is a client like the others: its window
reads the events of its own store and of every connection's (`ControlEventRouter`), and
has no other path for a banner, a withdrawal or MCP's request to show a row
(`docs/notifications.md`, "One path for every section"). `show_terminal` has one source, MCP (`select_process`, `spawn_process`,
`restart_process`), and goes to the Unix socket's connections because their client is
this Mac's own window. The window's own Add Agent is a `terminal.open` request that
asks nothing to be shown, so MCP is the only source. A connection over the WebSocket is
never sent it, so no client but this Mac's own callers moves a pane, and the one pane
they move is the serving Mac's own. The window selects a local row at once when it reads
`show_terminal`, with no hold, because the row is already in the state.

A key typed in a pane, this Mac's own or one showing a row of another Mac, sends
`terminal.clear_attention` for the row the pane shows, once per bell and not once per
key (`TypedKeyAttention`), also for a `done` or `error` status with no flag. A remote
notification carries the program's own words and the name of the Mac, and its banner
names the row by its wire `label`, a live title included.

The iPad app does the same over its WebSocket connection. It reads each connection's
events while it is in the foreground, posts a notification for `bell`, `notification`
and `program_status` unless its pane shows that row, and withdraws it on
`attention_cleared`. A tap on a row sends `terminal.activate` by the rule under "Controlling
side: connecting to another instance" below, and a key typed in its pane sends
`terminal.clear_attention`.
In the background it is not connected, and since a reconnect replays no event, it then
learns of nothing but what the state still shows (`needs_attention`, `status`). Its
own documents describe it (`documentation/Notifications.md` in wietty-ios).

`CoreServers.stopControl()` stops the event hub together with the local control server,
and is called only when the server stops. A `RemoteServer` left running after it would get no events.

A 2.0.0 client ignores all of this: the `event` messages, the `status` field of a row
and the `agents` part.

### Methods

Every method names a row by the row's id (a UUID), never by a session id: a row keeps
its id through a restart, and a row that was never opened has no session to name.

| Method | Params | Result | Notes |
|---|---|---|---|
| `terminal.open` | `workspace` (UUID), `kind` (`terminal` or `claude`), optional `agent` (UUID of a configured agent), optional `arguments` (string) | `terminal` (the new row's id), `session` | With `agent`, `kind` must be `claude` (else `invalid`) and the id must name a configured agent (else `not-found`). No `arguments` means the agent's defaults, an empty string the bare command. |
| `terminal.activate` | `terminal` | `session` | Starts the terminal when the row has no running session. Attach to the session it answers. |
| `terminal.restart` | `terminal` | `session` (the new one) | A row with no session is started. |
| `terminal.stop` | `terminal` | `{}` | The row stays. A row that is not running answers success. |
| `terminal.close` | `terminal` | `{}` | Stops and removes the row, also one with no session. |
| `terminal.rename` | `terminal`, `name` | `{}` | The name is trimmed, and one that is empty after that is `invalid`. A row of kind `claude` cannot be renamed (`invalid`). The Mac that serves saves its config, and `wietty.json` when sync is on. |
| `terminal.send` | `terminal`, `text` | `{}` | Writes the text to the row's session with no newline added. Empty text is `invalid`. A row with no session, or whose terminal has ended, is `failed`. |
| `terminal.clear_attention` | `terminal` | `{}` | Lowers the row's attention flag and acknowledges a `done` or `error` status, as a typed key does. A row with no attention answers success. |
| `git.refresh` | none | `{}` | Starts a refresh of the git state of every workspace and answers at once. What the refresh finds arrives as state. One pass runs at a time, for all clients. A request that arrives while a pass runs answers the same and starts none beside it, and exactly one further pass follows when the running one ends, however many requests arrived. Known limit: the lookups run commands with no time limit, so one that never returns keeps its pass running, and later requests start nothing until it ends (the periodic refresh has the same limit). |

**Workspaces, groups and folders** (2.2.0). A workspace or a group is named by its id. A
client offers these only when a `groups` part has arrived, because a 2.1.0 server answers
`unknown-method` to all of them. Every change reaches every client through the state
(`workspaces` and `groups`), also the one that asked, and its response follows that state.
Each error message is the server's own sentence and none repeats a path or a name the
client sent, except that `fs.list` names the folder it was asked for.

| Method | Params | Result | Errors |
|---|---|---|---|
| `workspace.create` | `path` (`~` and `~/…` are expanded against the serving user's home) | `workspace` (the new id), `needs_approval` (bool, 2.4.0: the folder's `wietty.json` holds command lines that wait for approval, so the workspace's rows wait too; written always by a 2.4.0 server, and a client reads an absent key as false) | `invalid`: "The folder does not exist.", "The path is not a folder." (also a path that is not absolute after the expansion), "The folder is already a workspace." (also when it is named through a symlink). `failed`: "The folder could not be added." |
| `workspace.delete` | `workspace` | `{}` | `not-found` "No such workspace." Removes the workspace and closes its terminals, as the window's Remove does. |
| `workspace.rename` | `workspace`, optional `name` | `{}` | `not-found`. `invalid` "A name cannot be empty." for a name that is empty or only spaces. No `name` resets it to the name in the folder's `wietty.json`, or else the folder's name. The name is trimmed. |
| `workspace.move` | `workspace`, optional `before` | `{}` | `not-found` "No such workspace." for either id. No `before` moves it to the end. `before` equal to `workspace` succeeds and changes nothing. |
| `workspace.set_collapsed` | `workspace`, `collapsed` | `{}` | `not-found` |
| `workspace.set_group` | `workspace`, optional `group` | `{}` | `not-found`: "No such workspace." or "No such group." No `group` unfiles it. |
| `group.create` | `name` | `group` (the new id) | `invalid` "A name cannot be empty." The name is trimmed. |
| `group.rename` | `group`, `name` | `{}` | `not-found` "No such group.", `invalid` "A name cannot be empty." |
| `group.delete` | `group` | `{}` | `not-found`. Unfiles the group's workspaces, and selects All when it was the selected group. |
| `group.move` | `group`, optional `before` | `{}` | `not-found` for either id. As `workspace.move`. |
| `group.select` | optional `group` | `{}` | `not-found`. No `group` selects All. The selection is the server's and shared by every client, and it is kept in the config's `selected-group`. |
| `fs.list` | optional `path`, optional `hidden` (default false) | `path`, optional `parent`, `entries`, `truncated` | `invalid` "Not a folder." (no such folder, a file, or a path that is not absolute after `~` is expanded). `failed` "The folder could not be read." |

Two clients that move at once are both answered success, and the last move wins. A
`before` that was deleted meanwhile is `not-found`, and the state has already moved.
Nothing here writes into a workspace's folder.

`fs.list` answers with the folders of one folder (a symlink to a folder counts as one),
and no files. No path starts at the serving user's home. `path` in the answer is
standardized and `parent` is left out at `/`. `entries` are sorted with
`localizedStandardCompare`, which ignores case, at most 2000, with `truncated` true when
more exist. Each entry has `name`, `git` (it holds a `.git`), `config` (it holds a
`wietty.json`) and, when the folder is a workspace, `workspace` with its id. The mark
compares folders with every symlink resolved, so a workspace added through a symlink is
marked too. Dot folders are left out unless `hidden` is true.

Known exposure: `fs.list` shows the names of every folder the serving user can read to
every holder of the token, anywhere on the disk, and `workspace.create` adds any of them.
That is meant: the token already opens a shell on that Mac as the same user.

No method moves anybody's pane, the pane of the Mac that serves included. The client
that asked shows the terminal in its own pane. A client's selection names a row, so
its pane follows a restart of that row (by anyone) through the session the row has in
the next `workspaces` part. When the selected row leaves the part (closed, by anyone),
the client picks what takes its place: the nearest row below it in its workspace that
has a running session, then the nearest above, then the first such row of the section,
then nothing. The serving Mac asks for nothing after a close, and its own window is a
client like the others in this.

Requests of one connection are handled one at a time, in the order they arrived.
Two clients acting on one row are served in the order their requests reach the main
actor, and the second may be answered `not-found` or `failed`.

A stop is answered when the child has been told to end. The row's `exited` follows
in a later `workspaces` part, once the serving Mac has seen the child go.

### Jobs and logs

The managed processes, tests and checks of a workspace's `wietty.json` (its jobs) are
listed in the `jobs` part (see "The `workspaces` part") and acted on by the methods
below (2.3.0). Every method names an existing definition, and none carries a command:
what runs is the definition's command, so nothing runs that is not in `wietty.json`.
The supervisors keep every rule they have locally (start only from idle, finished or
failed, the restart window, the stop ladder). Each error message is the server's own
sentence and never repeats a name the client sent.

A job is named by `JobRef`: `{"workspace": id, "kind": "process" | "test" | "check",
"name": the definition's key}`. A `kind` that is not one of the three does not decode,
which is `invalid` "The parameters are missing or malformed." as for any params that do
not decode. A ref is `not-found` "No such workspace." when the workspace does not exist,
and "No such process.", "No such test." or "No such check." when it has no such
definition (a name of one kind is never found under another).

| Method | Params | Result | What it does, and its errors |
|---|---|---|---|
| `job.start` | `JobRef` | `{}` | A process starts, a test runs, a check runs now, past its cache. `invalid` "It is already running." for a job that is not idle, finished or failed, and `invalid` "It is no longer in wietty.json." for an orphaned process (see the `state` of a job row). A process whose command names an unset `WIETTY_*` variable answers `{}` and ends `failed` with exit code `-1` and a line starting with "Blocked:" in its log. |
| `job.stop` | `JobRef` | `{}` | A process stops (its stop command, or the signal ladder); a test or a check is cancelled. A job that is not running answers `{}` and changes nothing. |
| `job.restart` | `JobRef` | `{}` | A process restarts. `invalid` "Only a process can be restarted." for a test or a check, and "It is no longer in wietty.json." for an orphaned process, also while a stop it was given is still in progress. |
| `job.kill` | `JobRef` | `{}` | SIGKILL, for all three kinds. |
| `job.clear_log` | `JobRef` | `{}` | Empties the job's log. Its numbering goes on (see below). |
| `job.run_all_tests` | `workspace` | `started` (how many began) | Runs every test of the workspace that is not running. `not-found` "No such workspace." |
| `log.subscribe` | `JobRef` | `subscription` (an integer, unique per connection) | Starts sending the job's log as `log` messages. `not-found` as any ref. `invalid` "Too many logs are open on this connection." for a ninth subscription. |
| `log.unsubscribe` | `subscription` | `{}` | Stops it. `not-found` "No log subscription has that id." for an id the connection does not have. |

The two `log.*` methods are answered by the connection's own `ControlSession`, because
a subscription belongs to one connection (`LogSubscriptions`); every other method by the
dispatcher. A change a job method makes reaches every client through the `jobs` part, and
its response follows that state, as for any method.

**Numbering.** Every line ever written to a job's log has one number for the life of
that job on the serving Mac. The log keeps its last 5000 lines of at most 8192
characters, so the oldest lines are trimmed away, and a clear empties it, but neither
reuses a number: after a clear the next line gets the number after the last one. So
`log_end` in the `jobs` part only grows, and a client sees that there is new output
without subscribing, about 250 ms after the output at most on a connection that keeps up
(see "State": a change of `log_end` alone is sent at most four times a second). With a
state message still on its way, it waits for the transport as all state does.

**The `log` message.** A client holds lines numbered from `first` on. On each `log`
message it drops every line below `first`, then replaces every line from `from` on with
`lines` (`lines[0]` is line `from`). That one rule covers the history, appended output,
the overwritten open last line (a progress bar's `\r`), the trimming of the oldest lines
and a clear. The first `log` message of a subscription follows its response and carries
the history, with `from` equal to `first`; it is sent also for an empty log, so the
client knows it has the whole history. After that a message carries what changed since
the last one: the new lines, and the open last line again when its text changed. A
settled line is never sent twice. A clear arrives as a `first` that jumps to the next
number, with no lines.

**Gone.** When the job itself goes (its definition removed while it is idle, its
workspace removed, an orphan that stopped, which is dropped as it stops), the subscriber is sent one
`log` with `gone: true`, and the subscription ends. That message carries the `first` and
`from` the subscription had reached and no lines. A client ignores the lines and numbers
of a `gone` message and keeps what it holds. It follows the `jobs` part that no longer
lists the job. A restart or a new run
of the same job keeps the subscription. `gone` is left out when it is false.

**Pace and size.** Output is collected per subscription and sent on the main actor's
next turn, as state is. The server writes a round of `log` messages, at most one per
subscription, and the next round only when the transport has said the round went out
(the same `writable()` as for state), with the state and any waiting response or event
written first. A round also waits while state that changed is held back because earlier
state is still on its way, so a line or a `gone` never arrives ahead of the state it
follows. A `log_end` that only moved is not such state: it is sent at most four times a
second (see "State"), and a line may arrive before the `log_end` that counts it. So at
most one `log` message per subscription waits in the transport's queue, newer output
merges into the next one, and a slow reader holds state back behind one round at most.
The JSON of one `log` message stays under 1 MiB (`ControlProtocol.maxLogMessageSize`): a
long history or a burst of output goes out in as many messages as that takes, in order.
A message holds as many lines as fit under 1 MiB, and a single line larger than that (a
line is capped at 8192 characters, but a character can take several bytes) is sent
alone. A connection whose write makes no progress for five seconds is closed, as for any
message.

**End.** A subscription also ends with its connection. A connection has at most 8 open
(`ControlProtocol.maxLogSubscriptions`). Two subscriptions of one connection to the same
job are two subscriptions, each with its own messages.

**A client's side.** The package's `WorkspaceStore` keeps the `jobs` part
(`store.jobs`, nil for a server that sends none, so `supportsJobs` is false) and sends
each method above (`startJob`, `stopJob`, `restartJob`, `killJob`, `clearLog(of:)`,
`runAllTests(in:)`). `store.log(of:)` makes a `LogFeed`, which holds the lines by the
rule above and subscribes when started. The Mac app draws every section's processes,
tests and checks from the rows (`JobRowRules`), runs the actions through each
section's `SectionRequests` (`JobActions`, a refusal being the section's banner in
the serving Mac's words), and shows one log in its pane through `LogPaneModel`, which
holds one feed at a time so a connection stays within its 8 subscriptions. A card of
a Mac that sends no `jobs` part shows no processes, tests or checks, and offers none
of the actions. A row at rest can be started; Start on a row that runs sends nothing.
An orphaned process offers neither Start nor Restart, and a running check offers Stop.
The status bar counts this Mac's running processes and tests from the same part
(`RunningProcessCounts.make`).

**Versions.** The protocol stays 1. A client of 2.2.0 skips the `jobs` part as a part it
does not know and never subscribes, so it is never sent a `log` message. A client of
2.3.0 against a server of 2.2.0 gets no `jobs` part, and offers none of this
(`WorkspaceStore.supportsJobs` false); such a server would answer `unknown-method` to
every method here.

### Config

Ten methods (2.4.0) read and change what a workspace's `wietty.json` holds, and approve
the command lines that wait. They are answered by the serving Mac's `ProjectStore`, which
guards every edit itself and writes the file before anything takes effect, so what a
client is told is what happened: a refused edit changed nothing in memory or on disk.
Every change reaches every client through the `config` part (and the `workspaces` and
`jobs` parts it touches), the client that asked included, and its response follows that
state. A client offers these only when a `config` part has arrived, because a 2.3.0
server answers `unknown-method` to all of them. Every method answers `{}`. A workspace
is named by its id, a row by the row's id, and an item by its kind and name. Each error
message is the server's own sentence and none repeats a name, a slot or a line the client
sent. These methods never raise a notice on the serving Mac. The lines of a file that waits for approval (after a client's `workspace.create`, `config.apply`, an adopting `config.enable_sync` or a partial `config.approve`, as after a launch) wait in the `config` part's `pending`, and the serving Mac raises no sheet of its own for them. Every client marks the workspace's card from that part. A client opens its approval sheet when its user presses the marker, and by itself only on the client that asked for the file: the client that added the workspace, right after its folder browser closes on an answer with `needs_approval`, and the client whose `config.apply` or `config.enable_sync` succeeded while lines then wait. The server writes the state an action produced before its response, so that client finds the lines in the `config` part when it reads the answer. Every other client marks the card only.

| Method | Params | Notes |
|---|---|---|
| `config.approve` | `workspace`, `commands` (the lines as the `pending` list gave them) | Approves those of the pending lines that are in `commands`, and nothing else: a line that does not wait is never approved in advance, so a file that brings it later asks again. It then applies the file, and a line still unapproved stays pending. A stale list approves what it still names and leaves the rest pending. Nothing pending is success and changes nothing. |
| `config.enable_sync` | `workspace` | Turns sync on and writes the file from the workspace. A `wietty.json` that is already in the folder (made outside the app) is adopted as it is instead: nothing is written, its lines wait for approval as they would at a start, and a file that cannot be read is the workspace's `error`. Both answer success, and the next `config` part shows which. `invalid` "Config sync is already on." only when sync was on already. |
| `config.apply` | `workspace` | Reads the file again and applies it, as the card's change indicator does. A file with lines nobody approved applies nothing: the lines become `pending` and the answer is still success. A file that cannot be read is the workspace's `error`. |
| `config.item.set` | `workspace`, `kind` (`process`, `test` or `check`), `name`, optional `original_name`, `value` | Without `original_name` the item is added, with it the item of that name is replaced, and a different `name` renames it. `value` has the fields of the kind as the `config` part lists them, without the name. A process's `kind` must be `long_running`, `daemon` or `short_running`. An edit agrees to its own command lines, so it raises no approval. |
| `config.item.remove` | `workspace`, `kind`, `name` | Removes the definition. |
| `config.row.add` | `workspace`, `kind` (`agent` or `terminal`), `slot`, optional `type` (default `claude`), `prefix` (default empty), `fixed_naming` (default false) | Declares a row with no session. `type`, `prefix` and `fixed_naming` are ignored for a terminal. |
| `config.row.update` | `workspace`, `row`, `slot`, optional `type`, `prefix`, `fixed_naming` (a field that is not sent keeps the row's value) | The row keeps its id and its session. A running agent row keeps the line it was started with, while `prefix` and `fixed_naming` apply at once. |
| `config.row.remove` | `workspace`, `row` | Removes the row's definition from the file and releases its session after the write. It is not `terminal.close`, which closes the session and leaves the definition: the row's slot is dropped from `wietty.json` here and kept there. |
| `config.row.move` | `workspace`, `row`, `to` | `to` is the row's index among the rows of its kind after the move, from 0 to their count less one. A move to its own index succeeds and changes nothing. |
| `config.set_shell_init` | `workspace`, `lines` | Replaces the workspace wide `shell_init`. |

Errors, for every method above:

| Code | Message | When |
|---|---|---|
| `invalid` | "The parameters are missing or malformed." | params that do not decode, an unknown item or row `kind` included |
| `invalid` | "kind must be 'long_running', 'daemon' or 'short_running'." | a process `kind` that is none of them |
| `not-found` | "No such workspace." | the workspace id is not a workspace |
| `not-found` | "No such row." | the row id is not a row of the workspace |
| `not-found` | "No such process.", "No such test." or "No such check." | `config.item.remove` of a name the workspace does not define |
| `invalid` | "It was renamed or removed meanwhile." | `config.item.set` with an `original_name` that is no longer there. `invalid` and not `not-found` so that a client shows it, which it does not for a `not-found`. |
| `invalid` | "Config sync is off for this workspace." | an edit while there is no file to keep in step (`config.enable_sync` is the way out) |
| `invalid` | "Config sync is already on." | `config.enable_sync` while it is on |
| `invalid` | "The workspace's wietty.json waits for approval." | an edit while command lines wait (approve them first, because an edit would approve them unseen) |
| `invalid` | "The workspace's wietty.json cannot be read." | an edit while the file cannot be read (an edit would write over it) |
| `invalid` | "A name cannot be empty." | an empty or blank name |
| `invalid` | "That name is already in use." | a name another item of the kind has |
| `invalid` | "A slot cannot be empty." | an empty or blank slot |
| `invalid` | "That slot is already in use." | a slot another row of the kind has |
| `invalid` | "That position does not exist." | a `to` the kind has no row at |
| `failed` | the system's words | the file could not be written (a read only folder, a full disk). Nothing changed and the same edit can be tried again. An edit whose file was removed meanwhile is "Config sync is off for this workspace." instead. |

A 2.3.0 server answers `unknown-method` to every method here, sends no `config` part and
no `needs_approval`, so a 2.4.0 client offers nothing of config against it. A 2.3.0
client of a 2.4.0 server never calls these, ignores the `config` part, `local_only` and
`needs_approval`, and is otherwise unchanged.

### Settings and agents

Seven methods change the server's settings and its agent list. Served on the Unix socket only. A WebSocket connection is answered `unknown-method`, as by a server that does not have them, and nothing changes. The `settings` part, which shows the result, goes to the same connections only.

| Method | Params | Result |
|---|---|---|
| `settings.update` | `scrollback_lines`, `check_intervals` (`fast`, `normal`, `slow`), `notification_source`, `remote_enabled`, `remote_port`, `mcp_port`, each optional | `{}` |
| `settings.restart_mcp` | none, whatever comes with it is not read | `{}` at once. The outcome of the restart arrives as `mcp.status` in the `settings` part. |
| `settings.remote_access` | none | `{"url": ...}`, `null` when the Mac has no address |
| `agent.create` | `name`, `command`, `default_arguments` (reads `""` when absent) | `{"agent": <id>}` |
| `agent.update` | `agent`, and any of `name`, `command`, `default_arguments` (`""` clears it) | `{}` |
| `agent.move` | `agent`, `to` | `{}` |
| `agent.delete` | `agent` | `{}` |

A field that is left out is kept as it is. `settings.update` is one change: it is written to the settings file before it takes effect, and a refusal changes none of its fields. A number out of range is clamped by the server and answered as a success. A port in use is a success too: the server cannot know it until it binds, and the `settings` part shows it afterwards (`remote.error`, `mcp.status` `failed`). The `settings` or `agents` part a change causes is sent before the answer, so a client that has been answered already shows it. What the server does next (a bind, a restart) arrives later as state.

Errors, with the server's own words, which never repeat what the client sent:

| Code | Message | When |
|---|---|---|
| `invalid` | "notification_source must be 'osc-9-777' or 'osc-7501'." | any other `notification_source`. Nothing of the request is applied. |
| `invalid` | "The name is empty." | an empty or blank name |
| `invalid` | "The command is empty." | an empty or blank command |
| `invalid` | "The position is outside the list." | a `to` the agent list has no place for |
| `invalid` | "The parameters are missing or malformed." | params that do not decode |
| `not-found` | "No agent has that id." | an `agent` that is not in the list |
| `failed` | "The settings could not be saved." | the file could not be written. Nothing changed. |

`settings.remote_access` is the only message that carries the remote access token: its URL holds it. The token is in no state part, no log line and no error message.

### Notices

One method dismisses one of the server's notices (2.6.0). Like the seven above it is served on the Unix socket only: a WebSocket connection is answered `unknown-method`, as by a server that does not have it, and nothing changes. The `notices` part, which shows the result, goes to the same connections only.

| Method | Params | Result | Errors |
|---|---|---|---|
| `notice.dismiss` | `notice` (the notice's id) | `{}` | `invalid` "The parameters are missing or malformed." for params that do not decode |

An id that is not in the list is answered `{}` too: the notice is gone, which is what was asked. The `notices` part a dismissal causes is sent before the answer, so a client that has been answered no longer holds the notice.

### Stopping the server

One method asks the server to stop. Like the settings it is served on the Unix socket only: a WebSocket connection is answered `unknown-method`, as by a server that does not have it, and nothing is stopped.

| Method | Params | Result | Errors |
|---|---|---|---|
| `server.stop` | none, whatever comes with it is not read | `{}` | `failed` "This server cannot be stopped by request." when nobody owns the process's stop (a `CoreRuntime` no handler was given, which today is only one made in a test; `wietty-server` always gives one) |

The answer is written first. The server runs its stop handler once, a short while after answering (100 ms), so the answer is on its way before the process goes. A client that is answered `{}` should expect the connection to end.

This Mac's window sends it for "Quit and Stop Server" in the app menu and for Restart Server in the alert about a server of another build (`ServerControl`), then probes the control socket until it no longer answers: at most two seconds in all for Quit and Stop Server and five for Restart Server, the wait for the answer included. A connection that ends before the answer, or an answer that does not come in that time, is no refusal: the window goes on waiting for the socket to go with what is left of the time, and an answer that comes later is ignored.

### The terminal profile

One method hands the server the terminal profile (2.7.0): what a terminal of this Mac answers a
program that asks about its colours, its attributes and its cell size. libghostty reads it from the
ghostty configuration in the window, and the terminals are the server's, so the window sends it,
each time its local store connects and each time the configuration gives a new one. Like the
settings it is served on the Unix socket only: a WebSocket connection is answered `unknown-method`,
as by a server that does not have it, and nothing changes. No state part carries the profile.

| Method | Params | Result |
|---|---|---|
| `terminal.set_profile` | the profile, one object (below) | `{}` |

| Field | Type | Meaning |
|---|---|---|
| `primary_attributes` | array of integers | `CSI c` |
| `secondary_attributes` | array of integers | `CSI > c` |
| `xtversion` | string | `CSI > q` |
| `enquiry` | string, base64 | the answer to ENQ |
| `color_scheme` | `"light"` or `"dark"` | `CSI ? 996 n` |
| `foreground`, `background` | `"#rrggbb"` | `OSC 10`, `OSC 11` |
| `cursor` | `"#rrggbb"` or absent | `OSC 12` |
| `palette` | array of `"#rrggbb"` | `OSC 4` |
| `cell_pixels` | `{ "width", "height" }` or absent | `CSI 14 t`, `CSI 16 t`, mode 2048 |
| `grapheme_clustering` | boolean | mode 2027's start |
| `desktop_notifications` | boolean | whether `OSC 9` and `OSC 777` are reported |

The terminfo name (XTGETTCAP's `TN`) is not a field: it is the `TERM` the server's pty hands its
children, and the server fills it in. A colour is read in either case and written in lower case. A
palette of another length than 256 is not refused: it is completed from libghostty's default
palette, or cut, and an entry past the 256th is never read. The server applies the profile to every open terminal and to those opened later,
then saves it as `terminal-profile.json` in its settings directory, so its terminals start with it on
the next launch, before the window has connected. A save that fails leaves the profile applied and
raises a notice ("Could not save the terminal profile: " and the reason).

Errors, with the server's own words, which never repeat what the client sent:

| Code | Message | When |
|---|---|---|
| `invalid` | "Invalid " and the field's name, as "Invalid foreground." | a colour that is not `#rrggbb`, `xtversion` over 256 bytes (UTF-8), `enquiry` that is not base64 or decodes to over 256 bytes, an attribute list of over 16 or a number outside `0...65535`, a `color_scheme` that is neither word, a cell of zero width or height or one over `2^32 - 1`. Nothing is applied. |
| `invalid` | "The parameters are missing or malformed." | params that do not decode |

The window never sends a text over the limit: it cuts `enquiry` to its first 256 bytes and
`xtversion` to at most 256 bytes without splitting a character, since both come from the user's
ghostty configuration with no limit. It shows nothing for a refusal or a failed request. It logs a
refusal with its code and message, and any other failure only as a failure, each once per
connection, and the next change or the next connection sends again.

### The `workspaces` part

A list of workspaces, in sidebar order. A field that is not marked optional is always
there, and one that is missing fails the decode of the whole part: both sides are one
version. An optional field is left out when it has no value, never written as `null`.

**Workspace**

| Field | Type | |
|---|---|---|
| `id` | UUID | |
| `name` | string | |
| `terminals` | list of terminal rows | in the order of the card |
| `git` | git state, optional | absent until the serving Mac knows it |
| `path` | string | the folder on the serving Mac, standardized (symlinks not resolved) |
| `group` | UUID, optional | the id of the group the workspace is filed under, left out for none |
| `collapsed` | bool | the card is folded in the sidebar |
| `custom_name` | bool | `name` was set by a rename, so it can be reset |

The last four are from 2.2.0. A client decodes a workspace from a 2.1.0 server, which
sends none of them, with `path` `""`, `group` nil, `collapsed` false and `custom_name`
false (`customName` in Swift). A 2.1.0 client ignores them in a 2.2.0 server's part.

**Terminal row**

| Field | Type | |
|---|---|---|
| `id` | UUID | what every method names the row by |
| `session` | string | the session to attach to with `WS /attach`. Empty when the row has none. |
| `label` | string | the resolved display name, with the live title |
| `kind` | string | `terminal` or `claude`. A string and not a closed set: a kind a client does not know is still a row. |
| `running` | bool | a job is known to run in the row. Drives the green glyph. |
| `exited` | bool | the row's program has ended. Drives the stopped look. Not the opposite of `running`: a row no job is known for is neither. |
| `needs_attention` | bool | the row rang its bell and nobody has looked |
| `job_name` | string, optional | absent when unknown. The empty string means the row's terminal has ended (`ended` in the package's `TerminalRow`). That is not `exited`, which is also true for an agent back at its shell, whose `job_name` is the shell's name. |
| `local_only` | bool, optional | the row runs but is no longer in the workspace's `wietty.json` (it was dropped from the file and kept because it was running). Written only when true, and a client reads an absent key as false. A 2.3.0 client ignores it. |
| `status` | object, optional | the summary of the row's program status: `state` (`idle`, `working`, `done`, `blocked`, `error`), and optional `kind` (`permission`, `question`, `auth`, only for `blocked`), `progress`, `app`, `title`, `msg`. `idle` is sent; the client draws nothing for it. Absent for a row with no status, and after `done` or `error` is acknowledged. A 2.0.0 client ignores the field. |

**The `agents` part** is a JSON array of the agents of the Settings menu, in menu order. Each has
`id` (UUID), `name` (the trimmed display name), `command` and `default_arguments` (a string, empty
for none). A session writes its parts in alphabetical order of their names after `hello`:
`agents`, `config`, `groups`, `jobs`, `workspaces`, and on the Unix socket `notices` and `settings`
between `jobs` and `workspaces` (`ControlSession` sorts the names, whatever order the
encoder offers them in, so a part added later is placed by its name). `groups` comes
before `workspaces` so that a client that knows management is offered, by the part's arrival, has it by the
time it holds the workspaces. A 2.0.0 client ignores the part.

**The `groups` part** is `{"groups": [{"id", "name"}], "selected": id}`: the groups in the
server's order and the one the sidebar's filter shows. `selected` is left out for "All",
and when the stored id answers to no group. A server of 2.2.0 always sends the part, also
with no groups, and a client takes its arrival as "this server can be managed". A 2.1.0
server sends none, so a client offers no management against it. A 2.1.0 client ignores
the part.

**The `config` part** (2.4.0) is a JSON array with one entry per workspace of the `workspaces`
part, in its order. It says what each workspace's `wietty.json` holds as the serving Mac applies it,
never what the file says now, so the definitions are empty for a file that was never applied.
Every field but `error` is always written:

| Field | Type | |
|---|---|---|
| `workspace` | UUID | the workspace's id |
| `sync` | bool | the file exists, so edits are written to it |
| `changed` | bool | the file on disk differs from what was last applied or written |
| `pending` | list of strings | the command lines that wait for approval, empty when none do |
| `error` | string, optional | why the file could not be read, left out when it could |
| `shell_init` | list of strings | the workspace wide lines, as in the file |
| `processes` | list | sorted by name: `name` beside the fields of a process (`command`, `kind`, `stop`, `status`, `auto_start`, `auto_restart`, `restart_when_changed`, `env`, `allow_empty_vars`, `shell_init`), the defaults left out as in the file, `kind` always there |
| `tests` | list | sorted by name: `name`, `command` and the optional `env`, `allow_empty_vars`, `shell_init` |
| `checks` | list | sorted by name: `name`, `command` and the optional `message` and `watch` |
| `agents` | list | the agent rows in row order: `row` (the row's id), `slot`, `type` (the line the row runs, `claude` for the default), `prefix`, `fixed_naming` |
| `terminals` | list | the terminal rows in row order: `row` and `slot` |

The `slot` of a row is what the file names it by, and differs from the `label` of the
`workspaces` part, which is the display name with a live title or a rename. The part is as
large as the slots, commands and environments of the workspaces: 12 workspaces of 3
processes, 4 tests, 2 checks and 2 rows come to about 11 KB, and one workspace of 50
processes with 4 KiB of environment each to about 225 KB. A 2.3.0 client ignores the part,
and a 2.4.0 client of a server that sends none offers nothing of config.

**The `jobs` part** (2.3.0) is a JSON array with one entry per workspace of the
`workspaces` part, in its order: `{"workspace": id, "processes": [...], "tests": [...],
"checks": [...]}`, each list a list of job rows sorted by name. A workspace whose
`wietty.json` is not approved, or that has none, has three empty lists. A job row:

| Field | Type | |
|---|---|---|
| `name` | string | the definition's key in `wietty.json` |
| `state` | string | `idle`, `starting`, `running`, `stopping`, `finished`, `failed` or `orphaned` (its definition removed while it runs). An orphan can be stopped, killed and have its log cleared, but not started or restarted, because its command is no longer in `wietty.json`, and it never restarts itself (no `auto_restart`, no restart asked before it became an orphan). When it stops it leaves the list at once, without waiting for the file to be read again; a definition of the same name that comes back while it still runs makes it an ordinary running process again. A client reads a state it does not know as `idle`. |
| `exit_code` | integer, optional | only with `failed`. `-1` for a launch that was blocked or refused. |
| `kind` | string, optional | processes only: `long_running`, `daemon` or `short_running` |
| `log_end` | integer | the number after the last line of the job's log (see "Jobs and logs"). A change of it alone is sent at most four times a second, the last one included (see "State"). |
| `action_needed` | bool, optional | checks only, left out before a first run |
| `message` | string, optional | checks only, with `action_needed`: the definition's message |
| `detail` | string, optional | checks only, with `action_needed`: the end of the last run's log, its last 100 lines cut to at most 16 KiB of UTF-8, trimmed. Left out when it is empty (a check that printed nothing). |

A 2.2.0 client ignores the part.

**Git state**

| Field | Type | |
|---|---|---|
| `branch` | string | |
| `ahead`, `behind` | integer | against the upstream |
| `has_upstream` | bool | |
| `upstream_ref` | string, optional | the name of the upstream branch |
| `has_base` | bool | |
| `base_ref` | string, optional | the name of the base branch |
| `base_ahead`, `base_behind` | integer | against the base. 0 when `has_base` is false. |
| `uncommitted` | integer | the number of files with changes |
| `issue_number` | integer, optional | |
| `issue_url` | string, optional | a string, so that one a client cannot read as a URL costs the link and not the part |
| `pr_number` | integer, optional | |
| `pr_url` | string, optional | as `issue_url` |
| `checks` | object, optional | `passing`, `failing`, `cancelled`, `skipped`, `pending` (integers) and `summary` (a line worded by the serving Mac, shown as it is) |

**The `settings` part** (2.5.0) is one JSON object with the server's settings, as its Settings
window shows them. Only a connection on the Unix socket (`LocalControlServer`) is sent it. A
`WS /control` connection never is, at connect or later, and a change of a setting alone writes
nothing to it, so a client takes the part's arrival as "this is this Mac's own window and its
settings can be shown and changed". Every field but those marked optional is always written. A
part that is left out is not `null`: an optional that is nil is not in the JSON.

| Field | Type | Notes |
|---|---|---|
| `scrollback_lines` | integer | lines of history each terminal's screen model keeps |
| `check_intervals` | object | `fast`, `normal` and `slow` (integers, seconds) |
| `notification_source` | string | `osc-9-777` or `osc-7501` |
| `remote` | object | `enabled` (bool), `port` (integer) and optional `error` (string), the reason the remote server did not start |
| `mcp` | object | `port` (integer, the configured one), `status` (`stopped`, `starting`, `running` or `failed`), optional `status_port` (integer, the port the status speaks of, left out for `stopped`) and optional `message` (string, the reason of `failed`) |
| `server` | object, optional | who serves: `build` (string, the build identity of the running server) and optional `setup_error` (string, why no terminal can be opened, from the core's setup). Fixed for the life of the server, so it never changes the part. Absent from a server before 2.8.0 and from a core that was given no identity |

The remote access token is not in the part, and neither is the URL that holds it.

This app's Settings page and its status bar draw the part from the local section's store:
each server field shows its value and sends `settings.update` with its one key, the MCP
status and Restart are the part's `mcp` and `settings.restart_mcp`, and the Remote tab's URL
is the answer to `settings.remote_access`, kept in the page's own state. Its Agents tab
lists the same store's `agents` part and sends `agent.create`, `agent.update` (with all three
fields), `agent.move` (one, on the drop of a drag) and `agent.delete` on it (see
`docs/AsciiScreens/SettingsView.md`).

**The `notices` part** (2.6.0) is a JSON array of the server's open notices: the failures it
reports that nobody waits for (such as a settings file that could not be read at launch, or a save that
failed with no request to answer). Only a connection on the Unix socket (`LocalControlServer`)
is sent it, by the rule the `settings` part follows: a `WS /control` connection never is, at
connect or later, and a notice raised or dismissed writes nothing to it.

```json
[{"id": "6F1C…", "message": "Could not save settings: …"}]
```

| Field | Type | Notes |
|---|---|---|
| `id` | UUID | made by the server when the notice is raised, and what `notice.dismiss` names |
| `message` | string | the sentence, in the server's own words, as the alert shows it |

The list is in the order the notices were raised, oldest first, and holds at most 20 (raising
one more drops the oldest). With no notice open it is sent as `[]`. The part is encoded only when
the list changes, so a logging process or a live title encodes nothing of it. Nothing is
persisted: a notice lives as long as the serving process. A 2.5.0 client ignores the part, and
a 2.6.0 client of an older server gets none, so it has no notices to show (`supportsNotices`).

### Errors

An `error` has a `code` and a `message`. The message is a sentence a person can read
and safe to show.

| Code | From | Meaning |
|---|---|---|
| `not-found` | server | no workspace, group or row has that id, no job has that name, no log subscription has that id, or no agent has that id |
| `invalid` | server | params that are missing or malformed, or a request the server refuses as it stands: see each method's errors above. Also a message that could not be read (also one that is too large) |
| `failed` | server | the server could not do what was asked (a save, a read, a terminal that is not running, a store that refused). The message is the server's own sentence. |
| `unknown-method` | server | a method the server does not have, or one of the ten local only methods (the seven of "Settings and agents", `notice.dismiss`, `terminal.set_profile` and `server.stop`) asked over a WebSocket |
| `timeout` | client | no response within the request timeout |
| `connection-lost` | client | the link closed before the response, or there is none |
| `invalid` | client | a request too large to send, or an answer that could not be read |

A failure goes back to the client that asked and nowhere else. It does not reach the
alert of the Mac that serves. A `failed` answer is also logged there, under the
`control` category.

What `workspace.create` leaves behind is state and not a failure: a folder that holds a
`wietty.json` is reconciled with it, so a file that cannot be read is that workspace's
`error` in the `config` part, and command lines nobody approved are its `pending`. The
client that asked is answered success with `needs_approval`, and every client sees the
lines and can approve them (`config.approve`). Neither is raised as a notice.

Known limit: a save that fails is not a failure of the request. When an action (an
open or a close, for one) did what was asked and the serving Mac then cannot write its settings file, or
the workspace's `wietty.json`, the client is answered success, and the sentence is raised
as one of the serving Mac's notices (`ServerNotices`, owned by `ProjectStore`), which are
sent to its window as the `notices` part. The window shows them in its alert one at a time,
the oldest first, and its OK sends `notice.dismiss` for the notice shown. A dismissal the server never
received leaves the notice open on the server, where it still counts toward the 20, while that
window keeps it hidden.

A version mismatch is not an error response but the handshake above.

### Messages that are no message

A frame the server cannot read as a message does not close a live connection. With a
request id that can still be read from it, it is answered `invalid`. Without one it is
logged and ignored. Before `hello` any such frame closes the connection.

A message above 4 MiB is no message:

- **On the WebSocket** a text above 4 MiB and up to 8 MiB is treated like any other
  text that is no message: answered `invalid` when its id can be read, which costs a
  parse of the whole text off the main actor. A frame or a message above 8 MiB
  (`RemoteServer.maxInboundFrame`) makes the server close the socket with 1009.
- **On the Unix socket** a frame whose JSON is above 4 MiB is skipped unread, so no
  id is read from it, and it is ignored. A frame above 64 MiB ends the connection:
  no client writes one, so it is taken for a lost frame boundary.

### Limits

| Limit | Value | What happens beyond it |
|---|---|---|
| A message | 4 MiB (`ControlProtocol.maxMessageSize`) | From a client: see above. From the server: never sent. The package's links do not send a larger one, and `WorkspaceStore` throws `invalid` for a request that large before it sends. |
| A frame on the Unix socket | 64 MiB | the connection is ended |
| A frame on the WebSocket | 8 MiB | the socket is closed with 1009 |
| Requests waiting behind a handler that suspends | 64 per connection, the one being handled not counted | the connection is closed, with no answer to any of them |
| Messages waiting to be written | 1024 per connection (`LocalControlServer.maxMessagesWaiting`, on both transports) | the connection is ended. This is what becomes of a client that asks fast and reads no answer. |
| A write that makes no progress | 5 seconds | the connection is ended. Responses are not dropped before that. |
| A ping with no answer, on the WebSocket | the server pings every 30 seconds | a client that has not answered one ping when the next is due is closed with 1001 |
| A request with no response | 15 seconds, on the client | the request throws `timeout`, and the client drops the link. Known limit: the client's link sends no ping of its own, on either transport, so a server that vanished or is stuck is noticed only this way. Until a request is made, the section keeps showing the state it was last sent |
| The handshake | 15 seconds, on the client | the client drops the link |
| Connections on the Unix socket | 256 | one more is closed at its accept |
| Events waiting to be written | 256 per connection | An event waits behind state in flight, a held response, earlier events, or the 256 already handed to the transport and not yet drained. Beyond 256 waiting, the oldest waiting event is dropped and logged. Events are not coalesced and state stays complete, so a client loses an event and never a fact. A response is never dropped. |
| An event | 4 MiB, as a message | not sent, with a fault logged (a notification's title and body are the program's) |
| A `log` message | under 1 MiB (`ControlProtocol.maxLogMessageSize`) | the log goes out in as many messages as it takes. A single line larger than that is sent alone. |
| `log` messages waiting to be written | one round, at most one per subscription | the next round waits for the transport to drain, newer output merging into it |
| Log subscriptions | 8 per connection (`ControlProtocol.maxLogSubscriptions`) | a ninth `log.subscribe` answers `invalid` |

"No progress" is measured where the transport can see it. On the Unix socket it is
the socket's send timeout: no byte accepted for five seconds. On the WebSocket the
server writes one frame of at most 32 KiB at a time and the next only when the
kernel has taken the one before, and a frame the kernel has not taken whole within
five seconds ends the connection. A client that reads slowly but steadily keeps its
connection on the Unix socket, and on the WebSocket as long as it takes about 6 KiB
a second. This holds for a client that is sent one part and nothing after it as
well. On both transports "written" means taken by the kernel, and what the kernel
has taken is not timed.

After the server ends a connection for one of these, the client sees a lost
connection: every request it had out fails with `connection-lost`, and the store
connects again.

**What a client does after a drop.** `WorkspaceStore` keeps the workspaces it had,
fails the requests in flight and asks `GET /api/hello` why.

| Answer | The store is | Retry |
|---|---|---|
| 401 | unauthorized | no, until the token is corrected |
| 404 | incompatible, with server version 0: a server from before the channel | no |
| anything else, or none | unreachable | after 2 seconds, for as long as it takes |

A local store has no probe: it is unreachable at once and tries again. It stays `unreachable`
through every retry until a handshake completes (wietty-shared 2.8.1), and never shows
`connecting` while it waits for the next attempt.

The token is in the URL of the WebSocket and of the probe and nowhere else. No log
line and no error text of either side carries it. CFNetwork itself logs the URL of a
handshake that failed.

## Controlling side: connecting to another instance

Any Wietty instance can add one or more other instances as remote
connections and drive them from its own sidebar, without opening a browser.

The controlling side lives in the [wietty-shared](https://github.com/kloostermanw/wietty-shared)
package, so the macOS app and the iPadOS client decode the same wire format with
the same code. This app keeps the entire served side, and draws another Mac's
workspaces from the package's own models (`Workspace`, `TerminalRow`,
`GitState`), which is what `WorkspaceCardView` takes, with no mapping in
between. The served side consumes
the package too, for the message type of a terminal stream (`StreamMessage`),
so the core target links it as well as the app.

From this version on, this app as a client speaks the control channel only. A
Mac that does not serve it (one from before the channel) cannot be driven from
here: its section says that it is incompatible and which Mac to update.

### Setting up a connection

The "Remote" tab of Settings has a "Remote connections" section, below "Remote
access (experimental)". It lists the connections already added
(`RemoteConnectionsStore`), each row showing the connection's name and
`host:port` with edit and delete buttons, and below the list a form to add a
new one (name, host, port, token). The token here is the same shared token
shown on the other Mac's "Remote access (experimental)" Settings section.
`RemoteConnectionsStore` splits persistence: name, host, and port are stored
in `UserDefaults`, while each connection's token goes to the Keychain via a
`SecretStore` (`KeychainSecretStore` in production, an in-memory stand-in in
tests), keyed by the connection's id, so tokens are never written to disk in
plaintext. Every add, edit, or delete immediately starts or stops the
matching `WorkspaceStore` (`WorkspaceStoresController.sync()`); there
is no separate "connect" step.

A connection can be added, edited (name, host, port, token), or removed. The
workspaces it exposes are managed through its store: a card of a Mac that manages
(one that sends a `groups` part) can be renamed, given back its own name, put in a
group, moved, collapsed and removed, as a card of this Mac can (see "Remote
actions"). A card of a Mac of 2.1.0 offers none of that.

### The grouped sidebar

The sidebar is grouped into collapsible sections: one "Local" section, and
one section per remote connection, each titled with the connection's name.
Every section starts with a `SidebarSectionHeaderView` (a title, a collapse
chevron, the group picker, and trailing icon buttons); collapsing a section
persists across launches. The Local header has the `+` (where its store manages) and is titled only while
there is a connection to tell it apart from (untitled, it holds the group picker
and the `+`): refreshing git status is in the bar above the sidebar. Each remote
section's buttons are the `+` (where that Mac manages), reconnect for the control channel
(`store.stop(); store.start()`) and remove that connection from Settings.

The group picker is in the header of every section whose Mac manages (a `groups`
part arrived): a menu labelled with the selected group, listing All and that Mac's
groups, with Manage groups… under them. Choosing one sends `group.select` to that
Mac, and the section shows only the workspaces of the group its state selects, so
the selection is that Mac's and every client of it sees the same filter (D3 of the
workspaces and groups design). Manage groups… opens a sheet that makes, renames,
deletes and drags that Mac's groups, each change one of the `group.*` methods
(`docs/AsciiScreens/ManageGroupsSheet.md`). A section of a Mac of 2.1.0 has no
picker and no filter. The app menu's Group submenu does the same for this Mac's
section.

While a remote connection is not `.connected`, its section shows a short status
line instead of workspace cards (`WorkspaceSectionView.statusText`):

| State | Line |
|---|---|
| `.connecting` | "Connecting…" |
| `.unreachable` | "Unreachable. Retrying…" |
| `.unauthorized` | "Unauthorized: check the connection's token." |
| `.incompatible(server: 0, client: 1)` | "Incompatible: NAME has no control channel, and this Mac speaks version 1 of it. Update Wietty on NAME." |
| `.incompatible(server: 3, client: 1)` | "Incompatible: NAME speaks version 3 of the control channel, and this Mac version 1. Update Wietty on this Mac." |
| `.incompatible(server: 1, client: 2)` | "Incompatible: NAME speaks version 1 of the control channel, and this Mac version 2. Update Wietty on NAME." |

NAME is the connection's name. Version 0 stands for a server with no control
channel at all. The side with the lower version is the one to update.
`.unauthorized` and `.incompatible` are final until the header's Reconnect is
pressed or the connection is edited. Once connected, its workspaces render with
the same `WorkspaceCardView` used for local projects, fed from the store's
`workspaces` as they are. A remote card therefore shows what a local one shows
of git: the uncommitted count, and the two ahead and behind rows under the
names of the refs they are counted against (`upstream_ref`, `base_ref`). A
remote section whose Mac manages has the drag to reorder and the drop zone the
Local section has: a drop is one `workspace.move`.

A card's collapse is the serving Mac's, shared by every viewer: the card draws
the workspace's `collapsed`, and its chevron sends `workspace.set_collapsed` with
the opposite, drawing nothing ahead of the state that answers. Only a section's
own collapse is a preference of the Mac doing the viewing, kept in
`SectionCollapseState`. A card of a Mac of 2.1.0 is drawn expanded, with no chevron. A card
dropped on a section whose store does not have its workspace (one dragged from
another section) is refused, and nothing is sent.

Each remote section is a `WorkspaceSectionView` on its connection's
`WorkspaceStore`. The store and `WorkspaceStoresController` are `@Observable`,
so the section reads the store's `state` and `workspaces` in its body and is
drawn again for every state the store is sent. A state replaces the whole list,
also when only a title changed, so each card is built to stay as it is through
that: it is compared on what does not tick, and its rows read their live values
from the store themselves (see `docs/AsciiScreens/WorkspaceCardView.md`).

### Remote actions

A remote workspace card supports exactly the actions the control channel has a
method for: open a new terminal, open a new claude session, open an agent of that
Mac, tap a row (which activates it first, see below), stop a row, restart a row,
close a row, rename a row, and type text into a row. A running row therefore has the
three buttons a local row has: stop, restart and delete. Where the serving Mac
manages, the card also offers Rename workspace…, Reset name (for a workspace with
`custom_name`), a Group submenu (the groups, None, New group…) and Remove, which
asks first with the workspace's name and the number of its running terminals; each
is one of the methods above, and a failure shows under the section's header with
the server's words, a `not-found` excepted. A workspace is added through the `+` of a
section's header, which opens `DirectoryBrowserView` on a `DirectoryBrowserModel` of that
section's store: the folders it lists are the serving Mac's own, read with `fs.list`
(this Mac's included, so the app uses no open panel), and a chosen folder is one
`workspace.create`. A client holding the token may do all of it (see "Known exposure"
above), and a Mac of 2.1.0, which has no `groups` part, offers neither the `+` nor any
other management. An action with no method
(remove a terminal) does not exist in a remote section, and the card offers no item for it.
Where the serving Mac sends a `config` part (2.4.0), the card also has the config
markers (the ⟳ that applies a changed file, the approval marker that opens the approval
sheet, the read error), Enable config sync while sync is off, and Edit workspace…, whose
page in this Mac's pane edits that Mac's `wietty.json` with the `config.*` methods (see
"Config"): shell init, agents, terminals, processes, tests and checks, Allow for lines
that wait, and Enable config sync. It is the same page as for a workspace of this Mac,
sending the same requests on the section's store, and a refusal shows under the
section's header and on top of the page with the server's words. A Mac of 2.3.0 sends no
`config` part, and its cards offer none of it. "Remove" is
not in any row menu, local or remote: a row of the config is deleted on the
workspace's Edit page, and a row's context menu closes it.

A row of another Mac draws the status glyph the serving Mac computed (`TerminalRow.status`),
as a local row does. The "Claude" item of a card is offered exactly when that section's
agent list is empty, and then no agent submenus are; with a list, the card offers
"Add Agent" with that Mac's agents. This holds for the Local section and a remote one
alike. A prompt template reaches the selected row of any section through
`terminal.send`, rendered by the Mac the template belongs to: each Mac uses its own
template files and only the text crosses the wire.

Every action is awaited (`SectionActions.requests`, on the nine requests of
`WorkspaceStore`), and names its row or its workspace by id, never by a session.

- **Busy.** While an action of a connection is awaited, that connection's cards
  are disabled and its header shows a small spinner (`SectionBusy`). The scope
  is the connection: another connection's section and the Local section stay
  usable, and the header's Reconnect and Remove stay enabled, which is the way
  out of a Mac that does not answer. A second press while one is awaited is not
  started and sends nothing. That is also what holds a second Restart, from the
  sidebar or from the pane's stopped screen.
- **Failure.** An action that fails throws a `ControlError`, and the window
  shows it in its one alert (`ActionAlert`), the same one a local failure is
  shown in. The title says what was tried and on which connection ("Could not
  restart the terminal on Studio"), and the text is the reason as it was given:
  the serving Mac's own words for `not-found`, `invalid`, `failed` and
  `unknown-method`, and the store's for `timeout` ("The request got no answer
  in time.") and `connection-lost`. A failure of one of these nine requests is never written under
  the section. The other requests of a section (managing its workspaces, its config and its jobs)
  say a refusal under its header instead, and raise no alert. Nothing is shown for a failure the
  user caused: an action under way when
  its connection was removed or edited, or when Reconnect was pressed.
- **No answer.** A request with no answer in 15 seconds fails with `timeout`,
  and the store then drops its connection and connects again, so the section
  shows "Connecting…" for a moment after such an alert.

Stop ends the row's program on the serving instance and keeps its row, where
close removes the row too. A row is offered stop while its `running` is true,
as a local row is.

A tap on a row asks the serving instance to activate it
(`WorkspaceStore.activate(terminal:)`), which opens a session when the row has
none. What the tap selects is the row, never a session: a row with a running
session is put in the pane at once and the activation is sent after it, and any
other row is selected when its activation has answered, unless the user has put
something else in the pane while the answer was awaited. The pane then attaches
to the session the row has in the connection's state, which arrives before the
answer does, so a revived row is shown on its new session and never on the one
that just died. A restart selects nothing: a row on screen stays selected and
the pane shows its new session from the state, and a row that is not on screen
is restarted where it is. An activation or a restart whose answer names no
session is a failure like any other and is shown in the alert.

Opening a terminal or a claude session from a remote card selects the row the
answer names, unless the user has put something else in the pane while the
answer was awaited.

The Local section follows the same rules through the same code, on its own
store. Two things differ. While one of its actions is awaited the whole sidebar
is disabled, not that section alone. And a row of this Mac that is selected
becomes the local selection and takes away whatever covers the terminal
(Settings, a log, a row of another Mac), where a row of another Mac is itself
such a cover. See "Where an attached session is drawn" below and
`docs/terminal.md`, "The sockets, and what they cost".

### A client from before the control channel

Until phase 4 of issue #84 a client read the workspace list from a snapshot the
server pushed over `WS /control` (with no `protocol` in the query) and from
`GET /api/workspaces`, and acted through six `POST` routes
(`/api/workspaces/{id}/terminal`, `/api/workspaces/{id}/claude`,
`/api/terminals/{ref_id}/activate`, `/api/sessions/{sid}/restart`,
`/api/sessions/{sid}/stop`, `/api/sessions/{sid}/close`). This Mac serves none of
them. What such a client meets:

| It asks | It gets |
|---|---|
| `WS /control` with no `protocol` | the upgrade, then an ordinary close (1000) with no message |
| `GET /api/workspaces`, or one of the six `POST` routes | 404, with a good token or a wrong one, as for any path the server does not have |
| `WS /attach` with `protocol=2` | the terminal stream, as before |

A client built on the store of the package's 1.x releases
(`RemoteWorkspaceStore`) reads the close as a dropped connection and asks
`GET /api/workspaces` why. It takes the 404 for a host it cannot reach, so it
shows this Mac as unreachable and tries again about every two seconds. Nothing
on this Mac tells it more: the remedy is to update the client.
A wrong token is no longer told apart by such a client either, since the route
that answered 401 to it is gone. `GET /api/hello` is what answers 401 now.

### The server's routes

Every route of `RemoteServer.swift`. All but the page and its two files are token
gated (`?token=...`).

- `GET /`: the browser page (`remote_index.html`).
- `GET /vendor/xterm.js`, `GET /vendor/xterm.css`: the page's terminal.
- `GET /api/sessions`: the session list the browser page shows, one entry per
  workspace with its sessions. 401 for a wrong token.
- `GET /api/hello`: `{"protocol":1}`, the control channel's version. The probe of a
  client of that channel (see "The control channel", "Transports"). 401 for a wrong
  token.
- `WS /control?protocol=1`: the control channel.
- `WS /attach`: the live terminal stream, protocol version 2 (see "The
  terminal stream (protocol version 2)" above), also consumed by the native
  clients, described next.

The browser page uses the first three and `WS /attach`, and nothing of the control
channel. No route moves the pane of the Mac that serves: the methods of the control
channel ask nobody to show anything, and the one event that does, `show_terminal`, is
MCP's and goes to the Unix socket only (`docs/mcp.md`, "`select_process` and the Mac's
pane").

### Where an attached session is drawn

A tapped remote row is drawn in the main window's pane, by a libghostty surface
of this Mac, the same renderer as the local terminals. The surface's helper
connects to a `TerminalBridge` of its own, whose link (`RemoteSocketLink`) is a
`WS /attach` connection to the other Mac through the package's
`TerminalStreamConnection` with `resize` mode `reflow`. A remote session lands
beside the sidebar with no second window and no tab bar, and its sidebar row is
marked the same way a local one is. One terminal is on screen at a time, local or
remote, and `PaneSelection` is what decides which. The pieces, and how they hold
together, are in `docs/terminal.md`, "A terminal on another Mac"; what the pane
draws in each state is in `docs/AsciiScreens/TerminalPaneView.md`.

Only the session on screen holds a connection, a bridge and a surface: switching
away destroys all three, and coming back makes new ones and attaches again.
Nothing is lost by that beyond what the server's screen model no longer holds,
because the server sends a snapshot of the history it keeps (its
`scrollback-lines` setting, in lines) and the screen on every attach. This Mac
keeps as much of that history as its own Ghostty `scrollback-limit` (in bytes)
allows; Wietty writes neither Mac's `scrollback-limit`. The font, theme and
padding are this Mac's too.

**Sizing.** Showing a session claims nothing: the pane shows the grid in force,
with a margin or clipped, until the user acts in it (a key, a press of a mouse
button, a paste or a drop), the rule the iPad follows. Then it claims its own
grid, as the serving Mac's pane does. A snapshot is held on this Mac until the
surface's terminal has the grid of the `resize` before it: the pane asks it with
`CSI 18 t` and takes the answer (`ESC [ 8 ; rows ; cols t`) out of the input, so
it never reaches the other Mac, and passes the snapshot after 1 second whatever
happens. A pane that owns the grid shows its own size and passes the snapshot at
once.

**A lost connection** is made again by itself on the same surface: at once, then
after 0.25 s doubling to 5 s, for 2 minutes from the loss, then only the
"Reconnect" button. The doubling and the 2 minutes start over only after a link
stayed live for 10 seconds, and an attempt with no snapshot within 15 seconds
counts as lost. Meanwhile a bar over the top of the surface says so, and the
last screen stays. A wrong token arrives as a lost connection too, because the
server refuses the HTTP upgrade and the package cannot see the status, so it is
retried. Input typed while there is no link is dropped.

**A session that ends** while it is on screen gets the stopped screen a local
terminal gets: "Terminal stopped" (or "Agent stopped" for an agent row) and a
Restart button, in place of the surface. Restart sends `terminal.restart` for the
row on the control channel, as the row's own restart button does. The serving
Mac closes the session and opens a new one for the same row, so the row keeps
its id and gets a new session id.

**The Mac selects a row, not a session.** A remote selection is the connection's
id and the row's id (`RowAddress`). The pane's view (`TerminalPaneView`) reads the
row's session from the connection's last state each time it is drawn and shows
that session, so when a pushed state gives the row another session the pane
shows the replacement, with nothing else involved. That holds for a restart from
the stopped screen, from the sidebar row, from another viewer and on the serving
Mac itself. A row that has no session shows the stopped screen with Restart,
which starts it. A session stopped from its sidebar row, by any viewer or on the
serving Mac, ends on the stopped screen too, and its row is still there, so the
screen has its Restart.

A row that is gone from the state (closed, by anyone) hands the pane to another
row (`SelectionAfterRemoval`): the nearest row below it in its workspace that
has a running session, then the nearest above, then the first such row of the
connection, and with none of those nothing, which puts the local terminal back.
A running session means `running` is true and `session` is not empty. Nothing is
decided while the connection is not connected: its store keeps the last state
through a drop, and a store that replaces an edited connection's starts empty,
so the selection stays and the pane stays on the session the row last had. The
first state after the connection is back decides.

Tapping a row with a running session selects it at once and sends
`terminal.activate` after it. Tapping any other row awaits `terminal.activate`
and selects the row when it has answered, and `terminal.open` selects the row its
answer names, both unless the user has selected something else meanwhile.

A restart is awaited, and its connection's section is busy until it answers, so
a second press (on the stopped screen
or on the sidebar row) is not started. A refusal,
and a serving Wietty that is too old or newer, show a message that fills the
pane, and nothing is retried.

**Known limits.** A live link that goes silent (the other Mac asleep, Wi-Fi gone
without a close) shows no bar until a send fails or TCP gives up, because nothing
watches a live link. A helper that never connects reads as "Connection lost.
Reconnecting…", although the fault is on this Mac. A snapshot that takes longer
than 15 seconds to arrive (a long history over a slow link) times out every
attempt. A grid the surface cannot take (beyond the view's texture bound) holds
every snapshot for the full second. Claims made while no real link is current
are dropped, never sent later. The others, with their causes, are in
`docs/terminal.md`, "Limitations, each with its cause".

**What the other Mac's program cannot do here.** It can neither set nor read this
Mac's clipboard (`OSC 52`): the surface runs under `clipboard-read = deny` and
`clipboard-write = deny`. Its titles, bells and desktop notifications are dropped by
the surface (bells and notifications arrive through the control channel, below), and so
is a close request while its helper lives. One whose helper exited fails the pane. The host handles no link action, so a link is not opened from the pane
(whether libghostty opens a URL by itself when the host leaves that action
unhandled is not verified). What the user does, select and copy, paste and
drop a file, works as in a local terminal. The program's queries are answered by
the serving Mac's own model of the terminal. This surface still answers the ones it
sees, as every viewer does, and the serving Mac drops every viewer's answer from its
input, so the program reads one answer, its model's (`ViewerAnswerFilter`,
`docs/terminal.md`, "Viewers are silent"). A serving Mac on an older build still
gets this surface's answer too (issue 91).

A session that rings the bell on a connected Mac, or whose program asks for a desktop
notification (`OSC 9`, `OSC 777`), also posts a notification here. That Mac's model
reports it, and its core sends it to every connection as an event of the control
channel (`bell`, `notification`, "Events" above), which the connection's store yields
and `ControlEventRouter` posts as it posts one of this Mac. Nothing is diffed, and a
reconnect replays no event, so it announces nothing again. `docs/notifications.md`,
"One path for every section", covers the rest.

A connection removed while one of its terminals is still on screen never
reconnects it. The pane goes back to the local terminal
(`PaneRouter.connectionsChanged`), because a remote row removed with its
connection leaves nothing in the sidebar to click out of a placeholder with. The
"Connection removed" placeholder of `RightTerminalView` covers only the frame
between the store changing and the pane going back.

## Ports

Two servers run on separate ports, each configurable on its own tab of Settings
(the MCP port on "MCP", the remote terminal port on "Remote"):

- MCP server: `127.0.0.1:7433` (loopback only).
- LAN remote terminal and control API: `0.0.0.0:7434` (reachable on the local
  network).

Ports are clamped to the range 1024 to 65535 and persisted. Changing a port
restarts the affected server.

## Security

The security posture is deliberately minimal, for a trusted home or office
wifi, on both the served and controlling side:

- Opt in, off by default.
- A shared token is required on every API request and on every WebSocket
  handshake (`/attach` and `/control`), whether the caller is a browser or
  another Wietty instance. A missing or wrong token is rejected. Only the page
  and its two script and style files are served without it. The
  token is generated on first use and kept in the settings directory, in
  `remote-token` beside `config` (`RemoteAccessToken`), a file of mode 0600
  that only the user can read. It is read once per run and never logged. A
  launch that finds no file takes, once, the token older builds kept in
  `UserDefaults` (`wietty.remote.token`) and writes it to the file, leaving
  the old value in place for an older build. A server whose settings
  directory was moved (`WIETTY_CONFIG_DIR`) reads no `UserDefaults` at all, so
  it generates a token of its own and never takes over the installed Wietty's.
  A file that cannot be written leaves the token for that run only, and the
  server says "Could not save the remote access token." as a notice. A file
  that is there but cannot be read (no permission, an I/O error) is never
  replaced, since it may hold the token every paired device has: the run uses
  a token in memory only (the old `UserDefaults` one where it may be read, else
  a new one) and raises the same notice. A file whose content is not a token
  (anything but 32 hex digits) is replaced, by the old `UserDefaults` token
  where it may be read and is one, else by a new one, and so is an old
  `UserDefaults` value that is not one. A file readable by anyone but the user
  is narrowed to mode 0600 when it is read. A remote connection stores its own
  copy of the target instance's token.
- Traffic is plain HTTP and WebSocket on the LAN. It is not encrypted, for
  either the browser client or instance to instance control traffic.

Accepted risk: on a shared or hostile network, screen contents, keystrokes,
and workspace state travel unencrypted, and the token can be observed by an
on path attacker. Use these features only on networks you trust; the
Settings UI states this. TLS and internet (WAN) access are future work, as
is Bonjour discovery.

The control channel's Unix socket takes no token either, and is guarded the same
way as the local socket of the terminal stream described next: every process this
user runs can connect to it, list the workspaces and open, stop or close a terminal.
MCP on loopback already gives the same user as much of that.

Since 2.5.0 such a process can also change the server's settings (remote access on or
off, its port, the MCP port) and the agent list, and ask `settings.remote_access` for
the URL that holds the token. MCP gives none of that. It is no new power over the
user's data: the same user can already read the token from `remote-token` in the settings
directory and rewrite the settings file. A WebSocket connection can do none of it, whatever token it
holds: those seven methods are answered `unknown-method` there.

Since 2.6.0 such a process can also read the server's notices (the `notices` part) and
dismiss one (`notice.dismiss`). Both are for the local socket only, like the settings: a
WebSocket connection is never sent the part and is answered `unknown-method` to the method.
A notice's sentence never holds the remote access token.

Since 2.7.0 such a process can also set the terminal profile (`terminal.set_profile`), which
changes what every terminal of this Mac answers a program that asks about its colours and
attributes. Local only too: a WebSocket connection is answered `unknown-method`.

Since 2.8.0 such a process can also stop the server (`server.stop`), which ends every
terminal and every managed process, test and check of this Mac. `pkill -x wietty-server`
gives the same user as much. Local only too: a WebSocket connection is answered
`unknown-method`.

The serving Mac's own panes use the local socket, which takes no token. It is
reachable only by this user: its file has mode 0600 and the server closes any
peer of another user before reading a byte. Every process this user runs can
connect to it and read or type into any terminal whose session id it knows.
That is new with the local socket. Before it, each terminal had a socket of
its own that took exactly one client, its surface's helper, and closed a
second. Two things narrowed at the same time: the children the server spawns no
longer inherit its open descriptors (and the helper, which libghostty
spawns in the app, closes the ones it inherited as its first act), and the helper's
arguments, which any process can read, no longer carry part of the session id,
because a bridge's socket is named by the app's pid and a sequence number.
