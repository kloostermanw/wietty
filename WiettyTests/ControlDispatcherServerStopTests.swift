import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// `server.stop` through `handle`: a local only method, answered before the handler runs.
@MainActor
@Suite struct ControlDispatcherServerStopTests {
    private final class Calls {
        var count = 0
    }

    @MainActor private struct Rig {
        let dispatcher: ControlDispatcher
        let calls = Calls()

        init(withHandler: Bool = true) {
            let store = SettingsFixture(config: .temporary()).store
            dispatcher = ControlDispatcher(store: store, primaryAddress: { nil })
            dispatcher.stopDelay = .zero
            let calls = calls
            if withHandler { dispatcher.onServerStop = { calls.count += 1 } }
        }

        func stop(local: Bool = true) async -> Result<Data, ControlError> {
            await dispatcher.handle(method: ControlMethod.serverStop, params: ControlJSON.emptyObject, local: local)
        }
    }

    @Test func serverStopIsUnknownToASessionThatIsNotLocal() async throws {
        let rig = Rig()
        let answer = await rig.stop(local: false)
        let expected = await rig.dispatcher.handle(method: "no.such.method", params: Data("{}".utf8), local: false)
        guard case let .failure(error) = answer, case let .failure(other) = expected else {
            Issue.record("not a failure")
            return
        }
        #expect(error.code == "unknown-method")
        #expect(error == other)
        try await Task.sleep(for: .milliseconds(30))
        #expect(rig.calls.count == 0)
    }

    @Test func serverStopWithoutAHandlerIsRefused() async {
        let rig = Rig(withHandler: false)
        guard case let .failure(error) = await rig.stop() else {
            Issue.record("not a failure")
            return
        }
        #expect(error.code == "failed")
        #expect(error.message == "This server cannot be stopped by request.")
    }

    @Test func serverStopAnswersAndThenCallsTheHandlerOnce() async throws {
        let rig = Rig()
        let answer = await rig.stop()
        #expect(try answer.get() == ControlJSON.emptyObject)
        #expect(rig.calls.count == 0)
        for _ in 0..<50 where rig.calls.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(rig.calls.count == 1)
    }

    @Test func aSecondServerStopIsAnsweredAndCallsNothingMore() async throws {
        let rig = Rig()
        let first = await rig.stop()
        let second = await rig.stop()
        #expect(try first.get() == ControlJSON.emptyObject)
        #expect(try second.get() == ControlJSON.emptyObject)
        for _ in 0..<50 where rig.calls.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(rig.calls.count == 1)
    }
}
