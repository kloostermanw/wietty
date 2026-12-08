import Foundation
import SwiftUI
import Testing
import WiettyShared
@testable import Wietty

/// What a card draws of its workspace's `config` entry: `CardConfig.make`, and the
/// header markers drawn from it.
@MainActor
@Suite struct CardConfigTests {
    private let workspace = UUID()

    private func entry(sync: Bool = true, changed: Bool = false, pending: [String] = [],
                       error: String? = nil) -> WorkspaceConfigState {
        WorkspaceConfigState(workspace: workspace, sync: sync, changed: changed, pending: pending,
                             error: error)
    }

    /// A missing entry means unknown, never "sync off".
    @Test func noEntryIsNoConfig() {
        #expect(CardConfig.make(nil) == nil)
    }

    @Test func aPlainEntry() {
        #expect(CardConfig.make(entry()) == CardConfig(sync: true, changed: false, pending: false, error: nil))
    }

    @Test func aChangedEntry() {
        #expect(CardConfig.make(entry(changed: true)) == CardConfig(sync: true, changed: true, pending: false, error: nil))
    }

    @Test func anEntryWithPendingLinesIsPending() {
        #expect(CardConfig.make(entry(pending: ["rm -rf x"]))?.pending == true)
        #expect(CardConfig.make(entry(pending: []))?.pending == false)
    }

    @Test func anUnreadableEntryKeepsItsError() {
        let config = CardConfig.make(entry(error: "Unexpected character"))
        #expect(config?.error == "Unexpected character")
        #expect(config?.sync == true)
    }

    @Test func anEntryWithSyncOff() {
        #expect(CardConfig.make(entry(sync: false))?.sync == false)
    }

    // MARK: The markers

    @Test func noMarkersForNoConfigAndForAPlainEntry() {
        #expect(WorkspaceCardView.markers(nil).isEmpty)
        #expect(WorkspaceCardView.markers(CardConfig.make(entry())).isEmpty)
        #expect(WorkspaceCardView.markers(CardConfig.make(entry(sync: false))).isEmpty)
    }

    @Test func eachMarkerAlone() {
        #expect(WorkspaceCardView.markers(CardConfig.make(entry(changed: true))) == [.changed])
        #expect(WorkspaceCardView.markers(CardConfig.make(entry(pending: ["a"]))) == [.approval])
        #expect(WorkspaceCardView.markers(CardConfig.make(entry(error: "bad"))) == [.error("bad")])
    }

    @Test func allThreeInOrder() {
        let all = CardConfig.make(entry(changed: true, pending: ["a"], error: "bad"))
        #expect(WorkspaceCardView.markers(all) == [.changed, .approval, .error("bad")])
    }

    /// A card is drawn for each state of its config, and for a card with none, local
    /// or not, with the markers the header draws.
    @Test func theCardRendersEachState() {
        let workspace = Workspace(id: workspace, name: "proj", terminals: [
            TerminalRow(id: UUID(), session: "s1", label: "Terminal 1", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: false, localOnly: true),
        ])
        let entries: [WorkspaceConfigState?] = [
            nil, entry(), entry(sync: false), entry(changed: true), entry(pending: ["a"]),
            entry(error: "bad"), entry(changed: true, pending: ["a"], error: "bad"),
        ]
        for config in entries {
            for isLocal in [true, false] {
                let view = WorkspaceCardView(workspace: workspace, collapsed: false,
                                             actions: .everything(), config: CardConfig.make(config),
                                             isLocal: isLocal, onToggleCollapsed: {})
                #expect(ImageRenderer(content: view.frame(width: 300)).nsImage != nil)
            }
        }
    }
}
