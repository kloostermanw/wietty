import Darwin
import Foundation

/// Why a settings directory's lock was not taken.
package enum ServerLockError: Error, Equatable {
    /// Another process holds it: a server already serves this directory.
    case held
    /// The file could not be opened or locked, with the `errno`.
    case failed(Int32)
}

extension ServerLockError: CustomStringConvertible {
    /// What a user reads after "Could not start the server: ".
    package var description: String {
        switch self {
        case .held: "another Wietty serves this settings directory"
        case .failed(let code): "could not lock \(ServerLock.fileName) (\(String(cString: strerror(code))))"
        }
    }
}

/// The exclusive lock of one settings directory (issue #84, phase 5): whoever holds it
/// is that directory's server, and takes it before binding anything, so a second server
/// never replaces the first one's sockets.
///
/// A lock of `flock`, which the kernel drops when the process ends, however it ends,
/// so there is nothing stale to clean up and the file is never removed. Held for as
/// long as this object lives.
package final class ServerLock {
    package static let fileName = "server.lock"

    private let descriptor: Int32

    /// Takes the lock on the file at `url`, making the file and its directory when
    /// they are missing.
    package init(at url: URL) throws {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // `O_CLOEXEC` is required: the lock belongs to the open file, a child inherits
        // the descriptor, and a shell holding it would outlive its server with the lock.
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw ServerLockError.failed(errno) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            throw code == EWOULDBLOCK ? ServerLockError.held : ServerLockError.failed(code)
        }
        self.descriptor = descriptor
    }

    /// Whether the descriptor is closed in a child that execs. Read by a test.
    package var closesOnExec: Bool {
        fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0
    }

    deinit { close(descriptor) }
}
