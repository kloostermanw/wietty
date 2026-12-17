import Testing
import Foundation
@testable import Wietty

/// What a terminal or agent row's context menu offers, in what order. A pure type
/// rather than a `switch` inside the row's `.contextMenu`, for the same reason
/// `WorkspaceMenu` is: the set of things a menu offers is a fact about the app, and a
/// fact about the app belongs in CI rather than being checkable only by right clicking
/// a row.
///
/// What a row offers follows from what its section can do: `everything()` has the
/// window's rename dialog, `requestsOnly()` has not.
@MainActor
@Suite struct TerminalRowMenuTests {
    @Test func aTerminalRowCanBeRenamed() {
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: .everything())
            == [.rename, .copyId, .close])
    }

    /// An agent row runs `claude`, not an interactive shell to relabel, so it has no
    /// "Rename". Everything else is the same.
    @Test func anAgentRowCannotBeRenamed() {
        #expect(TerminalRowMenu.items(kind: RowKind.claude, actions: .everything())
            == [.copyId, .close])
    }

    /// "Copy ID for agent" is the point of the change: every row offers it so another
    /// agent can be pointed at this session.
    @Test func everyRowKindOffersCopyId() {
        for actions in [SectionActions.everything(), .requestsOnly()] {
            #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: actions).contains(.copyId))
            #expect(TerminalRowMenu.items(kind: RowKind.claude, actions: actions).contains(.copyId))
        }
    }

    @Test func everyItemIsTitled() {
        for item in TerminalRowMenu.items(kind: RowKind.terminal, actions: .everything()) {
            #expect(!item.title.isEmpty)
        }
        #expect(TerminalRowMenuItem.copyId.title == "Copy ID for agent")
    }

    /// A row of a section without the rename dialog can be pointed at and closed,
    /// and nothing else. "Remove" is in no menu.
    @Test func aRowWithoutTheRenameDialogOffersCopyIdAndClose() {
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: .requestsOnly()) == [.copyId, .close])
        #expect(TerminalRowMenu.items(kind: RowKind.claude, actions: .requestsOnly()) == [.copyId, .close])
    }

    /// Rename follows the dialog and no other action.
    @Test func renameFollowsTheDialog() {
        var rename = SectionActions.requestsOnly()
        rename.askRename = { _, _ in }
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: rename) == [.rename, .copyId, .close])

        var other = SectionActions.requestsOnly()
        other.askAgentArguments = { _, _ in }
        other.config = ConfigActions.noop
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: other) == [.copyId, .close])
    }

    /// The model's kind is a string, and a kind this app does not know is still a
    /// row. It is not a terminal, so it is not renamed.
    @Test func aRowOfAnUnknownKindIsNotRenamed() {
        #expect(TerminalRowMenu.items(kind: "notebook", actions: .everything())
            == [.copyId, .close])
    }
}
