import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// What the service asked to be shown, and the frontend's side of it when a test
/// wants one: `TerminalSelection` honours a request and tells the service.
@MainActor
private final class Pane {
    var requests: [String?] = []
}

/// The place on screen a displayed terminal keeps for its replacement
/// (`GhosttyService.keepPlace(of:)`), driven on the service itself, in the orders
/// the store does not produce today.
@MainActor
@Suite struct GhosttyServiceKeptPlaceTests {
    private let folder = URL(fileURLWithPath: "/tmp")

    private func make() -> (service: GhosttyService, pane: Pane) {
        let pane = Pane()
        let service = GhosttyService(host: FakeSurfaceHost(), readDelay: 0,
                                     onOutput: { _, _ in },
                                     onDisplayRequest: { pane.requests.append($0) },
                                     onTerminated: { _ in })
        return (service, pane)
    }

    /// Two terminals, A on screen, and nothing asked yet.
    private func makeTwo() async throws -> (service: GhosttyService, pane: Pane, a: String, b: String) {
        let (service, pane) = make()
        let a = try await service.open(folder: folder, existingWindowId: nil, command: nil).sessionId
        let b = try await service.open(folder: folder, existingWindowId: nil, command: nil).sessionId
        service.displayedSessionChanged(from: nil, to: a)
        pane.requests = []
        return (service, pane, a, b)
    }

    /// Everything queued on the main queue before this call has run when it returns.
    private func afterThisTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func replace(_ session: String, in service: GhosttyService) async throws -> String {
        try await service.open(folder: folder, existingWindowId: nil, command: nil,
                               show: false, replacing: session).sessionId
    }

    @Test func aReplacementOfTheDisplayedTerminalIsShownInItsPlace() async throws {
        let (service, pane, a, _) = try await makeTwo()
        defer { service.closeAll() }
        await service.keepPlace(of: a)
        try await service.close(sessionId: a)
        #expect(pane.requests.isEmpty)
        let new = try await replace(a, in: service)
        #expect(pane.requests == [new])
        // The expiry finds nothing left to give up.
        await afterThisTurn()
        #expect(pane.requests == [new])
    }

    /// Keeping a place twice does not forget that it was vacated in between.
    @Test func keepingAVacatedPlaceAgainStillShowsTheReplacement() async throws {
        let (service, pane, a, _) = try await makeTwo()
        defer { service.closeAll() }
        await service.keepPlace(of: a)
        try await service.close(sessionId: a)
        await service.keepPlace(of: a)
        let new = try await replace(a, in: service)
        #expect(pane.requests == [new])
    }

    /// A place kept with no replacement following does not swallow the request of an
    /// ordinary close later on.
    @Test func aPlaceNobodyTookDoesNotSwallowALaterClose() async throws {
        let (service, pane, a, b) = try await makeTwo()
        defer { service.closeAll() }
        await service.keepPlace(of: a)
        await afterThisTurn()
        #expect(pane.requests.isEmpty)

        try await service.close(sessionId: a)
        #expect(pane.requests == [b])
    }

    /// A place that was vacated and then not taken: the request the close held back
    /// is raised once the turn is over, so the pane is not left on a terminal that
    /// is gone.
    @Test func aVacatedPlaceNobodyTookAsksForAnotherTerminalAfterAll() async throws {
        let (service, pane, a, b) = try await makeTwo()
        defer { service.closeAll() }
        await service.keepPlace(of: a)
        try await service.close(sessionId: a)
        #expect(pane.requests.isEmpty)
        await afterThisTurn()
        #expect(pane.requests == [b])

        // And the replacement that comes too late is opened like any other.
        _ = try await replace(a, in: service)
        #expect(pane.requests == [b])
    }

    /// The user puts B on screen between the close and the open. That choice
    /// stands: nothing is asked for the replacement, then or after the turn.
    @Test func aSelectionMadeMeanwhileIsNotOverridden() async throws {
        let (service, pane, a, b) = try await makeTwo()
        defer { service.closeAll() }
        await service.keepPlace(of: a)
        try await service.close(sessionId: a)
        service.displayedSessionChanged(from: a, to: b)
        _ = try await replace(a, in: service)
        #expect(pane.requests.isEmpty)
        await afterThisTurn()
        #expect(pane.requests.isEmpty)
    }

    /// A terminal that is not on screen has no place to keep.
    @Test func aTerminalThatIsNotDisplayedKeepsNoPlace() async throws {
        let (service, pane, _, b) = try await makeTwo()
        defer { service.closeAll() }
        await service.keepPlace(of: b)
        try await service.close(sessionId: b)
        _ = try await replace(b, in: service)
        #expect(pane.requests.isEmpty)
        await afterThisTurn()
        #expect(pane.requests.isEmpty)
    }

    @Test func closingEverythingClearsAKeptPlace() async throws {
        let (service, pane, a, _) = try await makeTwo()
        await service.keepPlace(of: a)
        try await service.close(sessionId: a)
        service.closeAll()
        #expect(pane.requests == [nil])
        await afterThisTurn()
        #expect(pane.requests == [nil])
    }
}
