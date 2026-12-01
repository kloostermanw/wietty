import Testing
import Foundation
@testable import Wietty

/// What a terminal or agent row's context menu offers, in what order. A pure type
/// rather than a `switch` inside the row's `.contextMenu`, for the same reason
/// `WorkspaceMenu` is: the set of things a menu offers is a fact about the app, and a
/// fact about the app belongs in CI rather than being checkable only by right clicking
/// a row.
///
/// What a row offers follows from what its section can do: `everything()` is the
/// local section, `sixOnly()` a section of another Mac.
@MainActor
@Suite struct TerminalRowMenuTests {
    @Test func aTerminalRowCanBeRenamed() {
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: .everything())
            == [.rename, .copyId, .remove, .close])
    }

    /// An agent row runs `claude`, not an interactive shell to relabel, so it has no
    /// "Rename". Everything else is the same.
    @Test func anAgentRowCannotBeRenamed() {
        #expect(TerminalRowMenu.items(kind: RowKind.claude, actions: .everything())
            == [.copyId, .remove, .close])
    }

    /// "Copy ID for agent" is the point of the change: every row offers it so another
    /// agent can be pointed at this session.
    @Test func everyRowKindOffersCopyId() {
        for actions in [SectionActions.everything(), .sixOnly()] {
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

    /// A section with none of the optional actions: the row can be pointed at and
    /// closed, which the control channel carries, and nothing else.
    @Test func aRowOfASectionWithOnlyTheSixOffersCopyIdAndClose() {
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: .sixOnly()) == [.copyId, .close])
        #expect(TerminalRowMenu.items(kind: RowKind.claude, actions: .sixOnly()) == [.copyId, .close])
    }

    /// Each of the two follows its own action and not the other's.
    @Test func renameAndRemoveEachFollowTheirOwnAction() {
        var rename = SectionActions.sixOnly()
        rename.renameTerminal = { _, _ in }
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: rename) == [.rename, .copyId, .close])

        var remove = SectionActions.sixOnly()
        remove.removeTerminal = { _, _ in }
        #expect(TerminalRowMenu.items(kind: RowKind.terminal, actions: remove) == [.copyId, .remove, .close])
    }

    /// The model's kind is a string, and a kind this app does not know is still a
    /// row. It is not a terminal, so it is not renamed.
    @Test func aRowOfAnUnknownKindIsNotRenamed() {
        #expect(TerminalRowMenu.items(kind: "notebook", actions: .everything())
            == [.copyId, .remove, .close])
    }
}
