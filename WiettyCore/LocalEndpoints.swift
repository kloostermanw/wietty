import Foundation

/// Where this Mac's core listens for its own window: the two Unix sockets a frontend
/// connects to. An empty path is a socket the core could not name, which a client
/// finds unreachable.
package struct LocalEndpoints: Equatable, Sendable {
    /// The control channel's Unix socket.
    package let control: String
    /// The terminal stream's Unix socket.
    package let stream: String

    package init(control: String, stream: String) {
        self.control = control
        self.stream = stream
    }
}
