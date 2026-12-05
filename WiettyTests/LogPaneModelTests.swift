import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The pane's one feed: the log it shows is subscribed, and nothing else.
///
/// Over the package's real `WorkspaceStore` on a `FakeControlLink`, so what is
/// asserted is what goes on the wire: `log.subscribe` and `log.unsubscribe`.
@MainActor
@Suite struct LogPaneModelTests {
    private let workspace = UUID()

    private func ref(_ name: String, _ kind: JobKind = .process) -> ProcessLogRef {
        ProcessLogRef(section: .local, job: JobRef(workspace: workspace, kind: kind, name: name))
    }

    /// A store that is connected and carries jobs, so a feed subscribes at once.
    private func served() async -> ServedStore {
        let served = ServedStore()
        await served.connect()
        await served.send(jobs: [JobWorkspace(workspace: workspace)])
        return served
    }

    private func subscribes(_ request: SentRequest?, to name: String) -> Bool {
        guard let request else { return false }
        return request.method == ControlMethod.logSubscribe && request.params.contains("\"\(name)\"")
    }

    private func unsubscribes(_ request: SentRequest?, _ subscription: Int) -> Bool {
        guard let request else { return false }
        return request.method == ControlMethod.logUnsubscribe
            && request.params.contains("\(subscription)")
    }

    @Test func showingALogSubscribesToIt() async {
        let served = await served()
        let model = LogPaneModel()
        model.show(ref("npm"), store: served.store)
        #expect(model.feed?.job == ref("npm").job)
        #expect(subscribes(await served.request(1), to: "npm"))
    }

    @Test func theSameRefOnTheSameStoreKeepsItsFeed() async {
        let served = await served()
        let model = LogPaneModel()
        model.show(ref("npm"), store: served.store)
        served.answer(await served.request(1), #"{"subscription":1}"#)
        let feed = model.feed
        model.show(ref("npm"), store: served.store)
        #expect(model.feed === feed)
        // A second request would be a second subscribe or an unsubscribe. Ask for a
        // request of the test's own making and see it comes next.
        served.store.log(of: ref("probe").job).start()
        #expect(subscribes(await served.request(2), to: "probe"))
    }

    @Test func anotherRefUnsubscribesTheFirstAndSubscribesTheSecond() async {
        let served = await served()
        let model = LogPaneModel()
        model.show(ref("npm"), store: served.store)
        // Whether the store has read this answer yet or not, the first subscription is
        // let go of: at once by the feed's stop, or by the store when the answer of a
        // stopped feed arrives. So the order of those two requests is not asserted.
        served.answer(await served.request(1), #"{"subscription":1}"#)
        model.show(ref("lint", .check), store: served.store)
        let requests = [await served.request(2), await served.request(3)]
        #expect(requests.contains { unsubscribes($0, 1) })
        #expect(requests.contains { subscribes($0, to: "lint") })
        #expect(model.feed?.job == ref("lint", .check).job)
    }

    @Test func nilUnsubscribesAndShowsNone() async {
        let served = await served()
        let model = LogPaneModel()
        model.show(ref("npm"), store: served.store)
        served.answer(await served.request(1), #"{"subscription":1}"#)
        model.show(nil, store: served.store)
        #expect(model.feed == nil)
        #expect(unsubscribes(await served.request(2), 1))
    }

    /// An edited connection replaces the section's store: the log is the same, the
    /// feed is not, because the old one is on a store that is going away.
    @Test func anotherStoreForTheSameRefMakesANewFeed() async {
        let first = await served()
        let second = await served()
        let model = LogPaneModel()
        model.show(ref("npm"), store: first.store)
        first.answer(await first.request(1), #"{"subscription":1}"#)
        let feed = model.feed
        model.show(ref("npm"), store: second.store)
        #expect(model.feed !== feed)
        #expect(model.feed != nil)
        #expect(subscribes(await second.request(1), to: "npm"))
        #expect(unsubscribes(await first.request(2), 1))
    }

    /// Open log again on a job whose feed is dead (the job was gone, or the
    /// subscription refused, as the ninth one is) tries again with a fresh feed.
    @Test(arguments: [ControlErrorCode.notFound, ControlErrorCode.invalid])
    func theSameRefWithADeadFeedMakesANewOne(_ code: String) async {
        let served = await served()
        let model = LogPaneModel()
        model.show(ref("npm"), store: served.store)
        served.fail(await served.request(1), ControlError(code: code, message: "Refused."))
        await controlUntil("the feed dying") { model.feed?.gone == true || model.feed?.error != nil }
        let dead = model.feed
        model.show(ref("npm"), store: served.store)
        #expect(model.feed !== dead)
        #expect(model.feed?.job == ref("npm").job)
        #expect(subscribes(await served.request(2), to: "npm"))
    }
}
