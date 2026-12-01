import AppKit
import Foundation
import SwiftUI
import Testing
import WiettyShared
@testable import Wietty

/// The line a section draws under its header for each state of its store.
@MainActor
@Suite struct WorkspaceSectionStatusTests {
    private func text(_ state: WorkspaceStoreState) -> String? {
        WorkspaceSectionView.statusText(state, name: "Studio")
    }

    /// A connected store draws its cards, and no line.
    @Test func aConnectedStoreHasNoLine() {
        #expect(text(.connected) == nil)
    }

    /// The three states the old store had too, in the words a section had for them.
    @Test func theStatesThatExistedKeepTheirWords() {
        #expect(text(.connecting) == "Connecting…")
        #expect(text(.unauthorized) == "Unauthorized: check the connection's token.")
        #expect(text(.unreachable) == "Unreachable. Retrying…")
    }

    /// Version 0 is a Mac from before the control channel. It has no version to
    /// name, and it is the one to update.
    @Test func aMacWithNoControlChannelIsToldToUpdate() {
        #expect(text(.incompatible(server: 0, client: 1))
                == "Incompatible: Studio has no control channel, and this Mac speaks version 1 of it. "
                + "Update Wietty on Studio.")
    }

    /// A newer server: both versions, and this Mac is the one that is behind.
    @Test func aNewerServerMeansUpdatingThisMac() {
        #expect(text(.incompatible(server: 3, client: 1))
                == "Incompatible: Studio speaks version 3 of the control channel, and this Mac version 1. "
                + "Update Wietty on this Mac.")
    }

    /// An older server that does have the channel: the other Mac is behind.
    @Test func anOlderServerMeansUpdatingTheOtherMac() {
        #expect(text(.incompatible(server: 1, client: 2))
                == "Incompatible: Studio speaks version 1 of the control channel, and this Mac version 2. "
                + "Update Wietty on Studio.")
    }

    /// Every state but `connected` has a line, so a section is never drawn empty
    /// with nothing said.
    @Test func everyOtherStateHasALine() {
        for state in [WorkspaceStoreState.connecting, .unauthorized, .unreachable,
                      .incompatible(server: 0, client: 1), .incompatible(server: 2, client: 1)] {
            #expect(text(state)?.isEmpty == false)
        }
    }
}

/// A section drawn from a real `WorkspaceStore`: what its cards' rows read, and that a
/// state which changes a title leaves the card as it is (issue #60).
@MainActor
@Suite struct WorkspaceSectionCardTests {
    private let connection = RemoteConnection(id: UUID(), name: "Studio", host: "127.0.0.1",
                                              port: 9, token: "throwaway")
    private let workspaceId = UUID()
    private let rowId = UUID()

    private func workspaces(name: String = "demo", label: String = "Claude 1") -> [Workspace] {
        [Workspace(id: workspaceId, name: name, terminals: [
            TerminalRow(id: rowId, session: "sess-A", label: label, kind: RowKind.claude,
                        running: false, exited: false, needsAttention: false),
        ])]
    }

    // MARK: The row a leaf reads

    @Test func aRowIsReadFromTheStoresCurrentState() async {
        let served = ServedStore(connection: connection)
        await served.connect(workspaces())
        let read = WorkspaceSectionView.liveRow(in: served.store, workspace: workspaceId)
        let handed = workspaces()[0].terminals[0]
        #expect(read(handed).label == "Claude 1")

        await served.send(workspaces(label: "running tests"))
        #expect(read(handed).label == "running tests")
        served.store.stop()
    }

    /// A row that has gone since the card was drawn is answered as it was handed in,
    /// and so is a row of a workspace that has gone.
    @Test func aRowThatIsGoneIsAnsweredAsItWasHandedIn() async {
        let served = ServedStore(connection: connection)
        await served.connect(workspaces())
        let handed = workspaces()[0].terminals[0]
        let read = WorkspaceSectionView.liveRow(in: served.store, workspace: workspaceId)

        await served.send([Workspace(id: workspaceId, name: "demo", terminals: [])])
        #expect(read(handed) == handed)
        await served.send([])
        #expect(read(handed) == handed)
        served.store.stop()
    }

    // MARK: The card is left alone

    /// What a row's leaf was last drawn with: which build of its card handed it the
    /// reader, and the label that reader answered.
    private final class Drawn {
        var builds = 0
        var last: (build: Int, label: String)?
    }

    /// The section as the sidebar hosts it, with a reader that says which build of
    /// the card it was made for.
    private func hosted(_ served: ServedStore, _ drawn: Drawn) -> NSView {
        let sections = SectionCollapseState(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        // A remote card starts collapsed, and a collapsed card draws no rows.
        sections.setCollapsed(WorkspaceSectionView.cardKey(connectionId: connection.id,
                                                           workspaceId: workspaceId), false)
        var section = WorkspaceSectionView(
            store: served.store, connection: connection, sections: sections,
            actions: .sixOnly(), busy: SectionBusy(), selectedSession: nil,
            onRemoveConnection: {})
        section.rowReader = { store, workspace in
            drawn.builds += 1
            let build = drawn.builds
            let read = WorkspaceSectionView.liveRow(in: store, workspace: workspace)
            return { row in
                let live = read(row)
                drawn.last = (build, live.label)
                return live
            }
        }
        let host = NSHostingView(rootView: VStack(spacing: 0) { section })
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// Lets the hosted view take a change in. Ends when `done` says the thing waited
    /// for has happened. The limit only ends a run in which it never does, and that
    /// run fails.
    private func eventually(_ host: NSView, _ done: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            host.layoutSubtreeIfNeeded()
            if done() {
                // The rest of the same pass, and anything it queued behind it.
                host.layoutSubtreeIfNeeded()
                await Task { @MainActor in }.value
                host.layoutSubtreeIfNeeded()
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Every state replaces the store's whole list, and the section's body runs
    /// again for it. A title that changed must reach the row and must not build the
    /// card again, which would close its open menu.
    ///
    /// The change of the workspace's name at the end is the control: the card does
    /// compare that, and the same probe then says the row was drawn by a new build.
    @Test func aTitleChangeReachesTheRowAndLeavesTheCardAlone() async throws {
        let served = ServedStore(connection: connection)
        await served.connect(workspaces())
        let drawn = Drawn()
        let host = hosted(served, drawn)
        #expect(await eventually(host) { drawn.last?.label == "Claude 1" })

        // One state first, as `WorkspaceCardSkipsItsBodyTests` has one redraw first:
        // the first redraw after hosting builds the card once more in this host.
        await served.send(workspaces(label: "thinking"))
        #expect(await eventually(host) { drawn.last?.label == "thinking" })

        let build = try #require(drawn.last?.build)
        let builds = drawn.builds
        await served.send(workspaces(label: "running tests"))
        #expect(await eventually(host) { drawn.last?.label == "running tests" })
        // The section was drawn again for the state, and made a reader for a card
        // it then did not use: the row was drawn by the card that was there.
        #expect(drawn.builds > builds)
        #expect(drawn.last?.build == build)

        await served.send(workspaces(name: "renamed", label: "running tests"))
        #expect(await eventually(host) { drawn.last.map { $0.build > build } ?? false })
        served.store.stop()
    }

    /// A store that is not connected draws its line and builds no card, whatever it
    /// still holds. Connected, it builds them.
    @Test func cardsAreBuiltOnlyWhileTheStoreIsConnected() async {
        let served = ServedStore(connection: connection)
        let drawn = Drawn()
        // Not started: `connecting`, which draws the line and no card.
        let host = hosted(served, drawn)
        #expect(drawn.builds == 0)
        await served.connect(workspaces())
        #expect(await eventually(host) { drawn.last != nil })
        served.store.stop()
    }
}
