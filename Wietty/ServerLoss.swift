import Foundation

/// What a connect to the server's control socket says of the server.
enum ServerPresence: Equatable {
    /// Something accepted the connection.
    case up
    /// No socket file: a server that stopped removes it, and so does one that never ran.
    case stopped
    /// A socket file nobody listens on: a server that was killed or crashed leaves it.
    case died
}

/// A window that lost its server: what it does about it, and what it says.
///
/// A server that died is launched again by the window, once, and the window says so.
/// One that dies again within `relaunchGap` of that launch is not, so a server that
/// cannot stay up is not launched in a loop. One that was stopped (another window's
/// Quit and Stop Server, a logout) was somebody's choice and is never launched by
/// itself. In both cases the section offers Start Server.
enum ServerLoss {
    /// Why the section offers Start Server.
    enum Reason: Equatable {
        case stopped
        case diedAgain
        /// A launch failed: at the app's start, or after a death.
        case notStarted
    }

    enum Step: Equatable {
        /// A server answers: the store's own retry reconnects.
        case nothing
        case relaunch
        case offerStart(Reason)
    }

    /// How long after a launch for a death the next death is not launched for.
    static let relaunchGap: TimeInterval = 60
    static let relaunchedSentence =
        "The server stopped unexpectedly and was started again. Its terminals ended."
    static let diedAgainSentence = "The server stopped unexpectedly again and was not started."
    static let startTitle = "Start Server"

    /// - Parameter lastRelaunch: when this window last launched a server for a death,
    ///   or nil. A launch by Start Server or at the app's start does not count.
    static func step(presence: ServerPresence, lastRelaunch: Date?, now: Date) -> Step {
        switch presence {
        case .up: return .nothing
        case .stopped: return .offerStart(.stopped)
        case .died:
            guard let lastRelaunch else { return .relaunch }
            return now.timeIntervalSince(lastRelaunch) >= relaunchGap
                ? .relaunch : .offerStart(.diedAgain)
        }
    }

    /// The local section's line beside Start Server.
    static func text(_ reason: Reason) -> String {
        switch reason {
        case .stopped: "The server was stopped."
        case .diedAgain: "The server stopped unexpectedly."
        case .notStarted: "The server is not running."
        }
    }
}
