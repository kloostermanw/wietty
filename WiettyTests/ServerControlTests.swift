import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// Stopping this Mac's server and restarting it, from the window: the package's real
/// `WorkspaceStore` on `FakeControlLink`s with the server's side in the test's hands, a
/// `ServerRuntime` with a launcher that records and a scripted probe, and a sleep that
/// counts and returns at once. A real server stopped and launched again is
/// `ServerProcessTests.aRestartThroughTheWindowEndsOnANewServer`.
@MainActor
@Suite struct ServerControlTests {
    private static let refusal = ControlError(code: "failed", message: "This server cannot be stopped by request.")

    /// What happened, in order, across the store, the launcher and the test's answers.
    @MainActor final class Records {
        var all: [String] = []
    }

    @MainActor final class RecordingLauncher: ServerLaunching {
        let records: Records
        var launches = 0
        var error: ServerLaunchError?

        init(records: Records) { self.records = records }

        func launch(exited: @escaping @MainActor (Int32) -> Void) throws {
            launches += 1
            records.all.append("launch")
            if let error { throw error }
        }
    }

    @MainActor final class Rig {
        let records = Records()
        let world: ServerRuntimeTests.World
        let launcher: RecordingLauncher
        let runtime: ServerRuntime
        let store: WorkspaceStore
        private let made = Links()
        private let scripted = Presences()

        /// What the runtime's presence probe answers, next answer first; `.stopped` when
        /// none is left.
        @MainActor final class Presences {
            var next: [ServerPresence] = []
        }

        var presences: [ServerPresence] {
            get { scripted.next }
            set { scripted.next = newValue }
        }

        /// The wall clock `control` reads.
        var today = Date(timeIntervalSince1970: 1_000_000)

        /// Every link the store was given, one per start.
        @MainActor final class Links {
            var all: [FakeControlLink] = []
        }

        var links: [FakeControlLink] { made.all }

        init(answers: [Bool], testHost: Bool = false) {
            world = ServerRuntimeTests.World(answers: answers)
            launcher = RecordingLauncher(records: records)
            let world = world, records = records, made = made, scripted = scripted
            runtime = ServerRuntime(endpoints: testCoreEndpoints(prefix: "sc"), launcher: launcher,
                                    probe: { world.probe($0) },
                                    presence: { _ in scripted.next.isEmpty
                                        ? .stopped : scripted.next.removeFirst() },
                                    sleep: { await world.sleep($0) },
                                    testHost: testHost)
            store = WorkspaceStore(makeLink: {
                                       let link = FakeControlLink()
                                       made.all.append(link)
                                       records.all.append("store started")
                                       return link
                                   },
                                   requestTimeout: .seconds(3600), retryDelay: .seconds(3600))
        }

        /// The time the stop's budget is read from. Still unless the request's wait
        /// moves it.
        var clock = ContinuousClock.now
        /// Whether the request's wait ends at once, having taken the whole of what it was
        /// given (a server that never answers), instead of lasting until it is cancelled.
        var requestWaitRunsOut = false

        /// Runs after each sleep of `control`, with how many there have been in all.
        var afterSleep: (@MainActor (Int) async -> Void)?

        var control: ServerControl {
            let world = world
            return ServerControl(store: store, runtime: runtime,
                                 sleep: { [unowned self] duration in
                                     await world.sleep(duration)
                                     await afterSleep?(world.sleeps.count)
                                 },
                                 requestWait: { [unowned self] duration in
                                     if requestWaitRunsOut {
                                         clock += duration
                                     } else {
                                         try? await Task.sleep(for: .seconds(3600))
                                     }
                                 },
                                 now: { [unowned self] in clock },
                                 date: { [unowned self] in today })
        }

        var link: FakeControlLink { links[links.count - 1] }

        /// Starts the store and serves it the handshake and a first state, then forgets
        /// what that recorded.
        func connect() async {
            store.start()
            link.arrive(.hello(protocolVersion: ControlProtocol.version))
            link.arrive(.state(part: ControlPart.workspaces, value: try! ControlJSON.encode([Workspace]())))
            await controlUntil("the store connecting") { [store] in store.state == .connected }
            records.all = []
        }

        /// The requests sent on every link, in order.
        var requests: [(link: FakeControlLink, id: Int, method: String)] {
            links.flatMap { link in
                link.sent.compactMap { message in
                    guard case let .request(id, method, _) = message else { return nil }
                    return (link, id, method)
                }
            }
        }

        /// Waits for the `server.stop` request and answers it, or refuses it.
        func answerStop(with error: ControlError? = nil) async {
            await controlUntil("the stop request") { [self] in
                requests.contains { $0.method == ControlMethod.serverStop }
            }
            guard let request = requests.first(where: { $0.method == ControlMethod.serverStop }) else { return }
            records.all.append("stop request")
            let outcome: Result<Data, ControlError> = error.map { .failure($0) } ?? .success(Data("{}".utf8))
            request.link.arrive(.response(id: request.id, outcome: outcome))
        }
    }

    // MARK: A server that is lost

    /// A server that died is launched once, after the settle, and the time is noted.
    @Test func aDeadServerIsLaunched() async {
        // findOrLaunch: not up, then up after one sleep.
        let rig = Rig(answers: [false, true])
        rig.presences = [.died, .up]                   // the second is read after the confirm wait
        #expect(await rig.control.lost() == .relaunched)
        #expect(rig.launcher.launches == 1)
        #expect(rig.world.sleeps.first == ServerRuntime.probeInterval * ServerControl.settle)
        #expect(rig.runtime.lastRelaunch == rig.today)
        #expect(rig.runtime.startOffer == nil)
        #expect(!rig.runtime.isControlling)
    }

    @Test func aSecondDeathWithinAMinuteIsOfferedNotLaunched() async {
        let rig = Rig(answers: [])
        rig.runtime.noteRelaunch(at: rig.today.addingTimeInterval(-30))
        rig.presences = [.died]
        #expect(await rig.control.lost() == .offered(.diedAgain))
        #expect(rig.launcher.launches == 0)
        #expect(rig.runtime.startOffer == .diedAgain)
    }

    @Test func aStoppedServerIsOffered() async {
        let rig = Rig(answers: [])
        rig.presences = [.stopped]
        #expect(await rig.control.lost() == .offered(.stopped))
        #expect(rig.launcher.launches == 0)
        #expect(rig.runtime.startOffer == .stopped)
    }

    @Test func aServerThatAnswersAfterAllNeedsNothing() async {
        let rig = Rig(answers: [])
        rig.presences = [.up]
        #expect(await rig.control.lost() == .nothing)
        #expect(rig.launcher.launches == 0)
        #expect(rig.runtime.startOffer == nil)
    }

    /// A launch for a death that brought no server up: the runtime's failure is the
    /// sentence, the section offers a start, and the time still counts.
    @Test func aLaunchForADeathThatFailsIsOffered() async {
        let rig = Rig(answers: [])
        rig.presences = [.died]
        rig.launcher.error = .spawnFailed(ENOENT)
        #expect(await rig.control.lost() == .failed)
        #expect(rig.runtime.failure == ServerRuntime.launchFailure)
        #expect(rig.runtime.startOffer == .notStarted)
        #expect(rig.runtime.lastRelaunch == rig.today)
    }

    /// The loss this window's own stop or restart causes is not acted on.
    @Test func aLossDuringAControlDoesNothing() async {
        let rig = Rig(answers: [])
        rig.presences = [.died]
        #expect(rig.runtime.beginControlling())
        #expect(await rig.control.lost() == .busy)
        #expect(rig.launcher.launches == 0)
        #expect(rig.world.sleeps.isEmpty)
        rig.runtime.endControlling()
    }

    @Test func startServerLaunchesWhateverTheClockSays() async {
        let rig = Rig(answers: [false, true])
        let earlier = rig.today.addingTimeInterval(-30)
        rig.runtime.noteRelaunch(at: earlier)
        rig.runtime.offerStart(.diedAgain)
        rig.presences = [.up]
        #expect(await rig.control.startServer() == .relaunched)
        #expect(rig.launcher.launches == 1)
        #expect(rig.runtime.lastRelaunch == earlier)   // a start by hand is no relaunch for a death
    }

    @Test func startServerThatFailsKeepsAnOffer() async {
        let rig = Rig(answers: [])
        rig.launcher.error = .spawnFailed(ENOENT)
        #expect(await rig.control.startServer() == .failed)
        #expect(rig.runtime.startOffer == .notStarted)
        #expect(rig.runtime.failure == ServerRuntime.launchFailure)
    }

    @Test func startServerDuringAControlDoesNothing() async {
        let rig = Rig(answers: [])
        #expect(rig.runtime.beginControlling())
        #expect(await rig.control.startServer() == .busy)
        #expect(rig.launcher.launches == 0)
        rig.runtime.endControlling()
    }

    /// A window that does not act (a test host) launches and probes nothing.
    @Test func startServerInATestHostDoesNothing() async {
        let rig = Rig(answers: [],
            testHost: true)
        #expect(await rig.control.startServer() == .nothing)
        #expect(rig.launcher.launches == 0)
        #expect(rig.runtime.startOffer == nil)
    }

    // MARK: A server gone again before the store connects

    private static let confirmSleeps = Array(repeating: ServerRuntime.probeInterval,
                                               count: ServerControl.confirm)

    @Test func aRelaunchWhoseStoreConnectsNeedsNoWait() async {
        let rig = Rig(answers: [false, true])
        await rig.connect()
        rig.presences = [.died]
        #expect(await rig.control.lost() == .relaunched)
        #expect(rig.runtime.startOffer == nil)
        // The settle and the launch's one wait, and none for the store.
        #expect(rig.world.sleeps.count == 2)
    }

    /// The store connects on the third wait of the confirm: the polling stops there.
    @Test func aRelaunchWhoseStoreConnectsDuringTheWaitStopsWaiting() async {
        let rig = Rig(answers: [false, true])
        rig.presences = [.died]
        rig.afterSleep = { [unowned rig] count in
            if count == 2 + 3 { await rig.connect() }
        }
        #expect(await rig.control.lost() == .relaunched)
        #expect(rig.runtime.startOffer == nil)
        // The settle, the launch's one wait, and three of the confirm.
        #expect(rig.world.sleeps.count == 1 + 1 + 3)
    }

    @Test func aRelaunchedServerThatDiesAgainBeforeTheStoreConnectsIsOffered() async {
        let rig = Rig(answers: [false, true])
        rig.presences = [.died, .died]
        #expect(await rig.control.lost() == .offered(.diedAgain))
        #expect(rig.launcher.launches == 1)
        #expect(rig.runtime.startOffer == .diedAgain)
        #expect(rig.runtime.lastRelaunch == rig.today)
        #expect(Array(rig.world.sleeps.suffix(ServerControl.confirm)) == Self.confirmSleeps)
        // The settle, the launch's one wait (answers `[false, true]`), and the whole confirm.
        #expect(rig.world.sleeps.count == 1 + 1 + ServerControl.confirm)
        #expect(!rig.runtime.isControlling)
    }

    @Test func aRelaunchedServerThatIsStoppedBeforeTheStoreConnectsIsOffered() async {
        let rig = Rig(answers: [false, true])
        rig.presences = [.died, .stopped]
        #expect(await rig.control.lost() == .offered(.stopped))
        #expect(rig.launcher.launches == 1)
        #expect(rig.runtime.startOffer == .stopped)
        #expect(rig.runtime.lastRelaunch == rig.today)
    }

    @Test func aRelaunchedServerThatAnswersButIsSlowIsRelaunched() async {
        let rig = Rig(answers: [false, true])
        rig.presences = [.died, .up]
        #expect(await rig.control.lost() == .relaunched)
        #expect(rig.runtime.startOffer == nil)
        #expect(Array(rig.world.sleeps.suffix(ServerControl.confirm)) == Self.confirmSleeps)
        // The settle, the launch's one wait (answers `[false, true]`), and the whole confirm.
        #expect(rig.world.sleeps.count == 1 + 1 + ServerControl.confirm)
    }

    @Test func startServerWhoseServerDiesBeforeTheStoreConnectsIsOffered() async {
        let rig = Rig(answers: [false, true])
        rig.presences = [.died]
        #expect(await rig.control.startServer() == .offered(.diedAgain))
        #expect(rig.launcher.launches == 1)
        #expect(rig.runtime.startOffer == .diedAgain)
    }

    /// A test host does not react to a loss at all.
    @Test func aTestHostDoesNotReactToALoss() async {
        let rig = Rig(answers: [], testHost: true)
        rig.presences = [.died]
        #expect(await rig.control.lost() == .nothing)
        #expect(rig.world.sleeps.isEmpty)
        #expect(rig.launcher.launches == 0)
        #expect(rig.runtime.startOffer == nil)
    }

    // MARK: Stop

    @Test func stopSendsTheRequestAndWaitsForTheServerToGo() async {
        let rig = Rig(answers: [true, true, false])
        await rig.connect()
        let control = rig.control
        let stop = Task { await control.stop() }
        await rig.answerStop()
        #expect(await stop.value == .stopped)
        #expect(rig.requests.map(\.method) == [ControlMethod.serverStop])
        #expect(rig.world.sleeps == [.milliseconds(50), .milliseconds(50)])
    }

    @Test func stopGivesUpAfterTwoSeconds() async {
        let rig = Rig(answers: Array(repeating: true, count: 200))
        await rig.connect()
        let control = rig.control
        let stop = Task { await control.stop() }
        await rig.answerStop()
        #expect(await stop.value == .stillUp)
        #expect(rig.world.sleeps == Array(repeating: .milliseconds(50), count: 40))
        #expect(ServerControl.stopLimit * 50 == 2000)
    }

    @Test func stopWithNoServerSendsNothing() async {
        let rig = Rig(answers: [false])
        await rig.connect()
        #expect(await rig.control.stop() == .noServer)
        #expect(rig.requests.isEmpty)
        #expect(rig.world.sleeps.isEmpty)
    }

    /// The server's refusal is returned in its own words, with no wait.
    @Test func aRefusedStopStillReturns() async {
        let rig = Rig(answers: [true, true, true])
        await rig.connect()
        let control = rig.control
        let stop = Task { await control.stop() }
        await rig.answerStop(with: Self.refusal)
        #expect(await stop.value == .refused("This server cannot be stopped by request."))
        #expect(rig.world.sleeps.isEmpty)
    }

    /// A store that is not connected cannot send the request (`connection-lost`), which
    /// is no refusal: the probe still says whether the server went.
    @Test func anUnansweredStopStillWaitsForTheServer() async {
        let rig = Rig(answers: [true, true, false])
        #expect(await rig.control.stop() == .stopped)
        #expect(rig.world.sleeps.count == 2)
    }

    /// The link dropping before the answer (the server went at once) is no refusal either.
    @Test func aLinkThatDropsUnderTheRequestIsNoRefusal() async {
        let rig = Rig(answers: [true, false])
        await rig.connect()
        let control = rig.control
        let stop = Task { await control.stop() }
        await controlUntil("the stop request") { rig.requests.contains { $0.method == ControlMethod.serverStop } }
        rig.link.stop()
        #expect(await stop.value == .stopped)
    }

    @Test func onlyAnAnswerWithAnotherCodeIsARefusal() {
        #expect(ServerControl.refusal(ControlError(code: "connection-lost", message: "Lost.")) == nil)
        #expect(ServerControl.refusal(ControlError(code: "timeout", message: "Late.")) == nil)
        #expect(ServerControl.refusal(Self.refusal) == "This server cannot be stopped by request.")
        #expect(ServerControl.refusal(ControlError(code: "failed", message: "")) == "No reason was given (failed).")
    }

    /// An error that is not the channel's says nothing anybody is shown: it is taken as
    /// no answer, so the stop waits for the socket to go.
    @Test func anErrorThatIsNotTheChannelsIsNoRefusal() {
        struct Other: Error {}
        #expect(ServerControl.refusal(Other()) == nil)
        #expect(ServerControl.refusal(CancellationError()) == nil)
    }

    /// A server that is connected and never answers holds the stop no longer than its
    /// budget: the request's wait takes all of it, so no probe interval is left.
    @Test func aRequestThatIsNeverAnsweredEndsWithinTheBudget() async {
        let rig = Rig(answers: Array(repeating: true, count: 200))
        await rig.connect()
        rig.requestWaitRunsOut = true
        #expect(await rig.control.stop() == .unanswered)
        #expect(rig.world.sleeps.isEmpty)
        #expect(rig.requests.filter { $0.method == ControlMethod.serverStop }.count == 1)
    }

    /// The same request, gone while the request waited: stopped.
    @Test func aServerThatGoesWhileTheRequestWaitsIsStopped() async {
        let rig = Rig(answers: [true, false])
        await rig.connect()
        rig.requestWaitRunsOut = true
        #expect(await rig.control.stop() == .stopped)
        #expect(rig.world.sleeps.isEmpty)
    }

    /// Restart Server waits five seconds for the old server to go, Quit and Stop Server
    /// two.
    @Test func restartWaitsLongerThanQuit() async {
        #expect(ServerControl.stopLimit * 50 == 2000)
        #expect(ServerControl.restartStopLimit * 50 == 5000)
        let rig = Rig(answers: Array(repeating: true, count: 200))
        await rig.connect()
        let control = rig.control
        let restart = Task { await control.restart() }
        await rig.answerStop()
        #expect(await restart.value == .failed("Could not start the server."))
        #expect(rig.world.sleeps.count == ServerControl.restartStopLimit)
    }

    // MARK: Restart

    @Test func restartStopsThenLaunchesThenStartsTheStore() async {
        let rig = Rig(answers: [true, false, false, true])
        await rig.connect()
        let control = rig.control
        let restart = Task { await control.restart() }
        await rig.answerStop()
        #expect(await restart.value == .restarted)
        #expect(rig.records.all == ["stop request", "launch", "store started"])
        #expect(rig.runtime.failure == nil)
    }

    @Test func aRestartThatCannotLaunchIsFalseWithTheRuntimesFailure() async {
        let rig = Rig(answers: [true, false, false])
        rig.launcher.error = .missingExecutable
        await rig.connect()
        let control = rig.control
        let restart = Task { await control.restart() }
        await rig.answerStop()
        #expect(await restart.value == .failed("Could not start the server."))
        // A store that never connects fires no drop, so the section is offered the start.
        #expect(rig.runtime.startOffer == .notStarted)
        #expect(rig.runtime.failure == ServerRuntime.launchFailure)
        // Started again all the same: the section then says it is unreachable.
        #expect(rig.records.all == ["stop request", "launch", "store started"])
    }

    /// A refusal launches nothing and leaves the store on the server it has.
    @Test func aRefusedRestartLaunchesNothing() async {
        let rig = Rig(answers: [true, true, true])
        await rig.connect()
        let control = rig.control
        let restart = Task { await control.restart() }
        await rig.answerStop(with: Self.refusal)
        #expect(await restart.value == .failed("This server cannot be stopped by request."))
        #expect(rig.launcher.launches == 0)
        #expect(rig.runtime.startOffer == nil)
        #expect(rig.records.all == ["stop request"])
        #expect(rig.store.state == .connected)
    }

    /// An old server still answering after two seconds is not restarted, and nothing
    /// is tried again.
    @Test func aServerThatDoesNotGoIsNotRestarted() async {
        let rig = Rig(answers: Array(repeating: true, count: 200))
        await rig.connect()
        let control = rig.control
        let restart = Task { await control.restart() }
        await rig.answerStop()
        #expect(await restart.value == .failed("Could not start the server."))
        #expect(rig.launcher.launches == 0)
        #expect(rig.runtime.startOffer == nil)
        #expect(rig.records.all == ["stop request"])
        #expect(rig.requests.filter { $0.method == ControlMethod.serverStop }.count == 1)
    }

    /// No server at all: nothing to stop, this app's own is launched.
    @Test func aRestartWithNoServerLaunchesOne() async {
        let rig = Rig(answers: [false, false, true])
        await rig.connect()
        #expect(await rig.control.restart() == .restarted)
        #expect(rig.runtime.startOffer == nil)
        #expect(rig.records.all == ["launch", "store started"])
    }

    // MARK: Quit and Stop Server

    @MainActor private final class Quit {
        var said: [String] = []
        var terminated = 0
    }

    private func stopAndQuit(_ rig: Rig, answer: ControlError?? = .some(nil)) async -> Quit {
        let quit = Quit()
        let control = rig.control
        let run = Task {
            await control.stopAndQuit(say: { quit.said.append($0) }, terminate: { quit.terminated += 1 })
        }
        if case .some(let error) = answer { await rig.answerStop(with: error) }
        await run.value
        return quit
    }

    @Test func quitStopsTheServerThenTerminates() async {
        let rig = Rig(answers: [true, false])
        await rig.connect()
        let quit = await stopAndQuit(rig)
        #expect(quit.terminated == 1)
        #expect(quit.said.isEmpty)
        #expect(rig.records.all == ["stop request"])
    }

    @Test func quitWithNoServerIsAPlainQuit() async {
        let rig = Rig(answers: [false])
        await rig.connect()
        let quit = await stopAndQuit(rig, answer: .none)
        #expect(quit.terminated == 1)
        #expect(rig.requests.isEmpty)
    }

    /// A server still up after two seconds does not keep the app from quitting.
    @Test func quitAfterTwoSecondsAllTheSame() async {
        let rig = Rig(answers: Array(repeating: true, count: 200))
        await rig.connect()
        let quit = await stopAndQuit(rig)
        #expect(quit.terminated == 1)
        #expect(rig.world.sleeps.count == 40)
    }

    /// A request that got no answer at all (the store is not connected) quits anyway.
    @Test func quitWhenTheServerDoesNotAnswer() async {
        let rig = Rig(answers: [true, false])
        let quit = await stopAndQuit(rig, answer: .none)
        #expect(quit.terminated == 1)
    }

    /// A refusal is said, in the server's words, and the app stays.
    /// A server that never answers: the app quits once the budget is spent, and the
    /// request's late refusal changes nothing.
    @Test func quitWhenTheRequestIsNeverAnswered() async {
        let rig = Rig(answers: Array(repeating: true, count: 200))
        await rig.connect()
        rig.requestWaitRunsOut = true
        let quit = await stopAndQuit(rig, answer: .none)
        #expect(quit.terminated == 1)
        #expect(rig.world.sleeps.isEmpty)
        await rig.answerStop(with: Self.refusal)
        for _ in 0..<20 { await Task.yield() }
        #expect(quit.said.isEmpty)
        #expect(quit.terminated == 1)
    }

    /// A second Quit and Stop Server while the first waits does nothing: one request,
    /// one quit. A restart meanwhile does nothing either.
    @Test func aSecondRunWhileOneIsUnderWayDoesNothing() async {
        let rig = Rig(answers: [true, false])
        await rig.connect()
        let quit = Quit()
        let control = rig.control
        let first = Task {
            await control.stopAndQuit(say: { quit.said.append($0) }, terminate: { quit.terminated += 1 })
        }
        await controlUntil("the first request") { rig.requests.contains { $0.method == ControlMethod.serverStop } }
        #expect(rig.runtime.isControlling)
        await control.stopAndQuit(say: { quit.said.append($0) }, terminate: { quit.terminated += 1 })
        #expect(await control.restart() == .busy)
        #expect(quit.terminated == 0)
        await rig.answerStop()
        await first.value
        #expect(quit.terminated == 1)
        #expect(rig.requests.filter { $0.method == ControlMethod.serverStop }.count == 1)
        #expect(rig.launcher.launches == 0)
        #expect(!rig.runtime.isControlling)
    }

    /// The same for a restart under way: Quit and Stop Server does nothing until it ends.
    @Test func quitDuringARestartDoesNothing() async {
        let rig = Rig(answers: [true, false, false, true])
        await rig.connect()
        let quit = Quit()
        let control = rig.control
        let restart = Task { await control.restart() }
        await controlUntil("the restart's request") { rig.requests.contains { $0.method == ControlMethod.serverStop } }
        await control.stopAndQuit(say: { quit.said.append($0) }, terminate: { quit.terminated += 1 })
        #expect(quit.terminated == 0)
        await rig.answerStop()
        #expect(await restart.value == .restarted)
        #expect(!rig.runtime.isControlling)
    }

    @Test func aRefusedStopIsSaidAndNothingQuits() async {
        let rig = Rig(answers: [true, true])
        await rig.connect()
        let quit = await stopAndQuit(rig, answer: .some(Self.refusal))
        #expect(quit.terminated == 0)
        #expect(quit.said == ["This server cannot be stopped by request."])
    }

    // MARK: The launch wait

    /// A sleep that suspends until the test opens it, and returns at once after.
    @MainActor final class SleepGate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var opened = false
        var isSleeping: Bool { !waiting.isEmpty }

        func sleep() async {
            guard !opened else { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func open() {
            opened = true
            let resumed = waiting
            waiting = []
            resumed.forEach { $0.resume() }
        }
    }

    /// Quit and Stop Server pressed while `start` still waits for the server it
    /// launched does nothing: the wait counts as a control under way, so the app does
    /// not quit and leave a server coming up with no window. A restart meanwhile is
    /// busy. Once the wait ended the flag is clear.
    @Test func quitDuringTheLaunchWaitDoesNothing() async {
        let records = Records()
        let launcher = RecordingLauncher(records: records)
        let world = ServerRuntimeTests.World(answers: [false])
        let gate = SleepGate()
        let runtime = ServerRuntime(endpoints: testCoreEndpoints(prefix: "sc"), launcher: launcher,
                                    probe: { world.probe($0) }, sleep: { _ in await gate.sleep() },
                                    testHost: false)
        #expect(!runtime.isControlling)
        var calls = 0
        let start = Task { await runtime.start(panes: nil, whenControlIsUp: { calls += 1 }) }
        await controlUntil("the launch wait sleeping") { gate.isSleeping }
        #expect(launcher.launches == 1)
        #expect(runtime.isControlling)

        let store = WorkspaceStore(makeLink: { FakeControlLink() },
                                   requestTimeout: .seconds(3600), retryDelay: .seconds(3600))
        let control = ServerControl(store: store, runtime: runtime, sleep: { _ in })
        var said: [String] = []
        var terminated = 0
        await control.stopAndQuit(say: { said.append($0) }, terminate: { terminated += 1 })
        #expect(terminated == 0)
        #expect(said.isEmpty)
        // Only while the wait still counts: a restart that went ahead would wait on the
        // gate for good, and the run would hang instead of failing.
        if runtime.isControlling { #expect(await control.restart() == .busy) }
        #expect(launcher.launches == 1)

        world.answers = [true]
        gate.open()
        await start.value
        #expect(calls == 1)
        #expect(runtime.failure == nil)
        #expect(!runtime.isControlling)
    }
}
