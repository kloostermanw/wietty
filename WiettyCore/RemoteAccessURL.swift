import Foundation

/// The address a browser or another Mac opens to reach this Mac's remote access.
package enum RemoteAccessURL {
    /// `http://<address>:<port>/?token=<token>`, or nil when the Mac has no address. The
    /// result holds the token: it is the answer of `settings.remote_access` and goes nowhere else.
    package static func make(address: String?, port: Int, token: String) -> String? {
        guard let address else { return nil }
        return "http://\(address):\(port)/?token=\(token)"
    }
}
