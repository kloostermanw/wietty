import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// What the old Edit workspace page does with a refused edit: the form refusals stay quiet
/// (the form stays in edit mode), every other one says why in the store's alert.
@Suite @MainActor struct ConfigEditReportTests {
    private func makeStore() -> ProjectStore {
        ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!, service: FakeTerminalService())
    }

    @Test func aRefusalTheFormShowsLeavesNoAlert() {
        for error in [ConfigEditError.emptyName, .nameTaken, .emptySlot, .slotTaken] {
            let store = makeStore()
            let applied = ConfigEditReport.run(on: store) { () throws(ConfigEditError) in throw error }
            #expect(!applied)
            #expect(store.lastError == nil, "\(error)")
        }
    }

    @Test func everyOtherRefusalPutsReadableWordsInTheAlert() {
        let errors: [ConfigEditError] = [.syncOff, .approvalPending, .unreadable, .unknownWorkspace, .unknownRow,
                                         .unknownItem, .itemGone, .badPosition, .writeFailed("disk is full")]
        for error in errors {
            let store = makeStore()
            let applied = ConfigEditReport.run(on: store) { () throws(ConfigEditError) in throw error }
            #expect(!applied)
            #expect(store.lastError?.isEmpty == false, "\(error)")
        }
        let store = makeStore()
        _ = ConfigEditReport.run(on: store) { () throws(ConfigEditError) in throw .writeFailed("disk is full") }
        #expect(store.lastError == "disk is full")
    }

    @Test func anErrorThatIsNotAConfigEditErrorIsReportedToo() {
        struct Foreign: LocalizedError { var errorDescription: String? { "foreign words" } }
        let store = makeStore()
        let applied = ConfigEditReport.run(on: store) { throw Foreign() }
        #expect(!applied)
        #expect(store.lastError == "foreign words")
    }

    @Test func anAppliedEditIsTrueAndQuiet() {
        let store = makeStore()
        #expect(ConfigEditReport.run(on: store) { })
        #expect(store.lastError == nil)
    }

    @Test func aRealRefusalOfTheStoreReachesTheAlert() throws {
        let store = makeStore()
        let folder = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = try store.addProject(url: folder).id
        #expect(!ConfigEditReport.run(on: store) { try store.addTerminalRow(slot: "x", for: id) })
        #expect(store.lastError == ConfigEditReport.words(for: .syncOff))
    }
}
