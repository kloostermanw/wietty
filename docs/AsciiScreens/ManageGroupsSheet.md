# ManageGroupsSheet

ASCII reference layout for `ManageGroupsSheet`, kept in sync with the SwiftUI view
so the intended structure stays readable without running the app.

A sheet over the main window, opened by Manage groups… at the bottom of a section
header's group picker (`SectionGroupPicker`, see `ContentView.md`). It holds the
groups of that section's Mac: this Mac's for the Local section, another Mac's for a
connection's. It replaces the Groups block Settings › General had. `ContentView` puts
it up from `manageGroups` (a `ManageGroupsPresentation`: the section's
`ManageGroupsModel` and its name), and Done takes it down.

```
┌─ sheet (400 wide) ───────────────────────────────┐
│  Groups                                          │
│  Office Mac                                      │  the section's name
│                                                  │
│  ┌────────────────────────────────────────────┐  │
│  │ ≡ Work                          (✎) (🗑)   │  │  List, one row per group,
│  │ ≡ Private                       (✎) (🗑)   │  │  in the server's order
│  │ ≡ Side projects                 (✎) (🗑)   │  │
│  └────────────────────────────────────────────┘  │
│                                                  │
│  [ New group                          ]  [ Add ] │
│                                                  │
│  ⚠ A name cannot be empty.                   ✕   │  SectionRequests.message
│                                                  │
│  Drag a group to reorder it.            [ Done ] │
└──────────────────────────────────────────────────┘
```

With no groups the list gives way to a line, "No groups yet. A group filters the
section to the workspaces filed under it.", and the field and Add stay.

A row's pencil swaps the name for a field with Cancel and Save:

```
│  │ [ Office                 ]  [Cancel] [Save]│  │
```

Every change is one request on the section's store, through `ManageGroupsModel`,
which runs it on the section's `SectionRequests`:

| Control | Request |
| --- | --- |
| Add (or Return in the field) | `group.create` with the trimmed name |
| Save (or Return in a row's field) | `group.rename` with the group and the trimmed name |
| 🗑 | `group.delete` with the group. The server unfiles its workspaces and selects All when it was the selected group |
| a drag of a row | one `group.move`: the group and the one it lands before, or none for the end (`ManageGroupsModel.move(fromOffsets:toOffset:in:)`); a drop where the row was sends nothing |

A blank name sends nothing: Add and Save are disabled while the field holds only
spaces, and the model refuses one too. Nothing is drawn ahead of the answer: the list
is the store's `groups` part, so a change shows once the server's state has it, and a
change another client makes shows the same way. A request the server refuses shows its
message in the sheet, with a dismiss button, and in the section under its header,
since both read the section's one `SectionRequests`; a `not-found` (a group another
client deleted) shows nothing. A failure of a request made on a store that was
replaced since (an edited connection) is not shown, as for the section's other
management (`ManageGroupsModel.storeIsCurrent`).

Delete asks nothing first, as the Settings block never did: a group holds no data of
its own, and its workspaces stay where they are, unfiled.

`ManageGroupsModelTests` covers each request and its params, the blank name, the drag's
offsets and a failure; `theSheetRenders` draws the sheet with groups and without.
