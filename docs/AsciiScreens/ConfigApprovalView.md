# ConfigApprovalView

ASCII reference layout for `ConfigApprovalView`, kept in sync with the SwiftUI view
so the intended structure stays readable without running the app.

A sheet over the main window, for a workspace of any section, this Mac's or another's.
`ContentView` shows it while `ConfigApproval.content` is not nil for the workspace it
asked about (`approvalAsked`, a `WorkspaceAddress`), read from that section's `config`
part and workspaces. It asks whether the shell lines in a workspace's `wietty.json` may
run. `ConfigApprovalSheet` hosts the view and reads the section's store in its own body,
so the lines follow what still waits while the sheet is open. See `../wietty-json.md`
for what the file can ask for and the serving Mac's `ConfigTrust` (in `WiettyCore`) for
what counts as a line worth asking about.

```
┌─ sheet (420 wide) ───────────────────────────────┐
│  Run commands from genotool?                     │
│                                                  │
│  This folder's wietty.json asks to run the lines │
│  below. They run in the folder, as you, and some │
│  can start without being clicked. Allow them     │
│  only if you trust this folder.                  │
│                                                  │
│  ┌────────────────────────────────────────────┐  │
│  │ codex --model o3                           │  │
│  │ npm run dev                                │  │
│  │ phpstan analyse                            │  │
│  │ export PATH=$HOME/bin:$PATH                │  │
│  └────────────────────────────────────────────┘  │
│                                                  │
│  Nothing from the file is applied until you      │
│  allow it. Not now leaves the workspace as it    │
│  is, and the marker on its card brings this      │
│  back.                                           │
│                                                  │
│                  [ Not now ]      [ Allow ]      │
└──────────────────────────────────────────────────┘
```

## What each part is

- The title names the workspace (`ConfigApprovalContent.name`), because
  "this folder wants to run these commands" is not a question anyone can answer
  without knowing which folder.
- The command list is `ConfigApprovalContent.lines`, the entry's `pending` of the
  section's `config` part: exactly the lines not agreed to before, so a file that
  mostly repeats an approved one asks only about what is new. Monospaced, selectable,
  and scrolling between 80 and 200 points high (`ConfigApprovalLines`, which the Edit
  workspace page draws the same lines with). The lines are the whole question, so
  they get the room rather than a sentence summarising them.
- `[ Not now ]` is the cancel role and carries the escape shortcut. Closing the sheet
  any other way is Not now too. It clears `approvalAsked` and sends nothing, and
  nothing is remembered, so the marker on the card stays and brings the sheet back.
- `[ Allow ]` is not the default button: Return does not approve, because the sheet can open by itself right after an Add made with Return. Press it to send `config.approve` on the section's store
  (`ConfigApproval.allow`, through the section's `SectionRequests`, so a refusal is
  the section's banner) with exactly the lines the sheet shows at that moment, and
  leaves the sheet as it is. The server approves only those of them that still wait and
  reconciles, and the sheet closes when the state says nothing waits, or shows the
  lines that still do. The window also closes it when the workspace left or the
  connection went.

## When it opens

Only when asked: by a card's marker (`ConfigActions.askApproval`, for every section that
has a `config` part); by itself right after an add whose `workspace.create` answer
says `needs_approval` (`ConfigApproval.askedAfterAdd`), once the folder browser has
closed, so the two sheets never overlap; and by itself after the card's ⟳ or its Enable
config sync succeeded on this client (`ConfigActions.apply`, `enableSync`, which then call
`askApproval`), when lines wait at that moment. The answer is read after the state the
request produced, so the lines it brought are there. Another client's ⟳ only lights the
marker here. Never at launch.

That answer can come late, up to the request's timeout, so it is taken only when nothing
is asked and no other sheet or alert of the window is up (`ConfigApproval.asked(after:)`,
which the card's marker and the browser's dismissal go through too): an open sheet is never
swapped to another workspace's lines or closed by it, and no sheet opens over the folder
browser or Manage groups. An ask that is dropped leaves the marker, which asks again. An
open sheet's lines change only with its own workspace's `pending`, and it is cleared only
by the presenter: when nothing waits any more, the workspace left, or it was dismissed.

## Why a sheet and not an alert

An alert gives a list of shell lines no room, and this is the one prompt in the app
where reading before pressing is the point.

## What the answer is remembered as

Per workspace, on the serving Mac, as the set of lines agreed to
(`ProjectStore.approvedCommands`, persisted under `wietty.approvedCommands`), not as a
flag on the folder and not as a hash of the file. So removing a row, renaming the
workspace or reordering entries never asks again, and a line nobody has seen always does,
including one added to a file that was approved a year ago.

Not now records nothing, so the workspace keeps waiting and its marker stays.
