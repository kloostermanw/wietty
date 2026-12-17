# DirectoryBrowserView

ASCII reference layout for `DirectoryBrowserView`, kept in sync with the SwiftUI view
so the intended structure stays readable without running the app.

A sheet over the main window, opened by the `+` in a section header (or Add workspace…
in the menu of a card of this Mac). It browses the folders of the Mac that serves the
section, over the control channel (`fs.list`), so a folder of another Mac is chosen as
one of this Mac. It replaces the system's open panel. `ContentView` puts it up from
`directoryBrowser` (a `DirectoryBrowserPresentation`: a `DirectoryBrowserModel` made on
the section's store, and the section's name). The sheet starts the model with `start()`,
which lists the server's home folder.

```
┌─ sheet (480 wide) ───────────────────────────────┐
│  Add workspace on Office Mac                     │  the section's name
│                                                  │
│  [↑] [ /Users/me/code                         ]  │  Up, and the path field
│                                                  │  (Return goes to the path)
│  ┌────────────────────────────────────────────┐  │
│  │ 📁 api                              ⎇  ⚙   │  │  git, wietty.json marks
│  │ 📁 notes                                   │  │
│  │ 📁 site                             ⎇      │  │  selected row
│  │ 📁 wietty                  ⎇ workspace     │  │  greyed, not selectable
│  └────────────────────────────────────────────┘  │
│  [ ] Show hidden folders                         │
│                                                  │
│  ⚠ The server's message of the last failure      │
│                                                  │
│                              [ Cancel ] [ Add ]  │
└──────────────────────────────────────────────────┘
```

A single click selects a folder, a double click enters it (also a folder that is
already a workspace). Add makes a workspace of the selected folder, or of the listed
one when nothing is selected (`DirectoryBrowserModel.target`). It is disabled while
a listing or an add is under way, with no listing, and for a folder that is already a
workspace. On success the sheet closes and the workspace appears through the
section's state. The view reports the server's answer (`onAdded`), and when it says
`needs_approval` the window opens the approval sheet for the new workspace once this
sheet is gone (`ConfigApprovalView.md`). On failure the sheet stays up and shows the server's words. Up is
disabled at the root. A listing the server cut short says so under the toggle.

An Add whose answer comes after the user cancelled, or after another browser was
opened, closes nothing and asks nothing: the view asks the window whether it is still the
presented browser (`isCurrent`, decided in `DirectoryBrowserView.finishAdd`), so the late
answer cannot close the next browser.
