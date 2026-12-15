import Foundation
import WiettyShared

/// The two things this window asks of the server's process: stop, and stop and start
/// again. Both go through the local store's `server.stop`, so the server closes its own
/// terminals; nothing here signals a process.
///
/// Used by the app menu's Quit and Stop Server (`stopAndQuit`) and by the alert's
/// Restart Server for a server of another build (`restart`).
@MainActor
struct ServerControl {
    /// How many waits of `ServerRuntime.probeInterval` a stop makes at most for the
    /// server's socket to go: two seconds.
    static let stopLimit = 40

    /// How a stop ended.
    enum Stop: Equatable {
        /// Nothing answered on the control socket, so nothing was sent.
        case noServer
        /// The control socket no longer answers.
        case stopped
        /// It still answers after two seconds.
        case stillUp
        /// The server answered the request with a refusal, in its own words (a server
        /// whose process is not its own to end: "This server cannot be stopped by
        /// request.").
        case refused(String)
    }

    /// How a restart ended.
    enum Restart: Equatable {
        /// This app's own server answers, and the store was started on it.
        case restarted
        /// The window's sentence for why not: the refusal, or "Could not start the
        /// server." for an old server that did not go or a new one that did not come up.
        case failed(String)
    }

    let store: WorkspaceStore
    let runtime: ServerRuntime
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// Asks the server to stop and waits, at most two seconds, until its socket no
    /// longer answers. Returns at once when there is no server, and when it refuses.
    ///
    /// A request that got no answer (`connection-lost`, also when the store was not
    /// connected, or `timeout`) is no refusal: the server may be going anyway, so the
    /// wait goes on, and the probe says.
    func stop() async -> Stop {
        guard runtime.isUp() else { return .noServer }
        do {
            try await store.stopServer()
        } catch {
            if let refusal = Self.refusal(error) { return .refused(refusal) }
        }
        for _ in 0..<Self.stopLimit {
            await sleep(ServerRuntime.probeInterval)
            if !runtime.isUp() { return .stopped }
        }
        return .stillUp
    }

    /// Stops the server, launches this app's own and starts the store again on it.
    ///
    /// The store is stopped only once the old server has gone and started again whether
    /// or not a new one came up (the section then says it is unreachable). A refusal, or
    /// an old server still up after two seconds, launches nothing and leaves the store
    /// as it is. Nothing is tried twice.
    func restart() async -> Restart {
        switch await stop() {
        case .refused(let refusal): return .failed(refusal)
        case .stillUp: return .failed(ServerRuntime.launchFailure)
        case .noServer, .stopped: break
        }
        store.stop()
        let up = await runtime.findOrLaunch()
        store.start()
        return up ? .restarted : .failed(runtime.failure ?? ServerRuntime.launchFailure)
    }

    /// Quit and Stop Server: stops the server and then quits, also when there was no
    /// server to stop, when the request got no answer and when the server is still up
    /// after two seconds. A refusal is said (`say`) and nothing quits.
    ///
    /// - Parameter terminate: the app's ordinary quit (`NSApp.terminate`), so the panes'
    ///   teardown still runs. A test passes its own.
    func stopAndQuit(say: @MainActor (String) -> Void, terminate: @MainActor () -> Void) async {
        if case .refused(let refusal) = await stop() {
            say(refusal)
            return
        }
        terminate()
    }

    /// The server's words when `error` is its refusal, nil when the request got no
    /// answer (the store's `connection-lost` and `timeout`).
    static func refusal(_ error: any Error) -> String? {
        guard let error = error as? ControlError else { return error.localizedDescription }
        if error.code == "connection-lost" || error.code == "timeout" { return nil }
        return ActionAlert.reason(error)
    }
}
