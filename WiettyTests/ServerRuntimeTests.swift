import Darwin
import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The window's hold on this Mac's server: probe the control socket, launch the server
/// when nothing answers, wait for it, and say so when none came up. Every part of the
/// world is a fake here: the launcher records its launches and lets the test end the
/// child, the probe answers from a script, and the sleep counts and returns at once.
/// The real launcher is `ServerLauncherTests`' and `ServerProcessTests`'.
@MainActor
@Suite struct ServerRuntimeTests {
    /// A launcher that records its launches and keeps the `exited` of the last one, for
    /// the test to call.
    @MainActor final class FakeLauncher: ServerLaunching {
        var launches = 0
        var error: ServerLaunchError?
        var exited: (@MainActor (Int32) -> Void)?

        func launch(exited: @escaping @MainActor (Int32) -> Void) throws {
            launches += 1
            if let error { throw error }
            self.exited = exited
        }
    }

    /// The probe's answers in order, then `false` for good; and the sleeps, each of which
    /// may act (`onSleep`, with the sleep's number from 1) before it returns.
    @MainActor final class World {
        var answers: [Bool]
        var probes: [String] = []
        var sleeps: [Duration] = []
        var onSleep: ((Int) -> Void)?

        init(answers: [Bool]) { self.answers = answers }

        func probe(_ path: String) -> Bool {
            probes.append(path)
            return answers.isEmpty ? false : answers.removeFirst()
        }

        func sleep(_ duration: Duration) async {
            sleeps.append(duration)
            onSleep?(sleeps.count)
        }
    }

    private func runtime(_ world: World, _ launcher: FakeLauncher, testHost: Bool = false,
                         endpoints: LocalEndpoints = testCoreEndpoints(prefix: "sr")) -> ServerRuntime {
        ServerRuntime(endpoints: endpoints, launcher: launcher,
                      probe: { world.probe($0) }, sleep: { await world.sleep($0) }, testHost: testHost)
    }

    @Test func aServerThatIsThereIsNotLaunched() async {
        let world = World(answers: [true])
        let launcher = FakeLauncher()
        let runtime = runtime(world, launcher)
        var calls = 0
        await runtime.start(panes: nil, whenControlIsUp: { calls += 1 })
        #expect(launcher.launches == 0)
        #expect(calls == 1)
        #expect(runtime.failure == nil)
        #expect(world.probes == [runtime.endpoints.control])
        #expect(world.sleeps.isEmpty)
    }

    @Test func noServerLaunchesOneAndWaitsForItsSocket() async {
        let world = World(answers: [false, false, false, true])
        let launcher = FakeLauncher()
        let runtime = runtime(world, launcher)
        var calls = 0
        await runtime.start(panes: nil, whenControlIsUp: { calls += 1 })
        #expect(launcher.launches == 1)
        #expect(world.sleeps == [.milliseconds(50), .milliseconds(50), .milliseconds(50)])
        #expect(world.probes.count == 4)
        #expect(calls == 1)
        #expect(runtime.failure == nil)
    }

    /// Another window's server won the race for the lock: the child exits 75 after the
    /// first probe, and that other server answers later.
    @Test func aChildThatLostTheLockIsWaitedThrough() async {
        let world = World(answers: [false, false, false, false, true])
        let launcher = FakeLauncher()
        world.onSleep = { number in if number == 1 { launcher.exited?(ServerExit.lockHeld) } }
        let runtime = runtime(world, launcher)
        let found = await runtime.findOrLaunch()
        #expect(found)
        #expect(runtime.failure == nil)
        #expect(world.sleeps.count == 4)
    }

    /// The child exits 75, and nobody answers for the next 10 probes: the holder of the
    /// lock went without listening (a server on its way out, as after Restart Server),
    /// so the server is launched again, and that one answers.
    @Test func aHolderThatNeverListensIsFollowedByASecondLaunch() async {
        let world = World(answers: Array(repeating: false, count: 11) + [true])
        let launcher = FakeLauncher()
        world.onSleep = { number in if number == 1 { launcher.exited?(ServerExit.lockHeld) } }
        let runtime = runtime(world, launcher)
        let found = await runtime.findOrLaunch()
        #expect(found)
        #expect(launcher.launches == 2)
        #expect(runtime.failure == nil)
        #expect(world.sleeps.count == ServerRuntime.relaunchAfter + 1)
    }

    /// Every child exits 75 and nobody ever answers: a launch every 10 probes, within
    /// the one limit of 100 probes, then the sentence. Never one launch with no probe
    /// left to wait for it.
    @Test func everyChildLosingTheLockEndsAtTheLimit() async {
        let world = World(answers: [])
        let launcher = FakeLauncher()
        world.onSleep = { _ in launcher.exited?(ServerExit.lockHeld) }
        let runtime = runtime(world, launcher)
        let found = await runtime.findOrLaunch()
        #expect(!found)
        #expect(launcher.launches == 10)
        #expect(world.sleeps.count == ServerRuntime.probeLimit)
        #expect(runtime.failure == ServerRuntime.launchFailure)
    }

    /// The child exits 75 and the other server answers within the 10 probes: no second
    /// launch.
    @Test func aHolderThatAnswersInTimeIsNotFollowedByALaunch() async {
        let world = World(answers: Array(repeating: false, count: 10) + [true])
        let launcher = FakeLauncher()
        world.onSleep = { number in if number == 1 { launcher.exited?(ServerExit.lockHeld) } }
        let runtime = runtime(world, launcher)
        #expect(await runtime.findOrLaunch())
        #expect(launcher.launches == 1)
        #expect(world.sleeps.count == ServerRuntime.relaunchAfter)
    }

    /// A child that failed ends the wait at once, not after five seconds.
    @Test func aChildThatFailedEndsTheWait() async {
        let world = World(answers: [])
        let launcher = FakeLauncher()
        world.onSleep = { number in if number == 1 { launcher.exited?(ServerExit.failed) } }
        let runtime = runtime(world, launcher)
        var calls = 0
        await runtime.start(panes: nil, whenControlIsUp: { calls += 1 })
        #expect(runtime.failure == "Could not start the server.")
        // The first probe before the launch and the one after the sleep in which the
        // child ended; none after it.
        #expect(world.probes.count == 2)
        #expect(world.sleeps.count == 1)
        #expect(calls == 1)
    }

    /// A child that a signal ended is a failure as well (its status is -1).
    @Test func aChildEndedBySignalEndsTheWait() async {
        let world = World(answers: [])
        let launcher = FakeLauncher()
        world.onSleep = { number in if number == 2 { launcher.exited?(-1) } }
        let runtime = runtime(world, launcher)
        let found = await runtime.findOrLaunch()
        #expect(!found)
        #expect(runtime.failure == ServerRuntime.launchFailure)
        #expect(world.sleeps.count == 2)
    }

    @Test func aMissingExecutableIsTheSentence() async {
        let world = World(answers: [])
        let launcher = FakeLauncher()
        launcher.error = .missingExecutable
        let runtime = runtime(world, launcher)
        var calls = 0
        await runtime.start(panes: nil, whenControlIsUp: { calls += 1 })
        #expect(launcher.launches == 1)
        #expect(runtime.failure == "Could not start the server.")
        #expect(world.sleeps.isEmpty)
        #expect(calls == 1)
    }

    @Test func fiveSecondsWithoutASocketIsTheSentence() async {
        let world = World(answers: [])
        let launcher = FakeLauncher()
        let runtime = runtime(world, launcher)
        let found = await runtime.findOrLaunch()
        #expect(!found)
        #expect(world.sleeps.count == 100)
        #expect(world.sleeps.allSatisfy { $0 == .milliseconds(50) })
        #expect(world.probes.count == 101)
        #expect(runtime.failure == "Could not start the server.")
    }

    /// A later find that succeeds clears the sentence of one that failed.
    @Test func aLaterFindClearsTheSentence() async {
        let world = World(answers: [])
        let launcher = FakeLauncher()
        launcher.error = .spawnFailed(EAGAIN)
        let runtime = runtime(world, launcher)
        await runtime.findOrLaunch()
        #expect(runtime.failure != nil)
        world.answers = [true]
        let found = await runtime.findOrLaunch()
        #expect(found)
        #expect(runtime.failure == nil)
    }

    /// A server that comes up after the wait gave up: once the local store connects,
    /// the stored sentence goes.
    @Test func aServerThatAnswersLateClearsTheSentence() async {
        let world = World(answers: [])
        let runtime = runtime(world, FakeLauncher())
        let found = await runtime.findOrLaunch()
        #expect(!found)
        #expect(runtime.failure == ServerRuntime.launchFailure)
        runtime.serverAnswered()
        #expect(runtime.failure == nil)
    }

    @Test func aTestHostProbesAndLaunchesNothing() async {
        let world = World(answers: [])
        let launcher = FakeLauncher()
        let runtime = runtime(world, launcher, testHost: true)
        var calls = 0
        await runtime.start(panes: nil, whenControlIsUp: { calls += 1 })
        #expect(world.probes.isEmpty)
        #expect(launcher.launches == 0)
        #expect(calls == 1)
        #expect(runtime.failure == nil)
    }

    /// The control socket's path could not be named: nothing is up there, and it is
    /// never probed.
    @Test func anEmptyControlPathIsNeverUp() async {
        let world = World(answers: [true])
        let launcher = FakeLauncher()
        let runtime = runtime(world, launcher, endpoints: LocalEndpoints(control: "", stream: ""))
        #expect(!runtime.isUp())
        #expect(world.probes.isEmpty)
    }

    /// Two windows launched at the same moment both find no server and both launch one:
    /// one child takes the lock and comes up, the other exits 75, and both windows end
    /// on the one that came up.
    @Test func twoWindowsAtOnceEndOnOneServer() async {
        @MainActor final class Race {
            var lockHolder: ObjectIdentifier?
            var launches = 0
            var ticks = 0
            var up: Bool { launches == 2 && ticks >= 4 }
        }
        @MainActor final class RaceLauncher: ServerLaunching {
            let race: Race
            var lost: (@MainActor (Int32) -> Void)?
            init(_ race: Race) { self.race = race }
            func launch(exited: @escaping @MainActor (Int32) -> Void) throws {
                race.launches += 1
                if race.lockHolder == nil {
                    race.lockHolder = ObjectIdentifier(self)
                } else {
                    lost = exited
                }
            }
        }
        let race = Race()
        func window(_ launcher: RaceLauncher) -> ServerRuntime {
            ServerRuntime(endpoints: testCoreEndpoints(prefix: "sr"), launcher: launcher,
                          probe: { _ in race.up },
                          sleep: { _ in
                              race.ticks += 1
                              launcher.lost?(ServerExit.lockHeld)
                              launcher.lost = nil
                              await Task.yield()
                          }, testHost: false)
        }
        let firstLauncher = RaceLauncher(race)
        let secondLauncher = RaceLauncher(race)
        let first = window(firstLauncher)
        let second = window(secondLauncher)
        async let a = first.findOrLaunch()
        async let b = second.findOrLaunch()
        let (foundA, foundB) = await (a, b)
        #expect(foundA)
        #expect(foundB)
        #expect(race.launches == 2)
        #expect(first.failure == nil)
        #expect(second.failure == nil)
    }

    /// The quit teardown is made by the first `start`, once: a second start keeps it.
    @Test func theQuitTeardownIsMadeOnce() async {
        let world = World(answers: [true, true])
        let runtime = runtime(world, FakeLauncher())
        #expect(runtime.quitTeardown == nil)
        await runtime.start(panes: nil)
        let teardown = runtime.quitTeardown
        #expect(teardown != nil)
        await runtime.start(panes: nil)
        #expect(runtime.quitTeardown === teardown)
    }

    /// The launch's runtime names the settings directory's fixed sockets, as the server
    /// names its own.
    @Test func theLaunchsEndpointsAreTheServers() {
        let runtime = ServerRuntime(launcher: FakeLauncher(), testHost: true)
        #expect(runtime.endpoints == LocalSocketPaths.fixed(in: SettingsDirectory.url))
        #expect(runtime.endpoints == CoreRuntime.defaultEndpoints(in: SettingsDirectory.url))
    }

    /// The real probe: nothing at the path, and a socket file nobody listens on, are not
    /// up; a socket that listens is.
    @Test func theProbeIsARealConnect() throws {
        let path = testCoreEndpoints(prefix: "sp").control
        #expect(!ServerRuntime.connects(path))
        let listener = try UnixListener(path: path)
        #expect(ServerRuntime.connects(path))
        listener.close(unlinking: false)
        // The file stays, as a server killed by SIGKILL leaves it, and refuses.
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(!ServerRuntime.connects(path))
        unlink(path)
    }

    /// A listening Unix socket of the test's own.
    private final class UnixListener {
        private var descriptor: Int32
        private let path: String

        init(path: String) throws {
            self.path = path
            descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(descriptor >= 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            try #require(bytes.count < MemoryLayout.size(ofValue: address.sun_path))
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            try #require(bound == 0)
            try #require(listen(descriptor, 4) == 0)
        }

        func close(unlinking: Bool) {
            guard descriptor >= 0 else { return }
            Darwin.close(descriptor)
            descriptor = -1
            if unlinking { unlink(path) }
        }

        deinit { close(unlinking: true) }
    }

    /// A path with no file is a stopped server, a socket file nobody listens on a dead
    /// one, a listening socket one that is up.
    @Test func thePresenceReadsTheConnectsError() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sp-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("c.sock").path
        #expect(ServerRuntime.presence(at: path) == .stopped)

        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listener >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0,
                socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0)
        try #require(listen(listener, 4) == 0)
        #expect(ServerRuntime.presence(at: path) == .up)

        close(listener)   // the file stays, nobody listens
        #expect(ServerRuntime.presence(at: path) == .died)
    }

    @Test func anEmptyPathIsAStoppedServer() {
        let world = World(answers: [])
        let runtime = ServerRuntime(endpoints: LocalEndpoints(control: "", stream: ""),
            launcher: FakeLauncher(),
                                    probe: { world.probe($0) }, presence: { _ in .died },
                                    sleep: { await world.sleep($0) }, testHost: false)
        #expect(runtime.presence() == .stopped)
    }

    @Test func aLaunchThatFailedAtTheStartOffersAStart() async {
        let world = World(answers: [])
        let launcher = FakeLauncher()
        launcher.error = .spawnFailed(ENOENT)
        let runtime = runtime(world, launcher)
        await runtime.start(panes: nil)
        #expect(runtime.failure == ServerRuntime.launchFailure)
        #expect(runtime.startOffer == .notStarted)
        runtime.serverAnswered()
        #expect(runtime.startOffer == nil)
        #expect(runtime.failure == nil)
    }

    @Test func aTestHostDoesNotReact() {
        #expect(!runtime(World(answers: []), FakeLauncher(), testHost: true).reacts)
        #expect(runtime(World(answers: []), FakeLauncher()).reacts)
    }
}
