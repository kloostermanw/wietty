import Foundation
import Observation
import WiettyCore
import WiettyShared

/// Sends the window's terminal profile (what the ghostty configuration says a terminal
/// answers a program with) to this Mac's own server, as `terminal.set_profile`.
///
/// The profile is read by libghostty in the window, and the terminals are the server's,
/// so it travels over the local control channel like any other request: each time the
/// local store connects, and each time the host tells a new one (after a reload, and
/// when a surface first knows its cell size).
///
/// One request is out at a time. An ask while one is out is remembered as one more send,
/// made when the first ends with the profile there is then, so the latest profile wins. A
/// profile equal to the one the server confirmed on this connection is not sent again. A
/// failed or refused request confirms nothing and is not retried by itself: the next
/// change or the next connection sends again. Nothing is shown and no error is logged.
@MainActor
final class TerminalProfileSender {
    private let current: @MainActor () -> TerminalProfile
    private let send: @MainActor (TerminalProfile) async throws -> Void

    private var isConnected = false
    /// Counts connections, so a request of an earlier one confirms nothing for the next.
    private var connection = 0
    /// The profile the server confirmed on this connection.
    private var confirmed: TerminalProfile?
    /// An ask came while a request was out.
    private var owed = false

    /// The request that is out, for a test to await. Nil when none is.
    private(set) var inFlight: Task<Void, Never>?

    /// - Parameters:
    ///   - current: the host's profile now.
    ///   - send: one request; throws when it fails or is refused.
    init(current: @escaping @MainActor () -> TerminalProfile,
         send: @escaping @MainActor (TerminalProfile) async throws -> Void) {
        self.current = current
        self.send = send
    }

    /// The local store became connected: what it confirmed before is forgotten.
    func connected() {
        isConnected = true
        connection += 1
        confirmed = nil
        ask()
    }

    /// The local store is no longer connected: nothing is sent until `connected()`.
    func disconnected() {
        isConnected = false
        confirmed = nil
        owed = false
    }

    /// The host told a new profile.
    func changed() {
        ask()
    }

    private func ask() {
        guard isConnected else { return }
        guard inFlight == nil else {
            owed = true
            return
        }
        let profile = current()
        guard profile != confirmed else { return }
        let connection = connection
        inFlight = Task { @MainActor [weak self, send] in
            let succeeded = (try? await send(profile)) != nil
            self?.ended(profile, succeeded: succeeded, on: connection)
        }
    }

    private func ended(_ profile: TerminalProfile, succeeded: Bool, on connection: Int) {
        inFlight = nil
        if succeeded, connection == self.connection { confirmed = profile }
        if owed {
            owed = false
            ask()
        }
    }

    /// Whether a state of the local store is one the sender sends on.
    static func isConnected(_ state: WorkspaceStoreState) -> Bool {
        state == .connected
    }

    /// Tells `sender` each time `store` becomes connected and each time it leaves that,
    /// until the calling task is cancelled. Not a poll: the store's `state` is observed,
    /// as `BellTap.firstState` observes it, and each change wakes the loop to look again.
    static func follow(_ store: WorkspaceStore, with sender: TerminalProfileSender) async {
        var wasConnected = false
        while !Task.isCancelled {
            let connected = isConnected(store.state)
            if connected != wasConnected {
                wasConnected = connected
                if connected { sender.connected() } else { sender.disconnected() }
            }
            await withCheckedContinuation { (woken: CheckedContinuation<Void, Never>) in
                // Registered in the same turn as the look above, so no change can fall
                // between the two. `onChange` is called once, before the change.
                withObservationTracking {
                    _ = store.state
                } onChange: {
                    woken.resume()
                }
            }
        }
    }
}
