import AppKit
import Foundation
import SwiftUI
import Testing
import WiettyShared
@testable import Wietty

/// The groups sheet of one section: every change is one request on the section's
/// store, naming its group by id, and a failure is the section's message.
@MainActor
@Suite struct ManageGroupsModelTests {
    private let work = GroupItem(id: UUID(), name: "Work")
    private let home = GroupItem(id: UUID(), name: "Home")
    private let side = GroupItem(id: UUID(), name: "Side")

    private func sheet(groups: [GroupItem]? = nil) async -> (ServedStore, ManageGroupsModel) {
        let served = ServedStore()
        await served.connect([])
        await served.send(groups: GroupList(groups: groups ?? [work, home, side]))
        return (served, ManageGroupsModel(store: served.store, requests: SectionRequests()))
    }

    @Test func theGroupsAreTheStoresInItsOrder() async {
        let (served, model) = await sheet()
        #expect(model.groups == [work, home, side])
        served.store.stop()
    }

    /// A store with no `groups` part has none to list.
    @Test func aStoreWithoutAGroupsPartListsNone() async {
        let served = ServedStore()
        await served.connect([])
        #expect(ManageGroupsModel(store: served.store, requests: SectionRequests()).groups.isEmpty)
        served.store.stop()
    }

    @Test func addSendsTheTrimmedName() async {
        let (served, model) = await sheet()
        model.add(named: "  Later  ")
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.groupCreate)
        #expect(request?.params == #"{"name":"Later"}"#)
        served.store.stop()
    }

    @Test func renameSendsTheGroupAndTheTrimmedName() async {
        let (served, model) = await sheet()
        model.rename(work.id, to: " Office ")
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.groupRename)
        #expect(request?.params == #"{"group":"\#(work.id.uuidString)","name":"Office"}"#)
        served.store.stop()
    }

    @Test func deleteSendsTheGroup() async {
        let (served, model) = await sheet()
        model.delete(home.id)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.groupDelete)
        #expect(request?.params == #"{"group":"\#(home.id.uuidString)"}"#)
        served.store.stop()
    }

    @Test func moveSendsTheGroupAndTheOneItLandsBefore() async {
        let (served, model) = await sheet()
        model.move(side.id, before: work.id)
        var request = await served.request(1)
        #expect(request?.method == ControlMethod.groupMove)
        #expect(request?.params == #"{"before":"\#(work.id.uuidString)","group":"\#(side.id.uuidString)"}"#)
        served.answer(request)
        model.move(work.id, before: nil)
        request = await served.request(2)
        #expect(request?.params == #"{"group":"\#(work.id.uuidString)"}"#)
        served.store.stop()
    }

    /// A blank name sends nothing, for a new group and for a rename: the next request
    /// the store sends is the one made after them.
    @Test func aBlankNameSendsNothing() async {
        let (served, model) = await sheet()
        #expect(model.add(named: "   ") == nil)
        #expect(model.rename(work.id, to: "") == nil)
        model.delete(work.id)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.groupDelete)
        #expect(served.requests.count == 1)
        served.store.stop()
    }

    /// A list's drag reports offsets, as `Array.move` takes them: they become one
    /// `group.move` naming the group it lands before, or none for the end, and a
    /// drop where the row already was sends nothing.
    @Test func aDragsOffsetsBecomeOneMove() {
        let ids = [work.id, home.id, side.id]
        #expect(ManageGroupsModel.move(fromOffsets: [2], toOffset: 0, in: ids) == GroupMove(group: side.id, before: work.id))
        #expect(ManageGroupsModel.move(fromOffsets: [0], toOffset: 3, in: ids) == GroupMove(group: work.id, before: nil))
        #expect(ManageGroupsModel.move(fromOffsets: [0], toOffset: 2, in: ids) == GroupMove(group: work.id, before: side.id))
        #expect(ManageGroupsModel.move(fromOffsets: [1], toOffset: 1, in: ids) == nil)
        #expect(ManageGroupsModel.move(fromOffsets: [1], toOffset: 2, in: ids) == nil)
        #expect(ManageGroupsModel.move(fromOffsets: [0, 1], toOffset: 3, in: ids) == nil)
    }

    @Test func aDragIsSentAsOneMove() async {
        let (served, model) = await sheet()
        model.move(fromOffsets: [2], toOffset: 0)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.groupMove)
        #expect(request?.params == #"{"before":"\#(work.id.uuidString)","group":"\#(side.id.uuidString)"}"#)
        served.store.stop()
    }

    /// A refused name is the section's message, with the server's words.
    @Test func aFailureIsTheSectionsMessage() async {
        let (served, model) = await sheet()
        let done = model.rename(work.id, to: "x")
        let request = await served.request(1)
        served.fail(request, ControlError(code: "invalid", message: "A name cannot be empty."))
        await done?.value
        #expect(model.requests.message == "A name cannot be empty.")
        served.store.stop()
    }

    /// The sheet draws, with groups and without.
    @Test func theSheetRenders() async {
        let (served, model) = await sheet()
        let filled = ManageGroupsSheet(model: model, macName: "This Mac", onDone: {})
        #expect(ImageRenderer(content: filled.frame(width: 420, height: 360)).nsImage != nil)
        let (emptyServed, empty) = await sheet(groups: [])
        let none = ManageGroupsSheet(model: empty, macName: "Studio", onDone: {})
        #expect(ImageRenderer(content: none.frame(width: 420, height: 360)).nsImage != nil)
        served.store.stop()
        emptyServed.store.stop()
    }
}

/// Selecting a group from a section's header is one `group.select` on its store.
@MainActor
@Suite struct SectionGroupSelectTests {
    /// A section offers the picker only where its store manages (a `groups` part
    /// arrived): a Mac of 2.1.0 gets no picker and no filter.
    @Test func theHeaderOffersAPickerOnlyWhereTheStoreManages() async {
        let work = GroupItem(id: UUID(), name: "Work")
        let served = ServedStore()
        await served.connect([])
        #expect(WorkspaceSectionView.groupItems(of: served.store) == nil)
        await served.send(groups: GroupList(groups: [work], selected: work.id))
        let items = WorkspaceSectionView.groupItems(of: served.store)
        #expect(items?.map(\.title) == ["All", "Work"])
        #expect(items?.filter(\.isSelected).map(\.id) == [work.id])
        served.store.stop()
    }

    @Test func selectingSendsTheGroupAndAllSendsNone() async {
        let work = GroupItem(id: UUID(), name: "Work")
        let served = ServedStore()
        await served.connect([])
        await served.send(groups: GroupList(groups: [work]))
        let management = WorkspaceManagement(store: served.store, requests: SectionRequests())
        management.selectGroup(work.id)
        var request = await served.request(1)
        #expect(request?.method == ControlMethod.groupSelect)
        #expect(request?.params == #"{"group":"\#(work.id.uuidString)"}"#)
        served.answer(request)
        management.selectGroup(nil)
        request = await served.request(2)
        #expect(request?.params == "{}")
        served.store.stop()
    }
}
