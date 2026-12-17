import Foundation
import Observation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// When the window sends its terminal profile to its own server.
@MainActor
@Suite struct TerminalProfileSenderTests {
    private struct Refused: Error {}

    /// Records every send, can hold the next one until released, and can be made to throw.
    @MainActor private final class Wire {
        var sent: [TerminalProfile] = []
        var holds = false
        var fails = false
        /// What a failing send throws.
        var error: any Error = Refused()
        private var held: [CheckedContinuation<Void, Never>] = []

        func send(_ profile: TerminalProfile) async throws {
            sent.append(profile)
            if holds { await withCheckedContinuation { held.append($0) } }
            if fails { throw error }
        }

        /// Lets every held send end.
        func release() {
            holds = false
            let waiting = held
            held = []
            for continuation in waiting { continuation.resume() }
        }

        /// Whether a send is being held now.
        var isHolding: Bool { !held.isEmpty }
    }

    @MainActor private struct Rig {
        let wire = Wire()
        let profile = Box(TerminalProfile.ghosttyDefault)
        let logged = Box<[String]>([])
        let sender: TerminalProfileSender

        init() {
            let wire = wire, profile = profile, logged = logged
            sender = TerminalProfileSender(current: { profile.value }, send: { try await wire.send($0) },
                                           log: { logged.value.append($0) })
        }

        /// Until no request is out: each one ended, and any follow up it started.
        func settle() async {
            while let request = sender.inFlight { await request.value }
        }

        /// Until the request that is out is being held by the wire.
        func untilHeld() async {
            while !wire.isHolding { await Task.yield() }
        }
    }

    @MainActor private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private static func profile(background b: UInt8) -> TerminalProfile {
        var profile = TerminalProfile.ghosttyDefault
        profile.background = .init(r: b, g: b, b: b)
        return profile
    }

    @Test func connectingSendsTheCurrentProfileOnce() async {
        let rig = Rig()
        rig.profile.value = Self.profile(background: 1)
        rig.sender.connected()
        await rig.settle()
        #expect(rig.wire.sent == [Self.profile(background: 1)])
    }

    @Test func aChangeBeforeConnectingSendsNothing() async {
        let rig = Rig()
        rig.profile.value = Self.profile(background: 1)
        rig.sender.changed()
        await rig.settle()
        #expect(rig.wire.sent.isEmpty)
        #expect(rig.sender.inFlight == nil)
    }

    @Test func aChangeToTheConfirmedProfileSendsNothing() async {
        let rig = Rig()
        rig.sender.connected()
        await rig.settle()
        rig.sender.changed()
        await rig.settle()
        #expect(rig.wire.sent == [.ghosttyDefault])
    }

    @Test func aChangeToAnotherProfileSendsIt() async {
        let rig = Rig()
        rig.sender.connected()
        await rig.settle()
        rig.profile.value = Self.profile(background: 2)
        rig.sender.changed()
        await rig.settle()
        #expect(rig.wire.sent == [.ghosttyDefault, Self.profile(background: 2)])
    }

    @Test func changesWhileARequestIsOutGiveOneMoreWithTheLastProfile() async {
        let rig = Rig()
        rig.wire.holds = true
        rig.sender.connected()
        await rig.untilHeld()
        for background: UInt8 in [3, 4, 5] {
            rig.profile.value = Self.profile(background: background)
            rig.sender.changed()
        }
        #expect(rig.wire.sent == [.ghosttyDefault])
        rig.wire.release()
        await rig.settle()
        #expect(rig.wire.sent == [.ghosttyDefault, Self.profile(background: 5)])
    }

    @Test func aNewConnectionSendsAgainAlsoTheSameProfile() async {
        let rig = Rig()
        rig.sender.connected()
        await rig.settle()
        rig.sender.disconnected()
        rig.sender.changed()
        await rig.settle()
        #expect(rig.wire.sent == [.ghosttyDefault])
        rig.sender.connected()
        await rig.settle()
        #expect(rig.wire.sent == [.ghosttyDefault, .ghosttyDefault])
    }

    @Test func aFailedSendConfirmsNothingAndIsNotRetriedByItself() async {
        let rig = Rig()
        rig.wire.fails = true
        rig.sender.connected()
        await rig.settle()
        #expect(rig.wire.sent == [.ghosttyDefault])
        rig.wire.fails = false
        rig.sender.changed()
        await rig.settle()
        #expect(rig.wire.sent == [.ghosttyDefault, .ghosttyDefault])
    }

    /// A send that was out when the link dropped confirms nothing for the next link.
    @Test func aSendOfTheLastConnectionConfirmsNothingForTheNext() async {
        let rig = Rig()
        rig.wire.holds = true
        rig.sender.connected()
        await rig.untilHeld()
        rig.sender.disconnected()
        rig.sender.connected()
        rig.wire.release()
        await rig.settle()
        #expect(rig.wire.sent == [.ghosttyDefault, .ghosttyDefault])
    }

    // MARK: The log

    /// A refusal is logged with its code and message, once per message per connection.
    @Test func aRefusalIsLoggedOncePerMessagePerConnection() async {
        let rig = Rig()
        rig.wire.fails = true
        rig.wire.error = ControlError(code: "invalid", message: "Invalid enquiry.")
        rig.sender.connected()
        await rig.settle()
        #expect(rig.logged.value.count == 1)
        #expect(rig.logged.value.first?.contains("invalid") == true)
        #expect(rig.logged.value.first?.contains("Invalid enquiry.") == true)

        rig.sender.changed()
        await rig.settle()
        #expect(rig.wire.sent.count == 2)
        #expect(rig.logged.value.count == 1)

        rig.wire.error = ControlError(code: "invalid", message: "Invalid palette.")
        rig.sender.changed()
        await rig.settle()
        #expect(rig.logged.value.count == 2)
        #expect(rig.logged.value.last?.contains("Invalid palette.") == true)

        rig.wire.error = ControlError(code: "invalid", message: "Invalid enquiry.")
        rig.sender.disconnected()
        rig.sender.connected()
        await rig.settle()
        #expect(rig.logged.value.count == 3)
        #expect(rig.logged.value.last?.contains("Invalid enquiry.") == true)
    }

    /// Any other failure says only that the request failed, with nothing of the error.
    @Test func anotherFailureIsLoggedWithoutItsDescription() async {
        struct Secretive: LocalizedError { var errorDescription: String? { "do not repeat me" } }
        let rig = Rig()
        rig.wire.fails = true
        rig.wire.error = Secretive()
        rig.sender.connected()
        await rig.settle()
        #expect(rig.logged.value.count == 1)
        #expect(rig.logged.value.first?.contains("do not repeat me") == false)
    }

    @Test func aSuccessLogsNothing() async {
        let rig = Rig()
        rig.sender.connected()
        await rig.settle()
        #expect(rig.logged.value.isEmpty)
    }

    // MARK: Following the store

    /// Whether a store state is the one the sender sends on.
    @Test func onlyTheConnectedStateCountsAsConnected() {
        #expect(TerminalProfileSender.isConnected(.connected))
        #expect(!TerminalProfileSender.isConnected(.connecting))
        #expect(!TerminalProfileSender.isConnected(.unreachable))
        #expect(!TerminalProfileSender.isConnected(.unauthorized))
        #expect(!TerminalProfileSender.isConnected(.incompatible(server: 1, client: 2)))
    }
    /// A store's state as `follow` reads it, set by the test.
    @MainActor @Observable final class StoreState {
        var state: WorkspaceStoreState = .connecting
    }

    /// Follows `state` until `body` is done, then ends the loop.
    private func following(_ rig: Rig, _ state: StoreState, _ body: () async -> Void) async {
        let sender = rig.sender
        let follow = Task { await TerminalProfileSender.follow(state: { state.state }, with: sender) }
        await body()
        follow.cancel()
        // Wakes the loop, which then sees the cancellation and ends.
        state.state = state.state == .unauthorized ? .unreachable : .unauthorized
        await follow.value
    }

    /// Each connection the loop sees sends the profile; a drop in between sends nothing.
    @Test func followingSendsOnEachConnection() async {
        let rig = Rig()
        let state = StoreState()
        await following(rig, state) {
            state.state = .connected
            await controlUntil("the first send") { rig.wire.sent.count == 1 }
            await rig.settle()
            state.state = .unreachable
            await controlUntil("the drop seen") { rig.sender.inFlight == nil }
            for _ in 0..<5 { await Task.yield() }
            #expect(rig.wire.sent.count == 1)
            state.state = .connected
            await controlUntil("the second send") { rig.wire.sent.count == 2 }
        }
        #expect(rig.wire.sent == [.ghosttyDefault, .ghosttyDefault])
    }

    /// The store drops and connects again before the loop looks (a restarted server):
    /// the one wake finds it connected as before, which is still a new connection, so
    /// the new server is sent the profile.
    @Test func aDropAndAReconnectWithinOneWakeSendsAgain() async {
        let rig = Rig()
        let state = StoreState()
        await following(rig, state) {
            state.state = .connected
            await controlUntil("the first send") { rig.wire.sent.count == 1 }
            await rig.settle()
            // In one turn: the loop is woken once, and looks after both.
            state.state = .unreachable
            state.state = .connecting
            state.state = .connected
            await controlUntil("the send on the new connection") { rig.wire.sent.count == 2 }
            await rig.settle()
        }
        #expect(rig.wire.sent == [.ghosttyDefault, .ghosttyDefault])
    }
}
