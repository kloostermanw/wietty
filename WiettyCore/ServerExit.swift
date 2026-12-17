import Foundation

/// How `wietty-server` ends, for the app that launched it.
package enum ServerExit {
    /// Stopped by request (`server.stop`) or by a signal.
    package static let stopped: Int32 = 0
    /// The core could not be made.
    package static let failed: Int32 = 1
    /// Another server holds this settings directory's lock (`EX_TEMPFAIL`).
    package static let lockHeld: Int32 = 75
}
