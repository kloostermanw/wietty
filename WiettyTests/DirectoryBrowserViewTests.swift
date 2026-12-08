import AppKit
import Foundation
import SwiftUI
import Testing
import WiettyShared
@testable import Wietty

/// The directory browser of a section: the rows its view derives from the model's
/// listing, the state of Add, and what a failed Add leaves in the sheet.
@MainActor
@Suite struct DirectoryBrowserViewTests {
    private let taken = UUID()

    private func listing() -> DirectoryListing {
        DirectoryListing(path: "/Users/me", parent: "/Users", entries: [
            DirectoryEntry(name: "plain", git: false, config: false),
            DirectoryEntry(name: "repo", git: true, config: false),
            DirectoryEntry(name: "wired", git: true, config: true),
            DirectoryEntry(name: "known", git: false, config: false, workspace: taken)
        ])
    }


    private func model(create: @escaping @MainActor (String) async throws -> UUID = { _ in UUID() })
        async -> DirectoryBrowserModel {
        let listed = listing()
        let model = DirectoryBrowserModel(list: { _, _ in listed }, create: create)
        await model.start()
        return model
    }

    @Test func noListingHasNoRows() {
        #expect(DirectoryBrowserView.rows(of: nil).isEmpty)
    }

    @Test func eachFolderIsARowWithItsMarks() async {
        let rows = DirectoryBrowserView.rows(of: await model().listing)
        #expect(rows.map(\.name) == ["plain", "repo", "wired", "known"])
        #expect(rows.map(\.git) == [false, true, true, false])
        #expect(rows.map(\.config) == [false, false, true, false])
    }

    @Test func aFolderThatIsAWorkspaceIsGreyedAndNotSelectable() async {
        let rows = DirectoryBrowserView.rows(of: await model().listing)
        #expect(rows.map(\.isSelectable) == [true, true, true, false])
    }

    @Test func addIsOnForTheListedFolderAndForAFreeSelection() async {
        let model = await model()
        #expect(model.canAdd)
        model.selection = "repo"
        #expect(model.canAdd)
    }

    @Test func addIsOffBeforeAListingAndForAWorkspaceFolder() async {
        let empty = DirectoryBrowserModel(list: { _, _ in DirectoryListing(path: "/", entries: []) },
                                          create: { _ in UUID() })
        #expect(!empty.canAdd)
        let model = await model()
        model.selection = "known"
        #expect(!model.canAdd)
    }

    @Test func aSuccessfulAddClosesTheSheet() async {
        let model = await model()
        model.selection = "repo"
        #expect(await DirectoryBrowserView.submit(model) != nil)
        #expect(model.error == nil)
    }

    /// What the window needs to open the approval sheet by itself: the answer of the add,
    /// with its `needs_approval`.
    @Test func aSuccessfulAddHandsBackTheServersAnswer() async {
        let id = UUID()
        let listed = listing()
        let model = DirectoryBrowserModel(list: { _, _ in listed },
                                          add: { _ in WorkspaceCreateResult(workspace: id, needsApproval: true) })
        await model.start()
        model.selection = "repo"
        #expect(await DirectoryBrowserView.submit(model) == WorkspaceCreateResult(workspace: id, needsApproval: true))
    }

    @Test func aFailingCreateKeepsTheSheetOpenWithTheError() async {
        let model = await model(create: { _ in throw ControlError(code: "failed", message: "Cannot add it") })
        model.selection = "repo"
        #expect(await DirectoryBrowserView.submit(model) == nil)
        #expect(model.error == "Cannot add it")
    }

    /// An Add still in flight when the user cancels answers late. If another browser was
    /// opened meanwhile, the answer closes nothing of it and asks nothing.
    @Test func anAnswerOfTheCurrentBrowserAsksAndCloses() {
        var events: [String] = []
        let result = WorkspaceCreateResult(workspace: UUID(), needsApproval: true)
        DirectoryBrowserView.finishAdd(result, isCurrent: true,
                                       onAdded: { _ in events.append("added") }, onClose: { events.append("closed") })
        #expect(events == ["added", "closed"])
    }

    @Test func aLateAnswerOfABrowserThatIsNoLongerCurrentClosesAndAsksNothing() {
        var events: [String] = []
        let result = WorkspaceCreateResult(workspace: UUID(), needsApproval: true)
        DirectoryBrowserView.finishAdd(result, isCurrent: false,
                                       onAdded: { _ in events.append("added") }, onClose: { events.append("closed") })
        #expect(events.isEmpty)
    }

    @Test func noAnswerClosesNothing() {
        var events: [String] = []
        DirectoryBrowserView.finishAdd(nil, isCurrent: true,
                                       onAdded: { _ in events.append("added") }, onClose: { events.append("closed") })
        #expect(events.isEmpty)
    }

    @Test func theSheetRenders() async {
        let model = await model()
        let view = DirectoryBrowserView(model: model, macName: "This Mac", onClose: {})
        let size = NSHostingController(rootView: view).sizeThatFits(in: NSSize(width: 480, height: 520))
        #expect(size.width > 0 && size.height > 0)
    }

    @Test func aHeaderOffersPlusOnlyWhereTheStoreManages() {
        #expect(WorkspaceSectionView.addButtons(supportsManagement: true, add: {}).map(\.system) == ["plus"])
        #expect(WorkspaceSectionView.addButtons(supportsManagement: false, add: {}).isEmpty)
    }
}
