import CryptoKit
import Foundation
import Darwin

/// The names of the local sockets (the terminal stream's, each pane bridge's and the
/// control channel's), and the sweep of the ones a dead run left.
///
/// Unlike the `ipx-` sockets older builds gave each terminal's relay, these names
/// carry the pid of the process that owns them, so the sweep can tell a socket of a
/// process that is gone from one of a second Wietty running alongside, and need not
/// guess from the file's age.
package enum LocalSocketPaths {
    /// `sockaddr_un.sun_path` is this many bytes, terminator included. The per user
    /// temp directory already spends roughly half of it.
    package static let sunPathLimit = 104

    /// How old an `ipx-` socket of an older build, or a private bind directory a
    /// crash left, has to be before the sweep considers it abandoned: far longer
    /// than any bind takes, far shorter than the run whose leftovers this is for.
    package static let staleAge: TimeInterval = 3600

    /// `<tmp>/wty-<pid>.sock`
    package static func server(pid: pid_t = getpid(),
                               in directory: String = NSTemporaryDirectory()) throws -> String {
        try fitted(slashed(directory) + "wty-\(pid).sock")
    }

    /// `<tmp>/wty-<pid>-<n>.sock`, for a bridge's raw socket.
    package static func bridge(_ sequence: Int, pid: pid_t = getpid(),
                               in directory: String = NSTemporaryDirectory()) throws -> String {
        try fitted(slashed(directory) + "wty-\(pid)-\(sequence).sock")
    }

    /// `<tmp>/wty-<pid>-ctl.sock`, for the control channel's local socket
    /// (`LocalControlServer`), beside the stream's.
    package static func control(pid: pid_t = getpid(),
                                in directory: String = NSTemporaryDirectory()) throws -> String {
        try fitted(slashed(directory) + "wty-\(pid)-\(controlSuffix).sock")
    }

    /// The control channel's fixed name in a settings directory.
    package static let fixedControlName = "control.sock"
    /// The terminal stream's fixed name in a settings directory.
    package static let fixedStreamName = "stream.sock"

    /// Where the server of the settings directory `directory` listens, for the server
    /// that binds and for every app that connects: `control.sock` and `stream.sock` in
    /// it. When either does not fit a socket address (`PrivateSocket.check`), both move
    /// to `temporary` as `wty-d<hash>-ctl.sock` and `wty-d<hash>.sock`, the hash being
    /// 16 hex digits of the SHA-256 of the directory's standardised path. Decided for
    /// both together, so the two are always side by side. Empty paths when nothing fits.
    ///
    /// The `d` keeps a hash of digits only from reading as a pid to `sweep`.
    package static func fixed(in directory: URL,
                              temporary: String = NSTemporaryDirectory()) -> LocalEndpoints {
        let standard = directory.standardizedFileURL.path
        let base = slashed(standard)
        let inside = LocalEndpoints(control: base + fixedControlName, stream: base + fixedStreamName)
        if fits(inside) { return inside }
        let digest = SHA256.hash(data: Data(standard.utf8))
        let hash = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let outside = LocalEndpoints(control: slashed(temporary) + "wty-d\(hash)-\(controlSuffix).sock",
                                     stream: slashed(temporary) + "wty-d\(hash).sock")
        return fits(outside) ? outside : LocalEndpoints(control: "", stream: "")
    }

    private static func fits(_ endpoints: LocalEndpoints) -> Bool {
        (try? PrivateSocket.check(endpoints.control)) != nil
            && (try? PrivateSocket.check(endpoints.stream)) != nil
    }

    /// What stands where a bridge's name has its sequence.
    private static let controlSuffix = "ctl"

    /// Unlinks every `wty-<pid>...sock` whose process no longer exists, and every
    /// `ipx-*.sock` of the old scheme older than an hour. Returns what it removed.
    ///
    /// Also removes a private bind directory (`.wty-XXXXXX`, see `PrivateSocket`) that
    /// a crash left behind, when it is older than an hour and holds nothing but at
    /// most its socket.
    ///
    /// Only a socket is removed under a `wty-` name, and only one whose name is
    /// exactly one of the three forms above: a file of another kind, a directory and
    /// a symbolic link are left alone (a link is never followed, so nothing outside
    /// `directory` can be reached through one). "No longer exists" is `kill(pid, 0)`
    /// failing with `ESRCH`; a process of another user answers `EPERM` and is alive.
    /// The `ipx-` rule (age alone, since those names carry no pid) is the one the
    /// sweep of the relay's old sockets applied.
    @discardableResult
    package static func sweep(in directory: String = NSTemporaryDirectory()) -> [String] {
        let directory = slashed(directory)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return []
        }
        let cutoff = Date(timeIntervalSinceNow: -staleAge)
        var removed: [String] = []
        for name in names.sorted() {
            let path = directory + name
            if let pid = ownerPid(ofName: name) {
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { continue }
                guard kill(pid, 0) == -1, errno == ESRCH else { continue }
                if unlink(path) == 0 { removed.append(path) }
            } else if isPrivateDirectoryName(name) {
                if removePrivateDirectory(path, olderThan: cutoff) { removed.append(path) }
            } else if name.hasPrefix("ipx-"), name.hasSuffix(".sock") {
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR else { continue }
                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                guard let modified = attributes?[.modificationDate] as? Date,
                      modified < cutoff else { continue }
                if unlink(path) == 0 { removed.append(path) }
            }
        }
        return removed
    }

    /// Whether `name` is exactly what `mkdtemp` makes of `PrivateSocket`'s template:
    /// the prefix and six letters or digits.
    static func isPrivateDirectoryName(_ name: String) -> Bool {
        guard name.hasPrefix(PrivateSocket.directoryPrefix) else { return false }
        let suffix = name.utf8.dropFirst(PrivateSocket.directoryPrefix.utf8.count)
        return suffix.count == 6 && suffix.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
        }
    }

    /// Removes a private bind directory a crash left between `mkdtemp` and the
    /// rename: only a real directory (not a link to one), last changed before
    /// `cutoff`, holding nothing but at most the bound socket.
    private static func removePrivateDirectory(_ path: String, olderThan cutoff: Date) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                            + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
        guard modified < cutoff,
              let contents = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        if contents == [PrivateSocket.boundName] {
            let socketPath = path + "/" + PrivateSocket.boundName
            var socketInfo = stat()
            guard lstat(socketPath, &socketInfo) == 0, socketInfo.st_mode & S_IFMT == S_IFSOCK,
                  unlink(socketPath) == 0 else { return false }
        } else if !contents.isEmpty {
            return false
        }
        return rmdir(path) == 0
    }

    /// The pid in `wty-<digits>.sock`, `wty-<digits>-<digits>.sock` or
    /// `wty-<digits>-ctl.sock`, nil for any other name.
    package static func ownerPid(ofName name: String) -> pid_t? {
        guard name.hasPrefix("wty-"), name.hasSuffix(".sock") else { return nil }
        let middle = name.dropFirst(4).dropLast(5)
        let parts = middle.split(separator: "-", omittingEmptySubsequences: false)
        func isDigits(_ part: Substring) -> Bool {
            !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
        }
        guard parts.count == 1 || parts.count == 2, isDigits(parts[0]),
              let pid = pid_t(parts[0]), pid > 0 else { return nil }
        if parts.count == 2, parts[1] != controlSuffix {
            guard isDigits(parts[1]), Int(parts[1]) != nil else { return nil }
        }
        return pid
    }

    private static func slashed(_ directory: String) -> String {
        directory.hasSuffix("/") ? directory : directory + "/"
    }

    /// A path that does not fit has to fail loudly rather than bind a silently
    /// truncated one, which would leave the client connecting to a socket nobody
    /// listens on; `TMPDIR` is inherited from whatever launched the app, so this can
    /// happen. Checked here for the
    /// bind path too, the longer of the two, so a name handed out never fails later.
    private static func fitted(_ path: String) throws -> String {
        try PrivateSocket.check(path)
        return path
    }
}
