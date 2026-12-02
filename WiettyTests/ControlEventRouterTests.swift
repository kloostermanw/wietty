import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// The one path for the channel's events (`ControlEventRouter`): what an event of a
/// section's store turns into, a banner, a withdrawal or a selection, and which
/// stores are read.
///
/// `handle` is called by hand for what one event does. A post goes through
/// `BellNotifier`, which asks for permission first, so a test that expects one waits
/// for it with `controlUntil`. A test that expects none handles an event that does
/// post after it and waits for that one: the decision is made in `handle` itself,
/// before it returns, so a post the first event had started would be ahead of it.
@MainActor
@Suite struct ControlEventRouterTests {
    /// What the router was asked to select, in order.
    private final class Shown {
        var rows: [RowAddress] = []
    }

    /// Whether a task has ended. A box, so a test can wait for it with a bound.
    private final class Ended {
        var done = false
    }

    private let terminal = UUID()
    private let other = UUID()
    private let connection = UUID()

    private func state(workspace: String = "site") -> [Workspace] {
        [Workspace(id: UUID(), name: workspace, terminals: [
            TerminalRow(id: terminal, session: "gt:a", label: "Claude Code", kind: RowKind.claude,
                        running: true, exited: false, needsAttention: true),
            TerminalRow(id: other, session: "gt:b", label: "zsh", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: false),
        ])]
    }

    private func make(frontmost: Bool = false,
                      selection: PaneSelection = .none,
                      sink: FakeNotificationSink = FakeNotificationSink(),
                      shown: Shown = Shown()) -> ControlEventRouter {
        ControlEventRouter(
            bells: BellNotifier(sink: sink),
            context: .init(appIsFrontmost: { frontmost },
                           selection: { selection },
                           sound: { .named("Ping") },
                           connectionName: { [connection] id in id == connection ? "Studio" : nil },
                           showLocal: { shown.rows.append($0) }))
    }

    // MARK: Banners

    @Test func aLocalBellNotificationAndStatusPostWithTheirText() async {
        let sink = FakeNotificationSink()
        let router = make(sink: sink)
        router.handle(.bell(terminal: terminal), from: .local, workspaces: state())
        await controlUntil("the bell") { sink.added.count == 1 }
        router.handle(.notification(terminal: terminal, title: "Claude", body: "Waiting for input"),
                      from: .local, workspaces: state())
        await controlUntil("the message") { sink.added.count == 2 }
        router.handle(.programStatus(terminal: terminal, status: ProgramStatus(state: .done, app: "brew")),
                      from: .local, workspaces: state())
        await controlUntil("the status") { sink.added.count == 3 }

        #expect(sink.added.map(\.title) == ["site / Claude Code", "Claude", "brew"])
        #expect(sink.added.map(\.subtitle) == ["", "site / Claude Code", "site / Claude Code"])
        #expect(sink.added.map(\.body) == ["Rang the bell.", "Waiting for input", "Finished"])
        #expect(sink.added.allSatisfy { $0.target == .local(refId: terminal) })
        #expect(sink.added.allSatisfy { $0.sound == .named("Ping") })
    }

    @Test func aRemoteOneCarriesTheMacsNameAndTheProgramsWords() async {
        let sink = FakeNotificationSink()
        let router = make(sink: sink)
        let source = SectionSource.connection(connection)
        router.handle(.notification(terminal: terminal, title: "Claude", body: "Allow Bash?"),
                      from: source, workspaces: state(workspace: "api"))
        await controlUntil("the message") { sink.added.count == 1 }
        router.handle(.bell(terminal: terminal), from: source, workspaces: state(workspace: "api"))
        await controlUntil("the bell") { sink.added.count == 2 }

        #expect(sink.added[0].title == "Claude")
        #expect(sink.added[0].subtitle == "api / Claude Code on Studio")
        #expect(sink.added[0].body == "Allow Bash?")
        #expect(sink.added[1].title == "api / Claude Code")
        #expect(sink.added[1].subtitle == "Studio")
        #expect(sink.added.allSatisfy { $0.target == .remote(connection: connection, terminal: terminal) })
    }

    /// The row on screen with the app frontmost is not announced. Another row is.
    @Test func nothingIsPostedForTheRowOnScreenWithTheAppFrontmost() async {
        let sink = FakeNotificationSink()
        let router = make(frontmost: true, selection: .row(RowAddress(source: .local, terminal: terminal)),
                          sink: sink)
        router.handle(.bell(terminal: terminal), from: .local, workspaces: state())
        router.handle(.notification(terminal: terminal, title: "t", body: "b"), from: .local,
                      workspaces: state())
        router.handle(.bell(terminal: other), from: .local, workspaces: state())
        await controlUntil("the other row's bell") { sink.added.count == 1 }
        #expect(sink.added.map(\.target) == [.local(refId: other)])
    }

    /// The state comes before the event, so a row no state has is no row: nothing
    /// is posted for it.
    @Test func anEventForARowNoStateHasPostsNothing() async {
        let sink = FakeNotificationSink()
        let router = make(sink: sink)
        router.handle(.bell(terminal: UUID()), from: .local, workspaces: state())
        router.handle(.bell(terminal: terminal), from: .connection(UUID()), workspaces: [])
        router.handle(.bell(terminal: other), from: .local, workspaces: state())
        await controlUntil("the known row's bell") { sink.added.count == 1 }
        #expect(sink.added.map(\.target) == [.local(refId: other)])
    }

    @Test func attentionClearedWithdraws() async {
        let sink = FakeNotificationSink()
        // A notifier withdraws only once it knows it may post.
        let bells = BellNotifier(sink: sink)
        _ = await bells.permission()
        let router = ControlEventRouter(bells: bells, context: .init(
            appIsFrontmost: { false }, selection: { .none }, sound: { .systemDefault },
            connectionName: { _ in nil }, showLocal: { _ in }))
        router.handle(.attentionCleared(terminal: terminal), from: .local, workspaces: [])
        router.handle(.attentionCleared(terminal: terminal), from: .connection(connection), workspaces: [])
        #expect(sink.withdrawn == [
            [BellTarget.local(refId: terminal).notificationIdentifier],
            [BellTarget.remote(connection: connection, terminal: terminal).notificationIdentifier],
        ])
    }

    // MARK: Show terminal

    /// The row is already in the state, so it is selected at once: no hold, no wait.
    @Test func showTerminalSelectsTheRowAtOnce() {
        let shown = Shown()
        let router = make(shown: shown)
        router.handle(.showTerminal(terminal: terminal), from: .local, workspaces: state())
        #expect(shown.rows == [RowAddress(source: .local, terminal: terminal)])
    }

    /// The server never sends one to a connection of another Mac, and one that came
    /// would move nothing.
    @Test func aRemoteShowTerminalSelectsNothing() {
        let shown = Shown()
        let router = make(shown: shown)
        router.handle(.showTerminal(terminal: terminal), from: .connection(connection), workspaces: state())
        #expect(shown.rows.isEmpty)
    }

    // MARK: Which stores are read

    /// A store followed twice is read once: the second `follow` for the same object
    /// keeps the reader the first one started. Two readers of one stream would not
    /// fail, they would each silently take every other event.
    @Test func followTwiceReadsOnce() async throws {
        let shown = Shown()
        let router = make(shown: shown)
        let served = ServedStore()
        await served.connect(state())
        router.follow(served.store, as: .local)
        let first = try #require(router.reader(of: served.store))
        router.follow(served.store, as: .local)
        let second = try #require(router.reader(of: served.store))
        #expect(first == second)
        #expect(!first.isCancelled)

        served.event(.showTerminal(terminal: terminal))
        await controlUntil("the first event") { shown.rows.count == 1 }
        served.event(.showTerminal(terminal: other))
        await controlUntil("the second event") { shown.rows.count == 2 }
        #expect(shown.rows.map(\.terminal) == [terminal, other])
        served.store.stop()
    }

    /// A router that is let go of ends its readers, so none is left behind to take
    /// a live store's events from the router that follows it.
    @Test func aRouterLetGoOfEndsItsReaders() async throws {
        let served = ServedStore()
        await served.connect(state())
        var router: ControlEventRouter? = make()
        router?.follow(served.store, as: .local)
        let reader = try #require(router?.reader(of: served.store))
        router = nil
        let ended = Ended()
        Task { await reader.value; ended.done = true }
        await controlUntil("the reader ending with its router") { ended.done }
        served.store.stop()
    }

    /// A connection edited gets a new store. `keep` ends the reader of the one it
    /// replaced, and the new one is read.
    @Test func keepEndsAReplacedStoresReader() async throws {
        let sink = FakeNotificationSink()
        let router = make(sink: sink)
        let replaced = ServedStore()
        await replaced.connect(state())
        router.follow(replaced.store, as: .connection(connection))
        let reader = try #require(router.reader(of: replaced.store))

        let current = ServedStore()
        await current.connect(state(workspace: "api"))
        router.keep([connection: current.store])
        router.follow(current.store, as: .connection(connection))
        #expect(router.reader(of: replaced.store) == nil)
        let ended = Ended()
        Task { await reader.value; ended.done = true }
        await controlUntil("the replaced store's reader ending") { ended.done }

        current.event(.bell(terminal: terminal))
        await controlUntil("the new store's bell") { sink.added.count == 1 }
        #expect(sink.added[0].title == "api / Claude Code")
        replaced.store.stop()
        current.store.stop()
    }

    /// A removed connection's reader ends too, and the local one is never touched.
    @Test func keepEndsARemovedStoresReaderAndLeavesTheLocalOne() async throws {
        let router = make()
        let local = ServedStore()
        await local.connect(state())
        let removed = ServedStore()
        await removed.connect(state())
        router.follow(local.store, as: .local)
        router.follow(removed.store, as: .connection(connection))

        router.keep([:])
        #expect(router.reader(of: removed.store) == nil)
        #expect(router.reader(of: local.store) != nil)
        local.store.stop()
        removed.store.stop()
    }
}
