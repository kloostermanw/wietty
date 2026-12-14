import Foundation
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
        private var held: [CheckedContinuation<Void, Never>] = []

        func send(_ profile: TerminalProfile) async throws {
            sent.append(profile)
            if holds { await withCheckedContinuation { held.append($0) } }
            if fails { throw Refused() }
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
        let sender: TerminalProfileSender

        init() {
            let wire = wire, profile = profile
            sender = TerminalProfileSender(current: { profile.value }, send: { try await wire.send($0) })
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

    // MARK: Following the store

    /// Whether a store state is the one the sender sends on.
    @Test func onlyTheConnectedStateCountsAsConnected() {
        #expect(TerminalProfileSender.isConnected(.connected))
        #expect(!TerminalProfileSender.isConnected(.connecting))
        #expect(!TerminalProfileSender.isConnected(.unreachable))
        #expect(!TerminalProfileSender.isConnected(.unauthorized))
        #expect(!TerminalProfileSender.isConnected(.incompatible(server: 1, client: 2)))
    }
}
