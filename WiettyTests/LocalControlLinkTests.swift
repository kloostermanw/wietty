import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// `LocalControlLink`, the app's link to the control channel of its own core,
/// against a real `LocalControlServer` on a socket in the temporary directory.
///
/// Every wait is bounded by `controlUntil` (ten seconds), and waits for something
/// the test has caused.
@Suite @MainActor struct LocalControlLinkTests {
    /// The events of a link, collected for a test to wait on.
    @MainActor
    private final class Events {
        var seen: [ControlLinkEvent] = []
        var finished = false

        init(of link: any ControlLink) {
            let events = link.events
            Task { @MainActor [self] in
                for await event in events { seen.append(event) }
                finished = true
            }
        }
    }

    @Test func aLinkToNoSocketClosesOnce() async throws {
        let link = LocalControlLink(path: NSTemporaryDirectory() + "none-\(UUID().uuidString.prefix(8)).sock")
        let events = Events(of: link)
        link.start()
        link.send(.hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the stream finishing") { events.finished }
        #expect(events.seen == [.closed])
        link.stop()
        #expect(events.seen == [.closed])
    }

    @Test func aLinkStoppedBeforeItStartedClosesOnce() async throws {
        let fixture = try ControlServerFixture()
        defer { fixture.server.stop() }
        let link = LocalControlLink(path: fixture.path)
        let events = Events(of: link)
        link.stop()
        link.stop()
        link.start()
        await controlUntil("the stream finishing") { events.finished }
        #expect(events.seen == [.closed])
        #expect(fixture.server.sessionsMade == 0)
    }

    /// A message above the limit is not sent and costs the link nothing, a message
    /// sent right after `start()` is not lost, and `stop()` makes the one `.closed`.
    @Test func aLinkSendsInOrderDropsWhatIsTooLargeAndClosesOnce() async throws {
        let fixture = try ControlServerFixture()
        defer { fixture.server.stop() }
        let link = LocalControlLink(path: fixture.path)
        let events = Events(of: link)
        let hello = ControlMessage.hello(protocolVersion: ControlProtocol.version)
        let agents = try #require(fixture.agents)
        let config = try #require(fixture.config)
        let groups = try #require(fixture.groups)
        let jobs = try #require(fixture.jobs)
        let notices = try #require(fixture.notices)
        let settings = try #require(fixture.settings)
        let state = try #require(fixture.workspaces)

        link.start()
        link.send(hello)
        await controlUntil("the handshake") { events.seen == [.message(hello), .message(agents), .message(config), .message(groups), .message(jobs), .message(notices), .message(settings), .message(state)] }

        let tooLarge = Data(#"{"x":""#.utf8)
            + Data(repeating: UInt8(ascii: "x"), count: ControlProtocol.maxMessageSize) + Data(#""}"#.utf8)
        link.send(.request(id: 1, method: ControlMethod.gitRefresh, params: tooLarge))
        link.send(.request(id: 2, method: ControlMethod.gitRefresh, params: ControlJSON.emptyObject))
        let answer = ControlMessage.response(id: 2, outcome: .success(ControlJSON.emptyObject))
        await controlUntil("the answer") { events.seen.last == .message(answer) }
        #expect(events.seen == [.message(hello), .message(agents), .message(config), .message(groups), .message(jobs), .message(notices), .message(settings), .message(state), .message(answer)])

        link.stop()
        link.stop()
        await controlUntil("the stream finishing") { events.finished }
        #expect(events.seen == [.message(hello), .message(agents), .message(config), .message(groups), .message(jobs), .message(notices), .message(settings), .message(state), .message(answer), .closed])
        await controlUntil("the session ending") { fixture.everySessionEnded }
    }

    /// The server stopping reaches the link as its one `.closed`.
    @Test func aLinkWhoseServerStopsClosesOnce() async throws {
        let fixture = try ControlServerFixture()
        let link = LocalControlLink(path: fixture.path)
        let events = Events(of: link)
        link.start()
        link.send(.hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the handshake") { events.seen.count == 8 }

        fixture.server.stop()
        await controlUntil("the stream finishing") { events.finished }
        #expect(events.seen.last == .closed)
        #expect(events.seen.filter { $0 == .closed }.count == 1)
    }

    /// A link nobody holds any more ends its connection.
    @Test func aReleasedLinkEndsItsConnection() async throws {
        let fixture = try ControlServerFixture()
        defer { fixture.server.stop() }
        var link: LocalControlLink? = LocalControlLink(path: fixture.path)
        link?.start()
        link?.send(.hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the session subscribing") { fixture.source.subscriberCount == 1 }

        link = nil
        await controlUntil("the session ending") { fixture.everySessionEnded && fixture.server.connectionCount == 0 }
    }

    /// The server refuses a link above its connection cap by closing it, with no
    /// word. The link says so once, as for any other end, and its owner then waits
    /// before it asks again (`LocalWorkspaces.retryDelay`).
    @Test func aLinkRefusedAtTheServersCapClosesOnce() async throws {
        let fixture = try ControlServerFixture(maxConnections: 1)
        defer { fixture.server.stop() }
        let first = LocalControlLink(path: fixture.path)
        let firstEvents = Events(of: first)
        first.start()
        first.send(.hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the first link's handshake") { firstEvents.seen.count == 8 }

        let refused = LocalControlLink(path: fixture.path)
        let events = Events(of: refused)
        refused.start()
        refused.send(.hello(protocolVersion: ControlProtocol.version))
        await controlUntil("the refused link's stream finishing") { events.finished }
        #expect(events.seen == [.closed])
        #expect(fixture.server.sessionsMade == 1)
        // The link that was there is left alone.
        #expect(firstEvents.seen.count == 8)
        first.stop()
        await controlUntil("the first link's stream finishing") { firstEvents.finished }
    }
}
