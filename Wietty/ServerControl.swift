import Foundation
import WiettyShared

/// What this window asks of the server's process: stop, and stop and start again (both
/// through the local store's `server.stop`), and what it does about a server it lost
/// (`lost`, `startServer`). The first two let the server close its own terminals (and end
/// every managed process, test and check); nothing here signals a process.
///
/// `lost` and `startServer` launch a server (`ServerRuntime.findOrLaunch`), the first for
/// one that died, the second for the section's Start Server. Each then waits up to three
/// seconds (`confirm`) for the store to connect to the new server, and offers a start
/// when that server is gone again by then.
///
/// Used by the app menu's Quit and Stop Server (`stopAndQuit`) and by the alert's
/// Restart Server for a server of another build (`restart`). One of the four runs at a
/// time (`ServerRuntime.isControlling`): another started meanwhile does nothing.
@MainActor
struct ServerControl {
    /// How many waits of `ServerRuntime.probeInterval` Quit and Stop Server spends at
    /// most on a stop, the request's answer included: two seconds.
    static let stopLimit = 40
    /// The same for Restart Server, which waits longer for the old server to go before
    /// it launches a new one: five seconds.
    static let restartStopLimit = 100

    /// How a stop ended.
    enum Stop: Equatable {
        /// Nothing answered on the control socket, so nothing was sent.
        case noServer
        /// The control socket no longer answers.
        case stopped
        /// The server answered the request but still answers on its socket when the
        /// time is up.
        case stillUp
        /// The request got no answer in the time (a server that is connected and never
        /// answers), and the socket still answers.
        case unanswered
        /// The server answered the request with a refusal, in its own words (a server
        /// whose process is not its own to end: "This server cannot be stopped by
        /// request.").
        case refused(String)
    }

    /// How a restart ended.
    enum Restart: Equatable {
        /// A server answers, and the store was started on it. Most often this app's own,
        /// just launched; it can also be one another window launched at the same moment,
        /// whose build may differ again, and the window then asks again on connect.
        case restarted
        /// The window's sentence for why not: the refusal, or "Could not start the
        /// server." for an old server that did not go or a new one that did not come up.
        case failed(String)
        /// A stop or a restart was already under way, and this one did nothing.
        case busy
    }

    let store: WorkspaceStore
    let runtime: ServerRuntime
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// How long the request may take, raced against its answer. Cancelled when the answer
    /// comes first, so it must end when its task is cancelled. A test passes its own.
    var requestWait: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The clock that says how much of the budget the request took.
    var now: @MainActor () -> ContinuousClock.Instant = { .now }
    /// The wall clock, for the gap between two launches for a death.
    var date: @MainActor () -> Date = { Date() }

    /// How many waits of `ServerRuntime.probeInterval` pass between the store's drop and
    /// the reading of the server's presence: 250 ms. A server that stops closes its
    /// connections a moment before it removes its socket file, so a connect made at once
    /// would find the file and take a stop for a death.
    static let settle = 5

    /// How many waits of `ServerRuntime.probeInterval` a launch waits for the store to
    /// connect to the new server: three seconds. The store reconnects on its own retry,
    /// up to a second after the socket answers. A server that dies in that time never
    /// brings the store to connected, so no change of the store's state would say so.
    static let confirm = 60

    /// What the window did about a server it lost.
    enum Loss: Equatable {
        /// A server answers, or this window does not act (a test host).
        case nothing
        /// A stop, a restart or a launch of this window was under way: its own doing.
        case busy
        /// The server had died and a new one answers (and the store connected to it, or
        /// is only slow to).
        case relaunched
        /// The server had died and no new one came up (`ServerRuntime.failure`).
        case failed
        /// The section offers Start Server: for a server that was stopped, one that died
        /// again, or a new one that was gone again before the store connected to it.
        case offered(ServerLoss.Reason)
    }

    /// The local store dropped from connected: finds out why, and launches a server
    /// that died (`ServerLoss.step`). The store is left alone: its own retry reconnects.
    /// After a launch it waits up to `confirm` waits for the store to connect, and when
    /// the server is gone again by then offers a start (`stopped`, or `diedAgain` for a
    /// death) instead of returning `relaunched`.
    func lost() async -> Loss {
        guard runtime.reacts else { return .nothing }
        guard runtime.beginControlling() else { return .busy }
        defer { runtime.endControlling() }
        await sleep(ServerRuntime.probeInterval * Self.settle)
        let step = ServerLoss.step(presence: runtime.presence(), lastRelaunch: runtime.lastRelaunch,
                                   now: date())
        switch step {
        case .nothing:
            return .nothing
        case .offerStart(let reason):
            runtime.offerStart(reason)
            return .offered(reason)
        case .relaunch:
            runtime.noteRelaunch(at: date())
            guard await runtime.findOrLaunch() else {
                runtime.offerStart(.notStarted)
                return .failed
            }
            if let reason = await goneAgain() { return .offered(reason) }
            return .relaunched
        }
    }

    /// Start Server: launches a server whatever the time since the last one. `busy` when a
    /// control was under way, `nothing` for a window that does not act (a test host),
    /// `failed` when none came up (`ServerRuntime.failure`), `offered` when the new one
    /// was gone again before the store connected to it (as `lost` does), else
    /// `relaunched`: a server answers.
    func startServer() async -> Loss {
        guard runtime.reacts else { return .nothing }
        guard runtime.beginControlling() else { return .busy }
        defer { runtime.endControlling() }
        guard await runtime.findOrLaunch() else {
            runtime.offerStart(.notStarted)
            return .failed
        }
        if let reason = await goneAgain() { return .offered(reason) }
        return .relaunched
    }

    /// After a launch that came up: waits for the store to connect, at most `confirm`
    /// waits. A store that did not connect is no fault when a server still answers (it
    /// is slow); one that is gone is offered, as `stopped` or `diedAgain`. Returns the
    /// reason offered, nil when none.
    private func goneAgain() async -> ServerLoss.Reason? {
        for _ in 0..<Self.confirm {
            if store.state == .connected { return nil }
            await sleep(ServerRuntime.probeInterval)
        }
        if store.state == .connected { return nil }
        let reason: ServerLoss.Reason
        switch runtime.presence() {
        case .up: return nil
        case .stopped: reason = .stopped
        case .died: reason = .diedAgain
        }
        runtime.offerStart(reason)
        return reason
    }

    /// Asks the server to stop and waits until its socket no longer answers, in all at
    /// most `limit` waits of `ServerRuntime.probeInterval`. Returns at once when there is
    /// no server, and when it refuses.
    ///
    /// The request is raced against that budget: a server that is connected and never
    /// answers holds the stop no longer than the budget (`unanswered`). What the request
    /// says after it lost is ignored. A request that got no answer (`connection-lost`,
    /// also when the store was not connected, or `timeout`) is no refusal either: the
    /// server may be going anyway, so the wait goes on with what is left of the budget,
    /// and the probe says.
    func stop(limit: Int = ServerControl.stopLimit) async -> Stop {
        guard runtime.isUp() else { return .noServer }
        let started = now()
        let answer = await answer(within: ServerRuntime.probeInterval * limit)
        if case .refused(let refusal) = answer { return .refused(refusal) }
        let spent = Int(((now() - started) / ServerRuntime.probeInterval).rounded(.down))
        let left = max(0, limit - spent)
        guard left > 0 else {
            guard runtime.isUp() else { return .stopped }
            return answer == .lost ? .unanswered : .stillUp
        }
        for _ in 0..<left {
            await sleep(ServerRuntime.probeInterval)
            if !runtime.isUp() { return .stopped }
        }
        return answer == .lost ? .unanswered : .stillUp
    }

    /// Stops the server, waiting at most five seconds for it to go, then launches this
    /// app's own and starts the store again on it.
    ///
    /// The store is stopped only once the old server has gone and started again whether
    /// or not a new one came up (the section then says it is unreachable). A refusal, or
    /// an old server still up when the time is up, launches nothing and leaves the store
    /// as it is. Nothing is tried twice. A new child that loses the directory's lock to
    /// an old server still on its way out is launched again by `findOrLaunch`.
    func restart() async -> Restart {
        guard runtime.beginControlling() else { return .busy }
        defer { runtime.endControlling() }
        switch await stop(limit: Self.restartStopLimit) {
        case .refused(let refusal): return .failed(refusal)
        case .stillUp, .unanswered: return .failed(ServerRuntime.launchFailure)
        case .noServer, .stopped: break
        }
        store.stop()
        let up = await runtime.findOrLaunch()
        store.start()
        guard up else {
            // A store that never connects fires no drop, so nothing else would offer it.
            runtime.offerStart(.notStarted)
            return .failed(runtime.failure ?? ServerRuntime.launchFailure)
        }
        return .restarted
    }

    /// Quit and Stop Server: stops the server and then quits, also when there was no
    /// server to stop, when the request got no answer and when the server is still up
    /// after two seconds. A refusal is said (`say`) and nothing quits. Does nothing while
    /// a stop or a restart is under way.
    ///
    /// - Parameter terminate: the app's ordinary quit (`NSApp.terminate`), so the panes'
    ///   teardown still runs. A test passes its own.
    func stopAndQuit(say: @MainActor (String) -> Void, terminate: @MainActor () -> Void) async {
        guard runtime.beginControlling() else { return }
        defer { runtime.endControlling() }
        if case .refused(let refusal) = await stop() {
            say(refusal)
            return
        }
        terminate()
    }

    /// The server's words when `error` is its refusal. Nil when the request got no
    /// answer (the store's `connection-lost` and `timeout`), and for any error that is
    /// not a `ControlError`, whose description is never shown.
    static func refusal(_ error: any Error) -> String? {
        guard let error = error as? ControlError else { return nil }
        if error.code == "connection-lost" || error.code == "timeout" { return nil }
        return ActionAlert.reason(error)
    }

    // MARK: The race

    /// What came of the request.
    private enum Answer: Equatable {
        /// Answered `{}`, or failed without an answer (`refusal` is nil).
        case answered
        case refused(String)
        /// `requestWait` ended first.
        case lost
    }

    /// The first of the two, once: the request's outcome, or the end of `requestWait`.
    @MainActor private final class Race {
        private var continuation: CheckedContinuation<Answer, Never>?
        var timer: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<Answer, Never>) {
            self.continuation = continuation
        }

        func finish(_ answer: Answer) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            timer = nil
            continuation.resume(returning: answer)
        }
    }

    /// Sends `server.stop` and returns its outcome, or `lost` when `limit` has passed
    /// first. The request is not cancelled (the store cannot take one back); what it says
    /// once it has lost reaches nothing.
    private func answer(within limit: Duration) async -> Answer {
        let store = store
        let requestWait = requestWait
        return await withCheckedContinuation { (continuation: CheckedContinuation<Answer, Never>) in
            let race = Race(continuation)
            Task { @MainActor in
                do {
                    try await store.stopServer()
                    race.finish(.answered)
                } catch {
                    race.finish(Self.refusal(error).map { .refused($0) } ?? .answered)
                }
            }
            race.timer = Task { @MainActor in
                await requestWait(limit)
                if !Task.isCancelled { race.finish(.lost) }
            }
        }
    }
}
