import Foundation
import Observation
import Testing
import WiettyShared
@testable import Wietty

/// The two observers of connected Macs' states, on the package's real stores: which
/// store each listens to as connections are added, edited and removed. The stores
/// are on links the test serves, and are held in an observable set as the
/// controller holds them.
///
/// An observer reads a turn after a change. A test that waits for news waits for the
/// call it causes; a test that says nothing came reads the stores itself (`read()`),
/// which is what the observer would have done.
@MainActor
@Suite struct RemoteObserverTests {
    /// The stores by connection, as `WorkspaceStoresController.stores` is.
    @Observable
    final class Stores {
        var stores: [UUID: WorkspaceStore] = [:]
    }

    /// What an observer was called with, in order.
    private final class Calls<Value> {
        var values: [Value] = []
    }

    private let connection = RemoteConnection(id: UUID(), name: "Studio", host: "127.0.0.1",
                                              port: 9, token: "not-a-token")
    private let workspace = UUID()
    private let row = UUID()

    /// A state with one workspace and one row carrying `session`.
    private func state(session: String, attention: Bool = false) -> [Workspace] {
        [Workspace(id: workspace, name: "site", terminals: [
            TerminalRow(id: row, session: session, label: "zsh", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: attention),
        ])]
    }

    /// A connected store that holds nothing yet, as one just made does.
    private func served() async -> ServedStore {
        let served = ServedStore(connection: connection)
        await served.connect()
        return served
    }

    // MARK: - Rows

    @Test func rowsOfEveryStateAreHandedOver() async {
        let stores = Stores()
        let calls = Calls<[RemoteRow]>()
        let observer = RemoteRowsObserver { _, rows in calls.values.append(rows) }
        observer.start(stores: { stores.stores })
        let first = await served()
        stores.stores[connection.id] = first.store
        // What the store holds when it is first seen: nothing.
        await controlUntil("the store being seen") { calls.values.last == [] }

        await first.send(state(session: "old"))
        await controlUntil("the rows") { calls.values.last == [RemoteRow(id: row, sessionId: "old")] }
        await first.send(state(session: "new"))
        await controlUntil("the new rows") { calls.values.last == [RemoteRow(id: row, sessionId: "new")] }
        first.store.stop()
    }

    /// An edited connection gets a new store under its old id. The observer has to
    /// listen to that one, or the selection stops following the connection's rows
    /// until the app is launched again.
    @Test func rowsOfAnEditedConnectionsNewStoreAreHandedOver() async {
        let stores = Stores()
        let calls = Calls<[RemoteRow]>()
        let observer = RemoteRowsObserver { _, rows in calls.values.append(rows) }
        observer.start(stores: { stores.stores })
        let first = await served()
        stores.stores[connection.id] = first.store
        await first.send(state(session: "old"))
        await controlUntil("the rows") { calls.values.last == [RemoteRow(id: row, sessionId: "old")] }

        let second = await served()
        stores.stores[connection.id] = second.store
        await second.send(state(session: "new"))
        await controlUntil("the new store's rows") {
            calls.values.last == [RemoteRow(id: row, sessionId: "new")]
        }
        // The store that was replaced is no longer listened to.
        let count = calls.values.count
        await first.send(state(session: "stale"))
        observer.read()
        #expect(calls.values.count == count)
        first.store.stop()
        second.store.stop()
    }

    @Test func aRemovedConnectionsRowsAreNoLongerHandedOver() async {
        let stores = Stores()
        let calls = Calls<[RemoteRow]>()
        let observer = RemoteRowsObserver { _, rows in calls.values.append(rows) }
        observer.start(stores: { stores.stores })
        let first = await served()
        stores.stores[connection.id] = first.store
        await controlUntil("the store being seen") { !calls.values.isEmpty }

        stores.stores[connection.id] = nil
        observer.read()
        let count = calls.values.count
        await first.send(state(session: "late"))
        observer.read()
        #expect(calls.values.count == count)
        first.store.stop()
    }

    // MARK: - Bells

    @Test func aBellOfAConnectionIsReported() async {
        let stores = Stores()
        let calls = Calls<RemoteBellDiff>()
        let observer = RemoteBellObserver { _, diff in calls.values.append(diff) }
        observer.start(stores: { stores.stores })
        let first = await served()
        stores.stores[connection.id] = first.store
        observer.read()

        await first.send(state(session: "s"))
        observer.read()
        await first.send(state(session: "s", attention: true))
        await controlUntil("the bell") { calls.values.last?.ringing.map(\.sessionId) == ["s"] }
        #expect(calls.values.count == 1)
        first.store.stop()
    }

    /// The same for bells: after an edit the new store is the one that rings.
    @Test func aBellOfAnEditedConnectionsNewStoreIsReported() async {
        let stores = Stores()
        let calls = Calls<RemoteBellDiff>()
        let observer = RemoteBellObserver { _, diff in calls.values.append(diff) }
        observer.start(stores: { stores.stores })
        let first = await served()
        stores.stores[connection.id] = first.store
        observer.read()
        await first.send(state(session: "s"))
        observer.read()

        let second = await served()
        stores.stores[connection.id] = second.store
        observer.read()
        // The new store's first state is adopted in silence, as any connection's.
        await second.send(state(session: "s"))
        observer.read()
        #expect(calls.values.isEmpty)
        await second.send(state(session: "s", attention: true))
        await controlUntil("the bell") { calls.values.last?.ringing.map(\.sessionId) == ["s"] }
        #expect(calls.values.count == 1)
        // The store that was replaced is no longer listened to.
        await first.send(state(session: "s", attention: true))
        observer.read()
        #expect(calls.values.count == 1)
        first.store.stop()
        second.store.stop()
    }

    /// A store just made holds no state. That nothing is not the connection's first
    /// state: the real first one is, and it is adopted in silence, so a Mac whose
    /// agent has been waiting for an hour is not announced as news at launch.
    @Test func theFirstStateOfAConnectionIsAdoptedInSilence() async {
        let stores = Stores()
        let calls = Calls<RemoteBellDiff>()
        let observer = RemoteBellObserver { _, diff in calls.values.append(diff) }
        observer.start(stores: { stores.stores })
        let first = await served()
        stores.stores[connection.id] = first.store
        observer.read()
        await first.send(state(session: "s", attention: true))
        observer.read()
        #expect(calls.values.isEmpty)
        // And it was adopted: the flag going off is news.
        await first.send(state(session: "s"))
        await controlUntil("the cleared bell") { calls.values.last?.cleared == ["s"] }
        first.store.stop()
    }

    // MARK: - The watch

    /// Several states within one turn are one reading, of the last of them, and a
    /// list that reads the same as the last time is not told of again.
    @Test func aReadingTellsOnlyOfWhatIsDifferent() async {
        let stores = Stores()
        let calls = Calls<(workspaces: [Workspace], first: Bool)>()
        let watch = WorkspaceStoresWatch(stores: { stores.stores },
                                         onWorkspaces: { _, workspaces, first in
                                             calls.values.append((workspaces, first))
                                         })
        watch.start()
        let first = await served()
        stores.stores[connection.id] = first.store
        watch.read()
        #expect(calls.values.count == 1)
        #expect(calls.values.last?.first == true)

        watch.read()
        #expect(calls.values.count == 1)
        await first.send(state(session: "a"))
        watch.read()
        watch.read()
        #expect(calls.values.count == 2)
        #expect(calls.values.last?.workspaces == state(session: "a"))
        #expect(calls.values.last?.first == false)
        first.store.stop()
    }

    /// A store that went is said to be gone, and one that replaces another under
    /// the same id is said to be gone before it is found as a first one.
    @Test func aStoreThatWentOrWasReplacedIsSaidToBeGone() async {
        let stores = Stores()
        let events = Calls<String>()
        let watch = WorkspaceStoresWatch(stores: { stores.stores },
                                         onWorkspaces: { _, _, first in
                                             events.values.append(first ? "first" : "changed")
                                         },
                                         onGone: { _ in events.values.append("gone") })
        watch.start()
        let first = await served()
        let second = await served()
        stores.stores[connection.id] = first.store
        watch.read()
        stores.stores[connection.id] = second.store
        watch.read()
        stores.stores[connection.id] = nil
        watch.read()
        #expect(events.values == ["first", "gone", "first", "gone"])
        first.store.stop()
        second.store.stop()
    }
}
