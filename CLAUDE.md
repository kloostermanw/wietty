# Wietty

The macOS app: a workspace manager with its own terminal, which also **serves** the LAN remote
protocol and consumes it as a client.

## Project
This app is one of three repositories. The wire format of the LAN remote protocol is defined once,
in `wietty-shared`, so a protocol change must not be applied twice.

|name          | target  | github                                        | path                  |
|--------------|---------|-----------------------------------------------|-----------------------|
|wietty        | mac os  | https://github.com/kloostermanw/wietty        | ~/repos/wietty        |
|wietty-ios    | ipad os | https://github.com/kloostermanw/wietty-ios    | ~/repos/wietty-ios    |
|wietty-shared | library | https://github.com/kloostermanw/wietty-shared | ~/repos/wietty-shared |

Which side of the remote protocol lives where decides which repo a bug belongs in:

- **Served side, only here.** `RemoteServer`, `LocalStreamServer`,
  `RemoteAccessToken`, the control channel (`ControlDispatcher`, which also manages the workspaces
  and groups, answers `fs.list` through `DirectoryLister` and acts on processes, tests and checks
  (the `job.*` methods) and edits a workspace's `wietty.json`, turns its sync on and approves its
  pending lines (the ten `config.*` methods, through `ProjectStore`'s throwing config mutators,
  which write the file before an edit takes effect, with each `ConfigEditError` mapped to an error
  code in one place; `config.approve` approves only lines that are pending) and changes the server's
  settings and agent list (the seven `settings.update`, `settings.restart_mcp`,
  `settings.remote_access` and `agent.*` methods, served to a session of `LocalControlServer`
  only and answered `unknown-method` to any WebSocket session, as a method that does not exist,
  through `ProjectStore`'s throwing mutators, which save before they keep, with each
  `SettingsEditError` mapped to a code in one place; `settings.remote_access` is the only
  message that carries the remote access token) and dismisses one of the server's notices
  (`notice.dismiss`, local only in the same way, answering `{}` also for an id that is not open)
  and takes the terminal profile from this Mac's window (`terminal.set_profile`, local only in
  the same way: `TerminalProfile(settings:)` refuses a value with a `TerminalProfileRefusal`,
  answered `invalid`, and `onTerminalProfile` hands the profile to `TerminalProfileKeeper`,
  which applies it to every open model and saves it as `terminal-profile.json` in the settings
  directory, raising a notice for a save that failed; the stack starts with that file's
  profile, so a server with no window attached answers with the last one a window sent)
  and stops the serving process (`server.stop`, local only in the same way: answered `{}`
  first, then `onServerStop` runs once, 100 ms later, and refused `failed` while nobody set
  that handler, which only `wietty-server` does),
  `ControlStateSource`, whose `jobs` part lists them and whose `config` part carries, per
  workspace, what its `wietty.json` holds as applied, its sync, the lines that wait for approval
  and its read error (one observation scope for the whole part, entries told apart by comparing
  values, never read for a log line),
  `ControlEventHub`, which hands the store's events to every session and `show_terminal` to those of
  the local socket only, `ControlSession`, which answers `log.subscribe` and `log.unsubscribe`
  itself and streams each subscribed log through its `LogSubscriptions` (a `LogCursor` per
  subscription) and holds a `jobs` part in which only a `log_end` moved, so that one goes out at
  most four times a second, and whose `local` flag (true only for `LocalControlServer`'s
  sessions) decides whether it is sent `show_terminal` and the `settings` and `notices` parts,
  which the source encodes like any part and a session that is not local never writes, and its
  two transports, which share one source, one dispatcher and one hub:
  `LocalControlServer`, which serves it on a Unix socket of its own whether or not remote access
  is on, and `ControlWebSocket`, which serves it on `RemoteServer`'s `WS /control?protocol=1`,
  with `GET /api/hello` as its client's probe), and the terminal itself: `GhosttyService`, `RawPTY`, `TerminalRelay` (which
  only reads the pty; input reaches the pty through the writer the service registers),
  `PaneStreamHub` (with `ViewerAnswerFilter`, which drops every viewer's answer to a query because
  the model gives it), the server's own screen model (`TerminalScreenModel`, `GhosttyVtTerminal`),
  which answers a program's queries and reports its titles, bells and desktop notifications, from a
  `TerminalProfile` the frontend reads from the ghostty configuration and hands in,
  `GhosttySurfaceHost` with the pane's bridge, and the bundled `wietty-pty` helper. All of those
  are in the `WiettyCore` target except `GhosttySurfaceHost` and the bridge, which stay in the app
  because the surface is the one thing that touches an `NSView`, and `wietty-pty`, a tool
  target of its own that a window's surface runs. A rendering or streaming fault
  reaches every client of the stream (the browser, the iPad, another Mac's remote pane, and this
  app's own pane), so reproduce it here before suspecting a client. This app's own pane is a client
  of the stream like the others: its libghostty surface exists only while the pane shows the
  terminal, made and destroyed by its `TerminalPane` in `TerminalPanes`, and is fed from the
  stream, through `LocalStreamServer`, the pane's `LocalSocketLink` and its `TerminalBridge`. So a fault seen in the
  pane and in every other client is the stream's or the model's, and one seen only in the pane is
  the surface's or the bridge's. A terminal of another Mac is shown here by the same kind of
  surface and bridge, fed by `RemoteSocketLink` over `WS /attach`; it is a client like the iPad,
  so a fault seen only there is in that pane (`TerminalPane`), not in the serving Mac.

- **Controlling side, in `wietty-shared`.** `WorkspaceStore`, `WorkspaceStoresController`,
  `TerminalStreamConnection`, `RemoteConnection`, `SecretStore`. This app consumes them, the stream
  connection through `RemoteSocketLink`. A section, this Mac's or another's, is a
  `WorkspaceSectionView` that draws its store's models as they are, so nothing maps them. The
  package's 1.x releases had a client of routes this app no longer serves (`GET /api/workspaces`,
  the `POST` routes, `WS /control` with no `protocol`): `RemoteWorkspaceStore`,
  `RemoteWorkspacesController` and `RemoteSnapshotDecoder`. They left the package in 2.0.0, so an
  app built on them cannot list this Mac's workspaces. The version pinned here is 2.8.1.
  The package's `RemoteTerminalConnection` is the iPad's, and this app no longer uses it. The
  store is the control channel's client (`WorkspaceStore` over a `ControlLink`, with
  `WebSocketControlLink` for another Mac). Every section is on it. The local section's store is
  made by this app on its own link for the Unix socket, `LocalControlLink` (`WorkspaceStore.local`,
  in the frontend), with no probe. Every section draws a workspace's config (the ⟳, approval and
  read error markers, and whether sync is on) from its store's `config` part, only where
  `supportsConfig`, and a row's "local" capsule from its `local_only`; the frontend reads no
  config of `ProjectStore`. Every section
  draws its processes, tests, checks and `!` marker from its store's `jobs` part, only where
  `supportsJobs`, and acts on them with requests on that store through its `SectionRequests`
  (`JobActions`, `SectionActions.jobs`); Open log puts a `ProcessLogRef` of the card's section in
  the pane. A row's status and each section's agents come from the channel's state.
  A section's workspaces and groups are managed over its own store, the local one included, and
  only where `supportsManagement` (a Mac of 2.1.0 sends no `groups` part): a card's Rename,
  Group, Remove, drag and collapse (`WorkspaceCardActions`), the header's group picker and
  Manage groups… (`ManageGroupsSheet`), and its `+`, which browses the serving Mac's folders
  (`DirectoryBrowserView` on the package's `DirectoryBrowserModel`). Each section runs these
  requests through its `SectionRequests`, whose message is the section's banner. The selected
  group and a card's collapse are the serving Mac's state, so every viewer sees the same.
  A local selection is a row, as a remote one is (`TerminalSelection`, below).

- **The control channel's messages, in `wietty-shared` for both sides.** `ControlMessage`,
  `ControlCodec` and the models of the `workspaces` part (`Workspace`, `TerminalRow`, `GitState`)
  are what the served side encodes with and the client decodes with, so a change to the wire is
  made once, there. `docs/remote-access.md`, "The control channel", is its reference.

- **`WorkspaceSerializer` is MCP's, not the remote protocol's.** It was the JSON of the routes
  from before the control channel too. Those are gone, so a change to it reaches MCP's tools
  only (`docs/mcp.md`), and the control channel's state is `ControlStateEncoder`'s.

- **The stream's messages, in `wietty-shared` for both sides.** `StreamMessage` is the one type
  both ends of a terminal stream speak, so the served side uses the package too: `WiettyCore`
  links `WiettyShared` as well as the app, and `ViewerQueue` holds `StreamMessage` values for one
  viewer. Linked into more than one target, the package is built as a dynamic framework, and
  `WiettyTests` has to link it explicitly (see `project.yml`). Xcode copies that framework into the
  app and into the test bundle too, whatever `embed` says. Every copy has the same install name, so
  dyld loads one image of it (in a Debug test run, the one in `Build/Products/Debug/PackageFrameworks`);
  `WiettySharedImageTests` fails if a change ever makes it load two.

**One terminal.** A terminal is a pseudo terminal this Mac's server (`wietty-server`) spawns and
owns, and the main window's pane renders with libghostty. Nothing needs to be installed for it:
no iTerm2, no tmux, not even Ghostty.app. The core builds it when the server starts
(`CoreRuntime`) and there is nothing to choose. See
`docs/terminal.md`.

`docs/remote-access.md` is the protocol reference for all three repos.

## Two targets
The app is split in two, and the split is enforced by the compiler rather than by convention.

- **`WiettyCore/`** is everything Wietty does that needs no window: the store, the terminal byte
  path, the supervisors, the MCP and LAN servers. `CoreServers` owns those servers (the MCP host,
  `RemoteServer`, `LocalControlServer`, and the one `ControlStateSource`, `ControlDispatcher` and
  `ControlEventHub`) and follows the store's `remoteEnabled`, `remotePort` and `mcpPort` by
  observation, one change at a time and in order, so a setting takes effect whoever changed it.
  The local control server is not a setting and no change of one stops it. `CoreRuntime`
  builds and starts all of it by itself. Before anything else, the store included, it takes
  the settings directory's lock (`ServerLock`, an `flock` on `server.lock` opened with
  `O_CLOEXEC`; a held lock throws `ServerLockError.held` with nothing written or bound), so
  a settings directory has one server. The lock is held for the core's life and `stop()` does
  not release it. Then it raises the descriptor limit, names both sockets
  (`CoreRuntime.defaultEndpoints(in:)`, which is `LocalSocketPaths.fixed`: `control.sock` and
  `stream.sock` in the settings directory, or both as `wty-d<hash>` names in the temporary
  directory when one is too long for a socket address, as under a test host; a window and its
  core must read the same directory and the same temporary directory to name the same two),
  builds the `GhosttyStack` with the profile saved in `terminal-profile.json`, makes the
  `ProjectStore` on the stack's service and job poll, wires the profile's keeper and sweeps
  the pid named sockets whose owner is gone: those older builds left and the bridge sockets
  of windows that died (which, since a server lives long, wait for the next server's start). The remote access token is a file beside `config`,
  `remote-token` (mode 0600, exactly 32 hex digits), kept by `RemoteAccessToken` and never
  logged: a first read with no file takes over the token older builds kept in `UserDefaults`,
  a file that exists but cannot be read is never written over, and a token that cannot be
  saved is the notice "Could not save the remote access token.". `ProjectStore`'s
  `legacyDefaults` says whether it may read the old `UserDefaults` keys at all, and
  `CoreRuntime` turns it off when `WIETTY_CONFIG_DIR` moved the directory
  (`SettingsDirectory.isMoved`, never under a test host), so a build run beside an installed
  Wietty shares no setting and no token with it. The `settings` part's `server` (`ServerInfo`)
  carries `BuildIdentity.current` (the linker's UUIDs of the loaded `WiettyCore` and
  `WiettyShared`, joined by `+`; `BuildIdentity.isKnown` is false for one that misses an
  image, and such an identity must not be compared) and the core's `setupError`, both fixed
  for the core's life. Its
  `start(whenControlIsUp:)` runs the launch in order (the periodic refresh, clearing dead
  sessions, the monitor handed the store's `handle`, the control socket, `whenControlIsUp`,
  the other servers), and `stop()` stops the control channel, then ends every managed process, test
  and check (SIGTERM to each process group, SIGKILL after 800 ms, at most `jobShutdownBound`,
  1 s, in all, through the supervisors' `endAll` and `ProcessShutdown`; an ended process
  launches nothing again; a daemon whose start command has exited has nothing to end, and its
  stop command is not run), then closes every terminal and stops the stream server; a `start` after it is not supported. Its `setupError` is the stream
  socket's only, and reaches every window as `settings.server.setupError`. The core imports
  neither SwiftUI nor AppKit, and must not start. A failure nobody waits for (the settings file
  unreadable at launch, a failed save on a `didSet`, a `wietty.json` that could not be rewritten
  for a caller with nobody to tell) is raised as a notice of `ProjectStore.notices`
  (`ServerNotices`, at most 20, an equal open sentence raises nothing), which the `notices` part
  carries to this Mac's own window, which draws them in its one alert. It runs as
  `wietty-server`, a process of its own (phase 5 of issue #84), which the app finds or
  launches and never hosts. Every child the core starts gets default signal dispositions and
  an empty mask: `PTYFork` resets them between fork and exec, for a terminal (`RawPTY`) and
  for a managed process (`PTYProcessLauncher`). Both are started by `PTYFork` (`forkpty`),
  which returns only once the child leads its session (at most 100 ms), so the group exists
  when a launch returns. The child has the pty as its controlling terminal, so when a server
  that is killed goes, the kernel hangs up each shell and what runs in its foreground. A
  program that ignores SIGHUP, and a job put in the background or started with `nohup`,
  survives, which is why `stop()` ends every job itself. `forkpty` opens the slave in the
  child, so the server, a session leader with no controlling terminal, never acquires a
  child's pty as one. A managed process whose shell cannot be executed is
  `spawnFailed` before any fork. A terminal whose shell cannot be executed forks and exits
  with 127.
- **`wietty-server/`** is that process: a few lines of `main` on `WiettyCore` (`CoreRuntime`,
  its `onServerStop`, `RunLoop.main.run()`), a `tool` target copied into the app's
  `Contents/MacOS` beside `wietty-pty` and signed as it is, finding its frameworks through
  `@executable_path/../Frameworks`. It exits 0 when stopped (`server.stop`, SIGTERM, SIGINT),
  1 when the core could not be made or its control socket could not be bound after the start
  (`CoreRuntime.controlIsUp`, the core stopped first), and 75 when another server holds the
  directory's lock (`ServerExit`). It catches the signals it handles and never ignores one,
  since an ignored disposition is inherited by every child. It logs to the unified log
  (category `server`), which is where a failure's reason is found, because the app launches
  it with `/dev/null` on its streams. `ServerProcessTests` launches the real one with only
  `HOME`, `PATH`, `TMPDIR` and `WIETTY_CONFIG_DIR` in its environment, since the test host's
  XCTest variables would make it a test host on the run's sandbox. Every server a test starts
  is gone when the test ends: `pgrep -x wietty-server` after a run must print nothing.
- **`Wietty/`** is the frontend: every view, `WiettyApp`, `GhosttySurfaceHost` (with
  `GhosttyConfiguring`, what Settings and the stack read of the ghostty configuration),
  `UIPreferences` (not the selected group, which is the store's; on a file of its own,
  `frontend` beside `config`, read and written by `FrontendSettingsFile` and by nothing of the
  core. A launch with no `frontend` moves the window's lines from `config` once and leaves
  them there, unread. An unreadable file or a failed save is `UIPreferences.failure`, which
  the window shows in its own alert as a `WindowNotice`, never as a notice of the server),
  `ServerRuntime` (finds this Mac's server or launches it. It names the server's `endpoints`
  from the settings directory as the server does, `LocalSocketPaths.fixed(in:)`.
  `start(panes:whenControlIsUp:)` makes the quit teardown once, probes the control socket
  with a real connect, and when nothing answers launches `wietty-server` through
  `ServerLauncher`: `posix_spawn` with a session of its own, no descriptor of the app,
  default signals, an empty mask, `/` and the app's environment, which the server keeps for
  its life. It probes every 50 ms for at most 5 s. A child that exits 75 leaves the wait to
  the lock's holder, and when ten more probes find nobody the server is launched again
  (`relaunchAfter`), within the one limit of 100 probes; any other exit fails at once. When
  none came up it sets `failure`, "Could not start the server.", which `serverAnswered()`
  clears when the local store connects later, and then it calls `whenControlIsUp`. The wait
  of `start` counts as a control under way (`isControlling`), so Quit and Stop Server is
  disabled and a stop or a restart does nothing until it ends. A launch that failed is logged
  (category `server`). A test host probes and launches nothing. The teardown, which needs AppKit, closes the panes only,
  and the server keeps running after ⌘Q, with its terminals, MCP and the LAN server.
  `ServerControl` stops it: the app menu's "Quit and Stop Server" (⌥⌘Q, `QuitAndStopCommand`,
  `CommandGroup(before: .appTermination)`) runs `stopAndQuit`, which sends `server.stop` on
  the local store with two seconds in all, the request raced against that budget, then
  `NSApp.terminate`, also with no server, no answer or a server still up; a refusal is said
  in the window's alert and nothing quits. One stop or restart runs at a time
  (`ServerRuntime.isControlling`), and the item is disabled meanwhile. A server of another
  build is the window's one question (`ServerMismatch`, decided by `ServerMismatch.step`):
  once the local store is connected, when the `settings` part's `server.build` differs from
  `BuildIdentity.current`, never when either identity is not known or the server names none.
  "Keep" is the default and cancel button and is remembered for that build until the app
  quits, in memory only. "Restart Server" runs `ServerControl.restart`: `server.stop`, at
  most five seconds in all for the answer and for the old server to go, then
  `findOrLaunch`; a refusal, an old server that does not go or a new one that does not come
  up is the window's sentence, never retried. A restart ends every terminal and every
  managed process. A server lost under the window is `ServerControl.lost()`, run when the
  local store drops from connected (never under a test host, and refused while another
  control runs): it waits 250 ms (`settle`, since a stopping server closes its connections
  just before it removes its socket file), reads `ServerRuntime.presence()` (a connect to
  the control socket: accepted is `up`, a socket file nobody listens on `died`, no file
  `stopped`) and decides by `ServerLoss.step`. A server that died is launched once and the
  window says so; one that dies within 60 seconds of that launch, and one that was
  stopped, is never launched, and the local section offers Start Server instead
  (`ServerRuntime.startOffer`: `stopped`, `diedAgain`, or `notStarted` for a launch that
  failed, cleared when a server answers). `startServer()` launches whatever the clock
  says, does nothing under a test host and returns a `Loss` as `lost()` does. After a
  launch, in both, the control waits up to 3 s (`confirm`) for the store to connect, and
  a server gone again by then is offered, not reported as started, and said in the
  window's alert, because a store that never connected fires no state change. For the
  same reason a restart whose new server does not come up offers `notStarted`. The
  button is drawn only under the offer's own line, never under the incompatible one
  (`WorkspaceSectionView.localOffersStart`)),
  `TerminalStack` (the window's half of the terminals: the surface host,
  `TerminalPanes` on the core's stream socket, the helper's path, the two settings kept in
  `ghostty.cfg`, and `setupError`, which is libghostty's failure, else the missing helper,
  else the server's, read each time from the local store's `settings.server.setupError`
  while that store is connected (`coreSetupError`); a broken libghostty or a missing
  helper no longer stops the core's terminals, which the iPad and the browser still show),
  `TerminalProfileSender` (what tells the server the terminal profile: the host's
  `terminalProfile`, read from the ghostty configuration, sent as `terminal.set_profile` each
  time the local store connects (a wake that finds the store connected as before counts as a
  new connection, since the store sets `state` only when it changes, so a server restarted
  between two wakes is told too) and on every `onProfileChanged`, one request out at a time and
  the latest winning, with `enquiry` and `xtversion` cut to the server's limit so a long value
  never blocks the colours; a refusal is logged once and shown nowhere),
  `TerminalSelection`, and the pane's side of the terminal stream:
  the bridge each surface's helper connects to (`TerminalBridge`, made per pane by `TerminalPanes`),
  its link to `LocalStreamServer` (`LocalSocketLink`, behind `TerminalStreamLink`), and what decides
  when the pane claims the grid (`PaneGrid`, carried out by `OwnPaneGrid`). The core holds no
  surface host and makes no surface: a terminal's libghostty surface exists only while a pane shows
  it, and the core reads every terminal from its open. Every pane is frontend too, of a terminal
  of this Mac or of another: its owner and registry (`TerminalPane`, `TerminalPanes`, keyed by
  `PaneSessionRef`, with `ObservedLink` and `RemoteReconnectPolicy`, and what differs per source
  in `TerminalPanePolicy`), each surface existing only while it is shown, the link of a terminal
  on another Mac (`RemoteSocketLink`), the filter that keeps its size queries' answers from the
  other Mac (`SizeAnswerFilter`), and the one view that shows a selected row's session, of either
  Mac (`TerminalPaneView`, drawing `TerminalPaneContent`, with `PaneSessionModel` for the
  session's pane). A job's log is drawn by `ProcessLogView` from the `LogFeed` the pane holds in
  its one `LogPaneModel`, by a `ProcessLogRef` that names the section and the job; Open log on the
  log already shown renews a feed that is gone or refused (`PaneRouter.logOpens`), and a log of
  another Mac leaves the pane with its connection. A card draws its config markers from
  `CardConfig`, and its config menu items are `ConfigActions` (`SectionActions.config`). The
  approval sheet is `ConfigApproval` (`ConfigApprovalPresenter`, `ConfigApprovalView`), for a
  workspace of any section: it opens by itself only on the client whose own action brought the
  lines (an add, the ⟳, Enable config sync), never over another sheet, and Return never
  approves. The Edit workspace page is addressed by a `WorkspaceAddress` (section and
  workspace) and edits through its section's store and `SectionRequests` (`ConfigEdits`), the
  same page for this Mac and another; a refusal is the section's banner, drawn on top of the
  page too. The Settings page and the status bar are on the local section's store: the page is
  handed that `WorkspaceStore` and its `SectionRequests`, and no `ProjectStore`. Its server
  fields draw the `settings` part and send `settings.update` (`ServerSettingsEdits`,
  `ServerSettingsField`, `SettingDraft`), and what they draw, or that the server is unreachable,
  is `ServerSettingsContent`. The Remote tab's URL is `RemoteAccessLink`'s, held in the page
  only. The Agents tab lists the store's `agents` part and acts on it with the four `agent.*`
  requests, one awaited `agent.move` per drop. The status bar's MCP status and Restart are the
  same part's `mcp` and `settings.restart_mcp`. The bar above the pane names a row, log or page
  of this Mac from the local store's workspaces (`NavBarTitle`), empty while it has no state. A
  tapped notification of this Mac waits for the local store's first state, or for the store to
  say it cannot connect (`BellTap.firstState`, by observation, no poll), then for the section
  to be idle, and does nothing for a row that state lacks. The local store keeps its last
  state across a drop and, having no probe, stays `unreachable` through every retry, so
  while it is not connected the window draws nothing of the server it still holds: a
  selected row of this Mac is `TerminalPaneContent.serverGone` ("The server is not
  reachable.", resolved before anything the stale state says, with the pane and its link
  open underneath; `TerminalPaneInputs.sectionConnected`), the status bar counts nothing
  (`StatusBarContainer.counts(of:)`) and reads MCP as stopped, Settings resolves to
  `unreachable` (`ServerSettingsContent.resolve(of:)`; its drafts take the server's values
  when the content becomes settings again, not when `settings` changes, since a reconnect
  can bring equal settings), the Group menu lists only All, the local header has no group
  picker and no `+`, and no notice of the store is shown. The server's setup error is
  said once per error (`ServerSetupErrorStep`): a reconnect with the same one says
  nothing, and a connected server with none clears it. The frontend reads no setting, no
  agent, no workspace and no terminal of `ProjectStore`. No file of the frontend names a core object's type
  in code, `ServerRuntime.swift` included. `FrontendBoundaryTests` reads every source of
  `Wietty/` and fails, naming file, line and type, for any file that names one outside a
  `//` comment: `ProjectStore`, `CoreRuntime`, `CoreServers`,
  `GhosttyStack`, `GhosttyService`, `TerminalService`, `PaneStreamHub`, `ScreenStreaming`,
  `SessionMonitoring`, `LocalStreamServer`, `LocalControlServer`, `ControlDispatcher`,
  `ControlStateSource`, `ControlEventHub`, `TerminalProfileKeeper`, `GhosttyMonitor`, `ServerLock`,
  `RemoteAccessToken`, `ServerNotices`, `RawPTY` and `PTYProcessLauncher`.
  `RemoteServer` and `MCPServerHost` are not on the list, because Settings reads their
  `defaultPort`. The frontend still links `WiettyCore` for values and helper code that start
  no part of the core, for example `SettingsKeys`, `WiettyConfigFile`, `SettingsDirectory`,
  `TestHost`, `LocalSocketPaths`, `LocalEndpoints`, `BuildIdentity`, `ServerExit`,
  `DescriptorLimit`, `TerminalProfile`, `TerminalSize`, `SurfaceMetrics`, `MCPServerStatus`,
  `AgentDefinition` and `PrivateSocket` (which binds the bridge's own socket). The list is
  not complete, and the test's list of forbidden types is what decides.
  Which workspaces each section lists reaches the router through
  `WorkspacePageWatcher`, so the window's body reads no store's `workspaces`. What a job's row draws and when a start is sent
  are in `JobRowRules.swift` (the `JobRow` extension with `isRunning`, `canStart` and
  `whenStartable`, and `JobRowMenus` for the buttons and menu items). A card compares only its
  jobs' shape (`JobWorkspace.shape`) and each process row and test button reads its own row in a
  `LiveJobLeaf`, so a job changing state does not redraw the card and close an open menu; the `==`
  of those row views ignores their closures, which may capture only what is fixed per store,
  workspace and job name. The status bar's count of what runs on this Mac is
  `RunningProcessCounts.make`, from the local store's channel state. A selection names a row (`RowAddress`), not a session, for a row of this Mac
  and for a row of another, so a restarted row needs nothing to follow it. The view reads the
  row's session from its section's state each time it is drawn, for a row of either Mac, and
  notices a selected row that left; for a row of another Mac `SelectionAfterRemoval` says which
  row takes the pane (`PaneRouter.rowGone`). For a row of this Mac `TerminalSelection` holds the
  row, derives the session the pane shows (the core is not told it), and replaces a row that left by
  the same rule. The core chooses nothing after a close, and asks for a row to be shown only
  for MCP, by the `show_terminal` event it sends the local store once the row is in the state;
  the window selects that row at once, with no hold. One `ControlEventRouter` reads the events
  of every section's store (banners, withdrawals, `show_terminal`), and `TypedKeyAttention`
  sends `terminal.clear_attention` once per bell for a key typed in either pane. Notifications
  need a window: bells, OSC 9 and 777 and program status are posted by a window from its
  stores' events, so what rings while no window is open posts nothing, and the next window
  shows only the row's marker. The window's
  one alert shows, in this order, its own sentence (`WindowNotice`, owned by `WiettyApp`
  because Quit and Stop Server says a refusal in it: at launch libghostty's or the helper's
  setup error and the window's settings failure, joined by blank lines; then, each joined to
  a sentence still shown, the server's setup error once the local store's `settings` bring
  it and a server that did not come up, could not be restarted, refused to stop, died and
  was started again, or died again and was not; "Select a
  terminal first, then pick a prompt template."), its one question (`WindowNotice.choice`, a
  `WindowChoice` with two buttons), the oldest notice of the local
  store it has not dismissed, and a failed action (`ActionAlert.shown`). OK on a notice sends
  `notice.dismiss` once through the local section's `SectionRequests`, with no banner for a
  refusal, and the window keeps the id dismissed until the state no longer lists it.
  `PresentedAlert` pairs the two halves of one press of OK (SwiftUI dismisses twice), so a late
  half never dismisses the next alert. A row is put in
  the pane through `PaneRouter.show(_:local:)`. A session that goes reaches the local pane through
  its link's end, as it reaches a pane of another Mac. What the pane draws for a selected row is
  `TerminalPaneContent.resolve`, never the placeholder; what differs by source (the reconnect bar,
  the held back stopped screen, Reconnect on a refusal) is `TerminalPanePolicy`'s. A pane of this Mac
  learns that its session ended from the local store's state (a row with that session and
  `ended`, the empty job name, `TerminalPaneInputs.ended`), never from the core; `exited` on
  the wire is also true for an agent back at its shell. The core ends the stream a few
  milliseconds before that state arrives, so a terminal that ends by itself can show the held
  back, empty pane for that moment before its stopped screen, an accepted difference. A second
  press
  of the stopped screen's Restart is refused by the section's busy state (`SectionBusy`), and the
  button is drawn disabled while it is busy, for a row of either Mac.

Members the app or the tests need are `package`, never `public`. The app, `WiettyCore`,
`wietty-server` and the tests share a `SWIFT_PACKAGE_NAME`, so `package` reaches all of them
and nothing outside sees a line of it. A `public` added here is almost always a mistake: check the diff for one.

## Setup
This project uses [XcodeGen](https://github.com/yonaskolb/XcodeGen). `project.yml` is the source of
truth for the Xcode project; `Wietty.xcodeproj/` is generated and gitignored.

After cloning, or whenever `project.yml` or the source file layout changes, regenerate the project:

```sh
brew install xcodegen   # once
xcodegen generate
```

Regenerate after switching branches too: the project file is not tracked, so a branch that adds or
deletes sources leaves a stale file list behind and the test count silently changes.

### A first build can hang on package resolution

Two dependencies are binary artifacts, each served by a different host, and SwiftPM asks the
keychain for credentials for the host serving one:

| artifact | size | host | declared in |
|---|---|---|---|
| `GhosttyKit` | 52 MB | `github.com` (a release asset of `Lakr233/libghostty-spm`) | `project.yml` |
| `GhosttyVt` (libghostty-vt) | 16 MB | `release.files.ghostty.org` | `Packages/GhosttyVt/Package.swift` |

From a non interactive session nobody can answer that prompt, so `xcodebuild` parks in
`BinaryArtifactsManager.download` with near zero CPU and an empty directory under
`SourcePackages/artifacts/` (`libghostty-spm/libghostty/` for the first), for as long as you let it.
It is not the "cannot lock ref" failure and clearing caches does not help. The prompt is per host,
so a cache that already holds one artifact says nothing about the other. `xcodebuild` cannot turn
the keychain lookup off, the `swift` CLI can, and the artifact cache is shared, so warm each once:

```sh
swift package --package-path <a scratch package depending on libghostty-spm> \
  --disable-keychain --disable-netrc resolve
swift package --package-path Packages/GhosttyVt --disable-keychain --disable-netrc resolve
xcodebuild -scheme Wietty -destination 'platform=macOS' -resolvePackageDependencies
```

`GhosttyVt` needs no scratch package: the wrapper in `Packages/GhosttyVt` is one, and resolving it
leaves only a gitignored `.build` directory behind. The download itself takes a few seconds once the
keychain is out of the way. If `xcodebuild` is already parked, kill it and warm the cache, waiting
does not help.

Running the test suite is safe for your own settings. `WiettyTests` is hosted by the app, so a run
launches Wietty, and its defaults used to resolve to the real `~/.config/wietty/`. Under a test host
they resolve into a sandbox instead (see `TestHost`), so a run no longer rewrites your config,
`ghostty.cfg` or prompt templates, and no longer strips the session ids of your live terminals.
Where Wietty's files are is answered in one place, `SettingsDirectory`: the sandbox under a test
host, else the directory `WIETTY_CONFIG_DIR` names, else `~/.config/wietty`. The variable is for a
build run beside an installed Wietty, and a test host ignores it. Only a test host makes the
sandbox (making it empties it), so a Wietty or a `wietty-server` started beside a test run
leaves that run alone. The test host launches no server, so its window shows an unreachable
local section, and a test that needs a core makes a `CoreRuntime` in the test process
(`TestCore`).

Build and test from the command line:

```sh
xcodebuild -scheme Wietty -destination 'platform=macOS' build
xcodebuild -scheme Wietty -destination 'platform=macOS' test
```

### The coexistence check

libghostty (the surface, linked into the app) and libghostty-vt (terminal state with no window,
linked into `WiettyCore`) share several hundred symbols and run in one process. That they can is
proven by one test the normal suite skips, because it needs a real window and a Metal device:
`GhosttyVtCoexistenceTests` feeds a real surface and a `GhosttyVtTerminal` the same five megabytes
and compares their visible grids. A second gated test, `everyQueryIsAnsweredByTheModelAsTheSurfaceAnswersIt`,
also compares query answers: a real surface at an imposed grid and a model with the host's
`terminalProfile` are asked the same device attributes, colour, size, DECRQSS, XTGETTCAP and OSC 21
queries, and each prints an `ANSWER` line with both answers in hex. Any difference fails the test and
is a stop for the design's section 10, except DA3 (`CSI = c`), `CSI 14 t` and `CSI 19 t`, which are printed with
`recorded` and never fail. Run it, with the address sanitizer, after changing the pin of either
library, the profile or the model's answers:

```sh
scripts/coexistence-check.sh
```

Quit Wietty first. It opens a window for a few seconds. The sanitizer build replaces the normal one
in derived data, so the run takes a few minutes and so does the next ordinary build. In an ordinary
test run the suite is counted and reported as skipped.

### The imposed grid check

The own pane shows a grid another viewer chose by giving the surface's view exactly the size that
belongs to it: `(cols * cell_width_px + padding_x) / scale` by the same for rows, where the padding is
both sides together, `2 * window-padding * scale` in pixels (`SurfaceMetrics`). `ImposedGridMeasurementTests`
sets that size on a real surface in a real window for seven grids and reads the grid back from the
surface and from `stty size` in its child, at the display's scale and at the other one (1 or 2,
simulated by a window that reports it, so the display is never touched), with the default padding,
with one that is not, and with two values per axis and `window-padding-balance` on. Each grid is set
by hand on the bare view and then through the pane's own API (`impose(grid:on:)` with the view in
its `SurfaceContainerView`, sized from `metrics(id:)`), and once more through a local
`TerminalPane` of a real core (`CoreRuntime`) and `TerminalStack`,
the view in its `SurfaceContainerView`, with a second viewer
claiming each grid so the pane imposes the grid in force. It prints one line per grid and variant
starting with `IMPOSED` (`pane` for the last), and `IMPOSED-EXTRA` lines for paths that need a real
surface: a grid imposed before the container holds the view, a scale change with a grid imposed, a
reload that changes the padding, and a program setting and resetting the background (`OSC 11`,
`OSC 111`), which the margin follows. Run it after changing the pin of libghostty, or the way a pane
sizes its surface:

```sh
scripts/imposed-grid-check.sh
```

Quit Wietty first. It opens a window for about a minute. The padding goes into the sandbox's
`ghostty.cfg`, never your own. In an ordinary test run the suite is counted and reported as skipped.

### The reload surface check

A colour change in Settings calls `reloadConfig()` on the one `GhosttySurfaceHost`, and the next
terminal opened creates a surface on it. `ReloadThenCreateSurfaceTests` runs reload then create 25
times in each of five ways: a fresh host each time, one host, one host with the sandbox's
`ghostty.cfg` changed before every reload, one host with a surface kept alive through every reload,
and one host making each surface as a pane makes it (`createSurface(id:command:grid:clipboard:)`, the
clipboard open and closed in turn). It prints one line per way starting with `RELOAD`, and a
`RELOAD profile` line saying whether the profile the host told after each reload equals its
`terminalProfile`. Run it after changing the pin of libghostty or `reloadConfig()`, and with `--asan`
for the address sanitizer (that build replaces the normal one in derived data, as the coexistence
check's does):

```sh
scripts/reload-surface-check.sh [--asan]
```

Quit Wietty first. It opens a window for about ten seconds, and a display must be awake: with every
display asleep, libghostty cannot create a surface's display link and fails the surface with
`error.OutOfMemory`, which once passed for a reload bug. In an ordinary test run the suite is
counted and reported as skipped.

### The remote surface check

`RemoteSurfaceMeasurementTests` measures a terminal of another Mac shown in a libghostty surface, with
a real `RemoteServer` on 127.0.0.1 and a throwaway token: a snapshot fed through the bridge and the
helper to a surface its child left dirty, compared with a clean surface and with the model, also on
the alternate screen and, through `TerminalPanes`, at a grid other than the surface's (R1); backpressure
through the package's WebSocket client (R2); the cost of a show and a hide through `TerminalPanes` and of
100 of each (R3); large snapshots through the helper (R4); the ends that stop the helper (R7); fast
hides and shows, with and without the host's drain on destroy (R8); a reconnect on a kept dirty surface
through `TerminalPanes`, the server dropped and back, compared with the server's terminal (RECONNECT); a
viewer surface's clipboard and dropped events; `TerminalPaneView` in a window (PANE); a terminal of
this Mac on a real stack shown through `TerminalPanes`, its surface compared with the model, also
after a hide and a show (LOCAL); and the time from `open` to the pane's first `live` and to the
snapshot written to the helper for a terminal of this Mac with 10,000 lines of history, 20 shows,
with the median and the worst (`STEP5 SHOW-LOCAL`; above 150 ms at the median is a stop of the step
2b design). It prints lines starting with `STEP5`. Run it after changing the pin of libghostty, the
bridge, the helper, the panes (`TerminalPanes`), the package's stream client or `GhosttySurfaceHost`
(its viewer surfaces, `reloadConfig`, `destroySurface`): the closed clipboard, the dropped events and
the drain on destroy are covered by this gated suite only.

```sh
scripts/remote-surface-check.sh [test name]
```

Quit Wietty first. It opens a window for several minutes and needs a display awake. In an ordinary
test run the suite is counted and reported as skipped.

### The stream baseline

`StreamBaselineTests` measures the terminal byte path from where `wietty-pty` stands, with the
relay, `ProgramStatusTap`, `PaneStreamHub`, the libghostty-vt screen model, `LocalStreamServer`, the
pane's `LocalSocketLink` and its `TerminalBridge` in the path as the app has them. It prints
four lines starting with `BASELINE`: the echo of one keystroke on a quiet terminal, the same while
the main thread is busy for 50 ms out of every 60, and how fast 100 MB of output arrives, once as one
endless line (`throughput-oneline`) and once as ordinary 80 character lines (`throughput-lines`). It
runs in the Debug build the test target uses, so its throughput is lower than a release build's. The
normal suite skips it. Run it before and after any change to the byte path, and compare:

```sh
scripts/stream-baseline.sh
```

Quit Wietty first, because the test host is the app. No window of the host was seen on screen
during a run (checked every five seconds, so a window shown for less than that could be missed).
Compare each number only with itself before and after a change, never the two echo numbers with each
other. The busy variant reports a shorter delay than the quiet one, most likely because the spinning
main thread keeps the CPU out of its idle states, so the two are not comparable with each other. The
busy line also reports the share of the run the main thread really spent spinning, and the test
fails when that is under half of the intended 50 out of 60. Run it three times. Now and then one
run comes out shifted as a whole, more than about 20 % away from the other two on some number; when
that happens, run a second set of three and keep both.

### The log stream check

`LogStreamMeasurementTests` measures what a busy managed process's log costs a terminal's keystroke
echo. It measures the echo of one keystroke on a quiet terminal through `StreamBaselineTests`'s own
`measureEcho()`, three times, and prints one line for each starting with `LOGSTREAM`: with no managed
process writing (`quiet`), while a managed process of a workspace in the sandbox writes 100 MB through
a real `PTYProcessLauncher` with nobody subscribed to its log (`output`), and the same with the
package's `WorkspaceStore` on a real `LocalControlServer` subscribed to that log and reading it
(`subscribed`). The client is connected in all three. One run of the writer is shorter than the echo,
so it is started again through the client each time it finishes until the echo is done; each line says
how many runs there were and the share of the echo they covered (`beside`). The `subscribed` line also
gives how many `log` messages the client received and the largest one in bytes. The test fails when a
`log` message is over `ControlProtocol.maxLogMessageSize`, when the client's lines differ from the
buffer's once it has caught up, when a client that never subscribed is sent a `log` message, when a
run of the writer does not finish or writes too little, or when `beside` is under 90. It never fails
on the timings. `subscribed` more than 20 % worse than `output` at the median is a stop of the step 4
design (section 12). Compare `output` only with `subscribed`: like the stream baseline's busy variant,
`output` comes out far faster than `quiet`, most likely because the busy main actor keeps the CPU out
of its idle states. The echo does not pass through the main actor, so this check says nothing about
what a flood of output costs the main actor or the `jobs` part (the jobs load check, below, does). Run it after changing how a job's log
reaches the control channel (`LogSubscriptions`, `ControlSession`, the `jobs` part, `ProcessLogBuffer`,
`PTYProcessLauncher`):

```sh
scripts/log-stream-check.sh
```

Quit Wietty first, because the test host is the app. A run takes a little over a minute. In an ordinary
test run the suite is counted and reported as skipped.

### The jobs load check

`JobsLoadMeasurementTests` measures what a logging managed process costs the control channel's
state. Every chunk a process writes moves its row's `log_end` and so changes the `jobs` part, which
is encoded once per change and sent to each session at most four times a second when only
`log_end` moved (`ControlSession.logEndInterval`). In a sandbox of 12 workspaces, each with two
rows, git state, 3 processes, 4 tests and 2 checks, one process writes through a real
`PTYProcessLauncher` while the package's `WorkspaceStore` on a real `LocalControlServer` is
connected, once with 1 client and once with 3: 20 lines a second for 10 seconds (`steady-20`), 200
lines a second for 10 seconds (`steady-200`), and 20 MB as fast as it comes (`flood`). Each prints
one line starting with `JOBSLOAD`: how many state rounds ran, how often each part was encoded (for
`jobs`, the rounds in which at least one workspace entry was) and how many entries of `jobs` that
took, the main actor time of those encodes (`ControlStateSource.partEncodeCounts`,
`jobEntryEncodeCount`, `encodeTime`), how many `jobs` messages each client received and their
bytes, the messages of every other part, how often an observer of the client's `jobs` was told of
a change, the main thread's CPU time over the wall time (`main-busy`) and how late a main actor
task that sleeps 5 ms wakes. An `idle` line comes first, an `encode-cost` line gives one encode of
each part and its size, and a `frontend` line last gives what a section's body and its job leaves
do per `jobs` part. The parts are `agents`, `config`, `groups`, `jobs`, `notices`,
`settings` and `workspaces`, and `config`, `notices` and `settings` must each read 0 in
`encodes=` on every writer line, because a logging process changes nothing any of them reads.
The clients run in the test host, so with 3 clients their decoding is in
`main-busy` too, and no view is drawn. It fails when a writer does not finish, when the clients
never connect, or when the run prints fewer than nine `JOBSLOAD` lines, never on the timings. A
steady writer's `jobs-msgs` well above about 4 a second (41 in a run of 10 seconds) means the
`log_end` hold no longer works. Run it after changing how the state source encodes its parts, how
a session sends them, or how a section reads the `jobs` part:

```sh
scripts/jobs-load-check.sh
```

Quit Wietty first, because the test host is the app. A run takes about a minute. In an ordinary
test run the suite is counted and reported as skipped.

## Documentation
The `docs/` folder must stay in sync with the code it describes. Whenever you change
something a document covers, update that document in the same change. For example,
`docs/AsciiScreens/` holds one ASCII layout per SwiftUI view (`ContentView.md`,
`WorkspaceCardView.md`, `SettingsView.md`, and so on), so editing a view means updating its matching
file (and adding a new file when you add a view worth documenting). A view whose layout is already
drawn inside a parent's file, as the remote sidebar section is inside `ContentView.md`, is
documented there rather than duplicated into a second file that would drift.

Never use dashes (— or -) as punctuation in documentation or README files. Rephrase using periods,
commas, or parentheses instead.

## General
Do not tell me I am right all the time. Be critical. We're equals. Try to be neutral and objective.
Do not excessively use emojis.

## Using GitHub
For questions about GitHub, use the gh tool.
Never mention Claude Code in PR descriptions, PR comments, or issue comments.
Do not include a "Test plan" section in PR descriptions.

## Git
use `/create-commit force` to create a commit message
use `/create-pr force` to create a pr message

A global `commit-msg` hook rejects any commit message containing a word from
`~/.config/git/disallowed-words.txt`, matched whole-word and case-insensitively. That list currently
includes `claude`, `Co-Authored-By`, `wip`, `temp`, `fixme`, and `foobar`, so a "wip:" subject or a
co-author trailer is refused. Reword the message; do not work around it with `--no-verify`.
