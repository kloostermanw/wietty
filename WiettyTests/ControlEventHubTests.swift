import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What one subscriber of a hub was handed, in order.
@MainActor
private final class Received {
    var messages: [ControlMessage] = []

    var events: [ControlEvent] {
        messages.compactMap {
            guard case let .event(name, value) = $0 else { return nil }
            return ControlEvent(name: name, value: value)
        }
    }
}

@MainActor
@Suite struct ControlEventHubTests {
    private func makeFolder() -> URL {
        let url = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent("proj")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A store with one workspace on the fake service and one row with a session.
    private func makeStore() async throws -> (store: ProjectStore, row: TerminalRef) {
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService(), gitProvider: FakeGitInfoProvider())
        store.addProject(url: makeFolder())
        let row = try await store.openSessionThrowing(for: store.projects[0], kind: .terminal, show: false)
        return (store, row)
    }

    private func listen(_ hub: ControlEventHub, showTerminal: Bool) -> (id: UUID, received: Received) {
        let received = Received()
        let id = hub.subscribe(showTerminal: showTerminal) { received.messages.append($0) }
        return (id, received)
    }

    // MARK: - Mapping

    @Test func eachStoreEventMapsToItsEvents() async throws {
        let (store, row) = try await makeStore()
        let project = store.projects[0]

        #expect(ControlEventHub.events(for: .bell(project: project, ref: row), in: store)
                == [.bell(terminal: row.id)])
        #expect(ControlEventHub.events(for: .notification(project: project, ref: row,
                                                          title: "Build", body: "failed"), in: store)
                == [.notification(terminal: row.id, title: "Build", body: "failed")])
        let record = ProgramStatusRecord(state: .blocked, kind: .question, app: "agent", msg: "go on?")
        #expect(ControlEventHub.events(for: .programStatus(project: project, ref: row, record: record), in: store)
                == [.programStatus(terminal: row.id, status: ControlStateEncoder.status(record))])
        #expect(ControlEventHub.events(for: .attentionCleared([row.id]), in: store)
                == [.attentionCleared(terminal: row.id)])
        #expect(ControlEventHub.events(for: .showTerminal(sessionId: row.sessionId), in: store)
                == [.showTerminal(terminal: row.id)])
    }

    @Test func aShowForASessionNoRowHasIsDropped() async throws {
        let (store, _) = try await makeStore()
        #expect(ControlEventHub.events(for: .showTerminal(sessionId: "no-such-session"), in: store).isEmpty)
    }

    @Test func attentionClearedOfThreeIdsIsThreeEventsInIdOrder() async throws {
        let (store, _) = try await makeStore()
        let ids: Set<UUID> = [UUID(), UUID(), UUID()]
        let sorted = ids.sorted { $0.uuidString < $1.uuidString }

        #expect(ControlEventHub.events(for: .attentionCleared(ids), in: store)
                == sorted.map { .attentionCleared(terminal: $0) })
    }

    // MARK: - Delivery

    /// Through the store's own paths, not only its sink: a bell raises the flag and
    /// the event, and visiting the row clears it.
    @Test func theStoresEventsReachEverySubscriberInOrder() async throws {
        let (store, row) = try await makeStore()
        let hub = ControlEventHub(store: store)
        let (_, first) = listen(hub, showTerminal: false)
        let (_, second) = listen(hub, showTerminal: true)
        #expect(hub.subscriberCount == 2)

        store.handle(.bell(sessionId: row.sessionId))
        store.handle(.notification(sessionId: row.sessionId, title: "Build", body: "done"))
        try await store.activateThrowing(row, in: store.projects[0], show: false)

        let expected: [ControlEvent] = [
            .bell(terminal: row.id),
            .notification(terminal: row.id, title: "Build", body: "done"),
            .attentionCleared(terminal: row.id),
        ]
        #expect(first.events == expected)
        #expect(second.events == expected)
        #expect(first.messages == (try expected.map { try $0.message() }))
    }

    @Test func showTerminalReachesOnlyASubscriberThatAskedForIt() async throws {
        let (store, row) = try await makeStore()
        let hub = ControlEventHub(store: store)
        let (_, local) = listen(hub, showTerminal: true)
        let (_, remote) = listen(hub, showTerminal: false)

        store.events.emit(.showTerminal(sessionId: row.sessionId))
        store.events.emit(.bell(project: store.projects[0], ref: row))

        #expect(local.events == [.showTerminal(terminal: row.id), .bell(terminal: row.id)])
        #expect(remote.events == [.bell(terminal: row.id)])
    }

    @Test func anUnsubscribedSubscriberGetsNothing() async throws {
        let (store, row) = try await makeStore()
        let hub = ControlEventHub(store: store)
        let (id, gone) = listen(hub, showTerminal: true)
        let (_, kept) = listen(hub, showTerminal: true)

        hub.unsubscribe(id)
        #expect(hub.subscriberCount == 1)
        store.events.emit(.bell(project: store.projects[0], ref: row))
        store.events.emit(.showTerminal(sessionId: row.sessionId))

        #expect(gone.messages.isEmpty)
        #expect(kept.events == [.bell(terminal: row.id), .showTerminal(terminal: row.id)])
    }

    /// A notification's body is the program's, so it can be larger than a message
    /// may be. That one is dropped, and the next event still goes out.
    @Test func anOversizedNotificationIsDropped() async throws {
        let (store, row) = try await makeStore()
        let hub = ControlEventHub(store: store)
        let (_, received) = listen(hub, showTerminal: false)

        let body = String(repeating: "x", count: ControlProtocol.maxMessageSize)
        store.events.emit(.notification(project: store.projects[0], ref: row, title: "big", body: body))
        store.events.emit(.bell(project: store.projects[0], ref: row))

        #expect(received.events == [.bell(terminal: row.id)])
    }

    /// The largest body that fits is sent: the limit is on the message, not the body.
    @Test func aNotificationThatJustFitsIsSent() async throws {
        let (store, row) = try await makeStore()
        let hub = ControlEventHub(store: store)
        let (_, received) = listen(hub, showTerminal: false)

        let probe = try ControlEvent.notification(terminal: row.id, title: "t", body: "").message()
        let envelope = ControlCodec.text(for: probe).utf8.count
        let body = String(repeating: "x", count: ControlProtocol.maxMessageSize - envelope)
        store.events.emit(.notification(project: store.projects[0], ref: row, title: "t", body: body))
        let tooBig = body + "x"
        store.events.emit(.notification(project: store.projects[0], ref: row, title: "t", body: tooBig))

        #expect(received.events == [.notification(terminal: row.id, title: "t", body: body)])
    }

    // MARK: - The hub's handler in the store's sink

    @Test func aHubHasOneHandlerInTheSinkAndAStoppedHubHasNone() async throws {
        let (store, _) = try await makeStore()
        let before = store.events.handlerCount
        let hub = ControlEventHub(store: store)
        #expect(store.events.handlerCount == before + 1)
        let (_, received) = listen(hub, showTerminal: false)

        hub.stop()
        #expect(store.events.handlerCount == before)
        #expect(hub.subscriberCount == 0)
        store.handle(.bell(sessionId: store.projects[0].terminals[0].sessionId))
        #expect(received.messages.isEmpty)
        hub.stop()
        #expect(store.events.handlerCount == before)
    }

    @Test func aHubThatIsGoneHasNoHandlerInTheSink() async throws {
        let (store, _) = try await makeStore()
        let before = store.events.handlerCount
        var hub: ControlEventHub? = ControlEventHub(store: store)
        #expect(store.events.handlerCount == before + 1)
        weak var weakHub = hub

        hub = nil
        // An isolated deinit runs on the main actor, which this test is on, once the
        // last reference is gone.
        for _ in 0..<100 where weakHub != nil { await Task.yield() }
        #expect(weakHub == nil)
        #expect(store.events.handlerCount == before)
    }
}
