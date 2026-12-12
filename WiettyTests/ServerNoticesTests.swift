import Foundation
import Observation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The server's failures that nobody waits for, kept as a list of notices, and the
/// `lastError` bridge the window reads until piece 3.
@MainActor
@Suite struct ServerNoticesTests {
    // MARK: The list

    @Test func aSentenceIsRaisedWithANewId() throws {
        let notices = ServerNotices()
        let id = try #require(notices.raise("one"))
        #expect(notices.notices == [ServerNotice(id: id, message: "one")])
        #expect(notices.messages == ["one"])
    }

    @Test func anEqualSentenceRaisesNothingAndAnswersNil() throws {
        let notices = ServerNotices()
        let id = try #require(notices.raise("one"))
        #expect(notices.raise("one") == nil)
        #expect(notices.notices == [ServerNotice(id: id, message: "one")])
    }

    @Test func aDifferentSentenceIsAppendedAfterIt() throws {
        let notices = ServerNotices()
        let first = try #require(notices.raise("one"))
        let second = try #require(notices.raise("two"))
        #expect(first != second)
        #expect(notices.notices.map(\.id) == [first, second])
        #expect(notices.messages == ["one", "two"])
    }

    @Test func theTwentyFirstDropsTheFirst() throws {
        let notices = ServerNotices()
        #expect(ServerNotices.limit == 20)
        let ids = try (1...20).map { try #require(notices.raise("n\($0)")) }
        #expect(notices.notices.count == 20)
        let last = try #require(notices.raise("n21"))
        #expect(notices.notices.count == 20)
        #expect(notices.notices.map(\.id) == Array(ids.dropFirst()) + [last])
        #expect(notices.messages.first == "n2")
        // The dropped sentence is no longer open, so it can be raised again.
        #expect(notices.raise("n1") != nil)
        #expect(notices.messages.first == "n3")
    }

    @Test func dismissRemovesThatOne() throws {
        let notices = ServerNotices()
        let first = try #require(notices.raise("one"))
        let second = try #require(notices.raise("two"))
        notices.dismiss(id: first)
        #expect(notices.notices == [ServerNotice(id: second, message: "two")])
        // Dismissed, an equal sentence is raised again with a new id.
        let again = try #require(notices.raise("one"))
        #expect(again != first)
        #expect(notices.messages == ["two", "one"])
    }

    @Test func dismissOfAnUnknownIdDoesNothing() throws {
        let notices = ServerNotices()
        _ = try #require(notices.raise("one"))
        let before = notices.notices
        notices.dismiss(id: UUID())
        #expect(notices.notices == before)
    }

    @Test func dismissAllRemovesEveryOpenNoticeInOneChange() throws {
        let notices = ServerNotices()
        _ = try #require(notices.raise("one"))
        _ = try #require(notices.raise("two"))
        let changes = ChangeCount()
        func observe() {
            withObservationTracking { _ = notices.notices } onChange: { changes.add() }
        }
        observe()
        notices.dismissAll()
        #expect(notices.notices.isEmpty)
        #expect(changes.value == 1)
        // With none open it writes nothing.
        observe()
        notices.dismissAll()
        #expect(changes.value == 1)
    }

    // MARK: The bridge

    private func makeStore() -> ProjectStore {
        SettingsFixture(config: .temporary()).store
    }

    @Test func theBridgeAnswersNilWithNoneOpenAndTheNewestSentenceOtherwise() {
        let store = makeStore()
        #expect(store.notices.notices.isEmpty)
        #expect(store.lastError == nil)
        store.notices.raise("one")
        #expect(store.lastError == "one")
        store.notices.raise("two")
        #expect(store.lastError == "two")
    }

    @Test func settingASentenceThroughTheBridgeRaisesIt() {
        let store = makeStore()
        store.lastError = "one"
        #expect(store.notices.messages == ["one"])
        store.lastError = "two"
        #expect(store.notices.messages == ["one", "two"])
        store.lastError = "one"
        #expect(store.notices.messages == ["one", "two"])
        #expect(store.lastError == "two")
    }

    @Test func settingNilThroughTheBridgeDismissesEveryOpenNotice() {
        let store = makeStore()
        store.notices.raise("one")
        store.notices.raise("two")
        store.lastError = nil
        #expect(store.notices.notices.isEmpty)
        #expect(store.lastError == nil)
    }
}

/// How often an observation was told of a change. Told synchronously, on the main
/// actor that made the change.
private final class ChangeCount: @unchecked Sendable {
    private(set) var value = 0
    func add() { value += 1 }
}
