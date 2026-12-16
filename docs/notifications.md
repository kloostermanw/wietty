# What a terminal notifies you about

A terminal asks for your attention in two ways, and this app treats them as two
things. Ringing the bell (`BEL`, `0x07`) is one byte that says only that it rang.
Asking for a desktop notification (`OSC 9` or `OSC 777`) carries a title and a body
a program chose to send, which is how coding agents announce that they are waiting
on input. Either one lights a 🔔 on the terminal's row in the sidebar and posts a
macOS notification whose tap shows that terminal.

This document covers where each comes from, what decides whether it is worth
interrupting for, and every place the two answers differ.

## Where they come from

Nothing here detects either. Both are read by the terminal's own model
(`GhosttyVtTerminal`, libghostty-vt parsing the terminal's output in the server) and
reported through its effects: a bell becomes `MonitorEvent.bell(sessionId:)` and an
`OSC 9` or `OSC 777` becomes `MonitorEvent.notification(sessionId:title:body:)`, by
way of `GhosttyStack`, with one hop to the main actor. The surface's own actions for
the same two are not listened to, so each is reported once, and a terminal reports
them whether or not it is on screen. A notification with no body becomes a bell
there, because a banner with nothing in it says less than no banner, but something
did happen on that terminal and the row should still be marked for it. An empty body
counts as no body: an `OSC 9;` carrying no payload has one. One with no title is
kept, because `OSC 9;text` supplies only a body.

Something has to send one before any of this runs, and what decides that is the environment the
shell was spawned with. An agent picks between the bell, `OSC 9` and `OSC 777` by recognising its
host, and it does that from two variables `RawPTY.spawn` sets: `TERM_PROGRAM`, which it names
`Wietty`, and `TERM`. Recognition is by an exact value, so the name is load bearing. Claude Code, for
one, treats a host as Ghostty (and only then sends a desktop notification, as `OSC 777`) when `TERM`
is `xterm-ghostty`, and answers a host it does not know with a bare bell. So the app ships that
terminfo entry in its own bundle and hands the child `TERM=xterm-ghostty` (`BundledTerminfo`, and
`docs/terminal.md` under "Spawning the shell"). Under the `xterm-256color` fallback the same agent
sees an unknown terminal and stays silent, though this app would have shown the banner. A program that
keys on `TERM_PROGRAM` instead is the same trap left unset, which is why that is set unconditionally
too.

One thing that decides whether a notification is reported at all is libghostty's
setting rather than this app's: `OSC 9` and `OSC 777` are gated behind
`desktop-notifications`, and `GhosttySurfaceHost` calls
`ghostty_config_load_default_files`, so a user who turned that off in their own
Ghostty config gets no report here and therefore no banner. The core reads no
configuration: the frontend reads the resolved value from the configuration the
surface host loads (`GhosttySurfaceHost.terminalProfile`) and hands it to the core in
the `TerminalProfile` the stack builds its models with, and again after every reload
of the configuration (`onProfileChanged`), the toggle below's included. The model
applies the gate from that profile. The bell is not gated that way.

That gate is on the Notifications tab, because it used to be invisible: turned off,
a program asking for a notification is answered by nothing at all, and the Settings
window said as much about it as the terminal did. `DesktopNotificationSetting` writes
`~/.config/wietty/ghostty.cfg` and `GhosttySurfaceHost` loads that file after the
user's own config, so the toggle wins without Wietty ever editing a file Ghostty.app
reads. The file does not exist until the toggle is first used, which is what makes
deferring to the user's own config the default rather than something to ask for.
There is no control for going back to it, because there is nothing to go back from
that deleting the file does not undo.

The same file also carries the terminal's colours, which the General tab writes
through `GhosttyColorSettings` (see terminal.md). `GhosttyOverrideFile` manages both,
line by line, so a colour and this toggle coexist without disturbing each other.

It is a file because libghostty has no setter: handing it another file is the only
way to change a value at all. That also decides how the tab reads. The resolved value
comes back through `ghostty_config_get` rather than from the file, so the switch shows
what the terminal is running on, and says so when the two configs disagree. Changing
it calls `ghostty_app_update_config` and `ghostty_surface_update_config`, and the reload
hands the profile read from the new configuration to the terminals' models
(`GhosttySurfaceHost.onProfileChanged`), so terminals that are already open take the new
value.

The default is on, measured against the linked libghostty rather than assumed, so the
overwhelmingly common case of no config file at all notifies normally.

`PaneStreamHub` can also count `0x07` in a session's byte stream, when its bell
hook is set (only the tests set it, so the server does not look), and that is deliberately
not the same code: telling a real bell from a
`0x07` inside an OSC string needs the escape state only whoever parses the stream
has. Nothing in the byte stream path parses `OSC 9`. It does parse `OSC 7501`,
because libghostty does not (see "Program status" below and `terminal.md`).

A terminal of another Mac notifies as one of this Mac does. Its Mac sends the bell, the
message with its title and body, and the program status as events of the control
channel, so the banner here has the program's own words (see "One path for every
section" below).

## Both raise the flag; only one of them is rationed

`ProjectStore.handle` inserts the row's id into `attention` for either event, so
the 🔔 means "this terminal wants you" whichever way it said so, and visiting the
row withdraws the banner through one path.

What is posted differs:

- **A bell is posted only when the insert is what turned the flag on.** Every bell
  after that, until the row is visited, posts nothing. This is the whole noise
  control, and it matters because plain terminals ring for ordinary reasons: `zsh`
  and `bash` ring on an ambiguous tab completion. Without the rule, holding tab down
  would post a notification per keystroke.
- **A notification is posted every time.** An `OSC 9` is a program choosing to send
  words, not a side effect of typing, and an agent that says "waiting for input" and
  then "build failed" has said two things. Swallowing the second because the row had
  not been visited would lose the one that matters.

Nothing stacks either way. The identifier is derived from the target and is
therefore stable per terminal, so a newer banner replaces that terminal's older one
rather than adding to it. A message that arrives after a bell replaces the bell's
banner, which is the right way round: it says more.

The two rules meet in one place worth knowing. A bell that follows a notification is
silent, because the flag is already up and the bell has nothing to add.

## Program status (OSC 7501)

A bell and a notification are events: once posted, nothing says whether the program
is still waiting or has moved on. The
[Program Status Protocol](https://gist.github.com/mitchellh/7acae3abd8355c1c00287d67e96c913a)
is state instead. A program reports `idle`, `working`, `blocked` (waiting on you, with
`kind` saying for what), `done` or `error`, with a message, as one or more records per
terminal. Claude Code reports it from 2.1.295, but only to a terminal that answers its
support query, which is why answering it is part of the byte path (`terminal.md`).

**What the row shows.** `ProjectStore.programStatus` holds each row's records
(`ProgramStatusRecords`) and the row draws the most urgent one: `blocked`, then
`error`, then `working`, then `done`, with the root record winning a tie and then the
most recently updated. `ProgramStatusIndicator` decides the marker, which takes the
🔔's place while there is one: a spinner while working (or the percentage, when the
program reports progress), "needs you" while blocked, ✓ when done and ✗ on an error.
An `idle` program draws nothing. The program's message is the marker's tooltip.

**How long a record lasts** follows the protocol's section 5, mapped onto what this
app can see:

- A new shell prompt (`OSC 133 ; A`) ends `working` and `blocked`.
- The program exiting ends `working`, `blocked` and `idle`. The process the terminal is
  attached to is the shell, which outlives the program, so the exit the app sees is the
  job poll finding a shell in the foreground again. Claude Code clears its records on
  a clean exit; this is what covers one that crashed.
- The terminal itself exiting ends the same three.
- `RIS` ends everything.
- `done` and `error` survive all of those, because they are the result you come back
  for. Visiting the row, typing into its terminal, an MCP select, or stopping the
  row acknowledges them, the same moments a 🔔 is cleared.
- A restart or reopen starts the row over, since it is a different process.

**Banners.** Settings › Notifications › "Program notifications come from" picks the
sequence banners come from (`NotificationSource`, persisted as `notification-source`):

- `OSC 9 and OSC 777`, the default and the behaviour from before the setting existed.
  Program status only drives the row's marker.
- `OSC 7501`. A banner is posted when what the row shows becomes `blocked`, `done` or
  `error`, and the row's 🔔 flag is raised with it, so visiting the row withdraws the
  banner through the usual path and a remote viewer sees `needs_attention`. The summary
  decides rather than the record that changed, so a child finishing while another is
  blocked is not news, and staying in a state is not a transition. One row posts at
  most one such banner every two seconds, because a program can change state as fast
  as it likes; the row's marker is never held back.

  Under this choice a terminal that has sent an `OSC 7501` report has its `OSC 9` and
  `OSC 777` dropped whole, banner and 🔔 alike. Claude Code sends both, so keeping them
  would announce every wait twice. A terminal that never reports a status keeps its
  desktop notifications, so a script using `OSC 9` is not silenced by a choice made for
  agents.

The banner follows the layout of a sent message: the status's title (or else the
program's name) on top, `workspace / terminal` underneath, and the program's message as
the body, or the state in words when it sent none. The on screen rule below applies as
it does to a bell.

## What the banner says

A bell's banner reads "Rang the bell." under `workspace / terminal`, because that is
all a bell carries; anything more specific would be a guess about a program this app
received one byte from.

A message uses the words that were sent: the program's own title on top, the
terminal underneath, and its body as the body. With two agents running,
"Waiting for input" on its own does not say which one is waiting, which is why the
terminal is still there. `OSC 9;text` sends no title, so in that case the terminal
moves up into the title and the subtitle is left out rather than blank.

The terminal is named by the row's `label` as the control channel carries it, which is
the live title a program set when it set one, and the configured name otherwise. A
banner used to name a row of this Mac by its configured name only. The event names the
row by its id, and the label is what the state has for it.

A banner about a row of another Mac reads the same, and also says which Mac: the
subtitle is `workspace / terminal on <Mac>`, or the Mac's name alone when the terminal is
the title already (a bell, or a message with no title). A connection with no name at
that instant is called "Remote".

`BellNotification.forEvent` builds every one of them, so what a banner says is asserted
in tests rather than only visible when something rings.

## What is suppressed

`BellAlert.shouldPost` drops exactly one case, and it is the same for both: this app
is frontmost **and** its pane is already showing the terminal that rang. Anything
else is posted, including a bell that arrives while Wietty is frontmost but showing
a different terminal, because with the sidebar in front of you a bell from another
workspace's agent is the thing you most want to be told.

The suppression is possible because the terminal is inside this window: what is on
screen is a fact the app owns, so `terminalIsOnScreen` can answer it.

The banner is shown even while Wietty is frontmost, which macOS would otherwise
suppress. That is the `willPresent` delegate callback returning `[.banner, .sound]`,
and it is deliberate: being frontmost is not the same as watching the terminal that
rang, and the narrower rule above is applied before anything is posted.

## One path for every section

Every section's `WorkspaceStore`, this Mac's and each connection's, yields the events
of the control channel it is the client of (`docs/remote-access.md`, "Events"): `bell`,
`notification`, `program_status`, `attention_cleared` and, on this Mac's Unix socket
only, `show_terminal`. The serving core raises each where the store decides it (the
rules above), so what rings and what is dropped is the same for every client.

`ControlEventRouter` reads them, one reader per store. `ContentView` hands it this Mac's
store when its `task` runs, and every connection's store as the controller makes it; a
store that went, or was replaced because its connection was edited, has its reader
ended. A store's events are read whether its section is drawn or not, which matters: the
sidebar is a `LazyVStack`, and notifications are the feature that has to work while
nobody is looking.

For `bell`, `notification` and `program_status` the router finds the row and its
workspace in the store's state (the state that has the row was sent before the event)
and asks `BellAlert` whether to post, with the pane's selection and whether the app is
frontmost as they are when the event is read. That is a main actor turn or more after
the core raised it, where the in process path decided synchronously. An event for a
row no state has posts nothing. `attention_cleared` withdraws the row's banner.

Events are not state. A connection that is made, or made again after a drop, is sent
none of the past ones, so a Mac whose agent has been waiting for an hour is not
announced when it connects, and a bell that rang while the link was down is not
announced when it is back: what is still open shows as the row's 🔔 and its status.
The rules a watcher of successive states needed for that (the first state adopted in
silence, what was known kept through a drop) went with it.

For the same reason nothing is posted while no window is open. The server is a process
of its own and keeps running after ⌘Q, with its terminals and agents, but it posts
nothing itself: a notification is posted by a window, from the events its stores read.
A bell, an OSC 9 or OSC 777 notification or a program status raised while no window is
open reaches nobody, and the next window, which is sent none of the past events, posts no
notification for them and shows only the row's 🔔 and its status. That is a limit of the
server process (phase 5 of issue #84), not a rule of `BellAlert`.

Two Macs that are both the user's each post a banner for one bell, as they did. So
does an iPad whose app is in the foreground and connected to the Mac that rang: it
reads the same events, posts its own notification unless its pane shows the row, and
withdraws it on `attention_cleared`, so visiting the row on any of them takes the
banner away on all.

## Tapping one

`BellTarget` is carried in the notification's `userInfo` as strings, because the
system hands it back after a relaunch and it has to survive being read by a later
build. Anything that does not decode is ignored: a wrong guess would activate the
wrong terminal.

A target is a row's address (`BellTarget.row`, a `RowAddress`): the section the row is
in, which is this Mac or a connection, and the row's id. One shape for both, and the
shape the pane's selection has, so a tap selects what the notification names.

A local target is the **row's id**, not its session id. The row id survives a
restart that mints a new session, so a tap still reaches the right row, and it is
also the key `attention` uses, so withdrawing a notification needs no lookup that a
removed row could fail. A remote target is the same thing for a row of another Mac:
the connection's id plus the row's id. The connection is part of it because a row id
is only unique on the Mac that owns it. What a notification carries on disk kept its
two forms (`local` with the row's id, `remote` with the connection and the row), so
one posted by the build before this still decodes. A notification posted by a build that addressed a remote terminal by its
session id carries no row id, so it does not decode and its tap is ignored. It is
also not withdrawn by this build, since its identifier was made from the session, and
stays in Notification Center until it is dismissed there.

The tap brings the main window forward through `openWindow` (launching the app when it is
not running, since closing the window quits it), and then does exactly what clicking the
row does. For a row of this Mac that is the local section's `activate` on the control
channel, by the rule a click has: a row with a running session is selected at once, any
other when its activation has answered. A tap can launch the app, and is then handled
before the local store has received anything, so it first waits for that store's first
state, or for the store to say it cannot connect (`BellTap.firstState`, which observes the
store's `state` and does not poll). A tap that comes while another local action is
awaited then waits for that one to end, and the row is looked up in the local store's
state after both waits: one that is not there (closed by that action, or by anyone, or a
store that could not connect) is not activated and nothing is reported, and an activation
that fails because the row was not found is not put in an alert (`BellTap.local`,
`BellTap.reports`). The core is not asked. For a remote one it selects the row into the same pane (`BellTap.selection`),
with whatever session the row has by then, so a row restarted since the bell is shown
as it is now. A row that is in no workspace of its connection's last state (closed
since, or its connection removed) selects nothing and the pane stays as it is.

`SystemNotificationSink` holds one tap that arrives before anyone is listening.
That is required rather than defensive: tapping a notification can launch the app,
and the system delivers that tap as soon as a delegate exists, which is during
launch and therefore before `ContentView` has run its `task`. Without the buffer the
one tap that matters most, the one that started the app, is the one that is lost.

## Withdrawing

Visiting a row takes its notification back out of Notification Center, so bells
already dealt with do not pile up. The hook is a `didSet` on `attention` rather than
a call in `activate`, because a dozen paths clear a flag (activating, stopping, closing,
restarting, removing a row, removing a workspace, typing into the terminal) and the
next one added would forget to call it. The core sends it as `attention_cleared`, so a
banner of another Mac is withdrawn the same way, when that Mac's row is visited.

Typing is one of those paths, and the one that needs no click. A bell can ring while
Wietty is in the background for a terminal that is already the one the pane shows, so
coming back and answering it should clear the bell without first clicking its row. Every
pane reports a typed key through `GhosttySurfaceHost.onUserTyped`, by the id of its
surface, and the pane that has that surface (`TerminalPanes.pane(ofSurface:)`) says which
row the key answers: for this Mac's own pane the local row with the pane's session
(`LocalRows.find`), and for a pane of another Mac's terminal the row of another Mac the
pane shows (`TypedKeyAttention.typed(inSurface:)`). Every surface is a pane's: the core
makes none.
Either way the key goes to `TypedKeyAttention`, which sends `terminal.clear_attention` for the row through the
section store's `clearAttention(terminal:)`. The server lowers the flag and acknowledges a
`done` or `error` status. A request is sent when the row has a flag or such a status and
none is out for it, so ten keys on one bell are one request. It is out until a state of
the row shows neither, or its send throws. It never goes through `SectionBusy`: a typed
key is never refused and never makes a section busy. A viewer surface's automatic answers
(size, focus, colour and status replies) are not keys: they reach the server as stream
input, where the hub drops the answers among them (`ViewerAnswerFilter`), and never pass
`keyDown`.

Withdrawing never asks for permission. Asking there would mean the first thing
someone who has never had a bell sees is a permission prompt caused by clicking a
row.

## Permission

Requested on the first bell, not at launch: a prompt in front of someone who has
not rung a bell is a prompt about nothing, and a denial there costs the feature for
good. It is asked for once, and a denial is not re-litigated on every ring. The
Notifications tab in Settings is the other way to trigger it, deliberately, since
pressing a button that says "Allow notifications…" is a moment that explains itself
at least as well as the first bell does.

If permission is denied, or the notification centre refuses the bundle, nothing is
posted and nothing is said on the bell path. The 🔔 in the sidebar still works, and
an alert about a failed notification would be an interruption complaining about an
interruption. The Settings tab is where both do get said, because a button pressed
to find out whether the path works answers the opposite question when it fails
silently.

A denial and a refusal are kept apart, which is what `requestAuthorization`
throwing is for. A denial is the user's answer, so the tab points at System
Settings. A refusal means the request never reached them, so the tab says macOS
turned it down and what usually causes that. Reporting a refusal as a denial sends
someone to a switch in System Settings that will not be there.

`BellNotifier.permission()` reads the state afresh every time rather than from its
own cache, and writes what it read back into that cache. Permission can be granted
or revoked in System Settings while the app runs, so a tab showing a remembered
answer would be the one place that is wrong about it, and a `granted` of false
decided at the first bell would otherwise outlive the permission being granted from
the tab.

## The app has to be signed

`UNUserNotificationCenter` refuses an app bundle macOS does not accept, and it
refuses it in about a millisecond, with `UNErrorDomain Code=1` ("Notifications are
not allowed for this application") and without ever showing a prompt. Nothing about
that is visible from the outside: the request comes back, nobody was asked, and the
state is still "not asked yet".

The bundle has to carry a real signature for that not to happen. Ad hoc is enough
for this (a Debug build is ad hoc signed; a release is signed with Developer ID,
see `docs/releasing.md`) and no entitlement is involved, but "unsigned" is not enough,
and `CODE_SIGNING_ALLOWED: NO` in `project.yml` means unsigned: it leaves the
Mach-O with a linker signature and the *bundle* with none, so `codesign -dv`
reports `Identifier=Wietty` rather than the bundle id, `Info.plist=not bound` and
`Sealed Resources=none`. Every shipped build was in that state until this was
fixed, so notifications could never have worked for anyone, and the silent failure
path meant nothing said so. A correctly signed build reports
`Identifier=eu.kloosterman.wietty`, an Info.plist entry count, and sealed
resources, and `scripts/make-dmg.sh` now refuses to package anything else.

Where the bundle sits is not what the centre objects to, and running from a scratch
directory is not what makes the difference. Only the signature is.

The Test button and the permission button both report this rather than swallowing
it, which is what makes it findable at all.

A Focus mode is the other reason a banner does not appear while permission says
"Allowed", and no API tells the app that happened, so the Notifications tab says it
in words instead.

## The sound

`UIPreferences.bellSound` is one `BellSound`: silence, the system alert sound
(`Default`, and what this app played before the setting existed), or one of the
sounds in `/System/Library/Sounds` by name. It is persisted as `bell-sound` in
`frontend`, the window's own settings file beside `config` (`docs/settings-storage.md`), applies to the next notification with no restart, and rides on
the `BellNotification` value rather than being read inside the sink, so what a
banner will play is something a test can see.

Anything unreadable in that preference (a value written by a later build, a sound a
macOS release removed) falls back to the default sound rather than to silence: a
value this build cannot read is not a reason to stop making a noise the user asked
for. A stored sound that is no longer installed is still offered by the picker, so
the control names what is missing instead of appearing blank.

## What is not covered by tests

The decisions all are: the target's round trip, the banner's text for every event of
this Mac and of another, the suppression rule, what each event does and which stores
are read (`ControlEventRouterTests`), the store's two
different posting rules, the sound preference's round trip and fallback, what the
settings tab asks of the notifier (and that reading permission never prompts), and
the delegate selectors existing (that last one guards the async delegate methods
still being exposed to Objective C, which nothing else would catch). For program
status: the report's validation and limits, the scanner (including every split of a
stream across two writes), the record rules, the row's marker, the store's lifetime,
acknowledgement, banner and suppression rules under both settings, the banner's text,
the query being answered on a real pty, and the bundled `Pst` capability.

Whether Claude Code actually decides the query was answered needs a real surface, since
the race is against libghostty's own reply. Run `claude --debug` in a pane: its log
should report the `OSC 7501` probe as answered, and the row should show the spinner
while it works.

Actually posting, granting permission, and what a tap does to the window need a
running app and a person, and a remote bell needs a second Mac. Two things in
particular are worth a manual pass: that a real
`printf '\033]9;Waiting for input\a'` in a pane produces the banner, and that a
named sound is actually audible on that banner.

The second one is not settled, and the tab cannot settle it. `NSSound(named:)`
searches `/System/Library/Sounds`, which is where the picker's list comes from.
`UNNotificationSound(named:)` does not: it resolves a name against the app bundle
and the container's `Library/Sounds`. It is also non failable, and `add` does not
validate the sound, so a name it cannot resolve costs nothing visible. The banner
arrives with the default sound and every check in the app still reports success.

So the two buttons check different paths deliberately. "Test" beside the picker
previews the file through `NSSound`. "Send test notification" is the one that goes
through `UNNotificationSound`, and it is the one to listen to: press it with a named
sound chosen and compare what you hear against the preview. If they differ, the
named sounds need installing where `UNNotificationSound` looks rather than being
offered from `/System/Library/Sounds`.
