import Foundation
import Security

/// The shared secret required on every remote request and socket. Kept in a file of
/// the settings directory (`remote-token`, mode 0600), so it belongs to that
/// directory's server and to nobody else's: a token in `UserDefaults` is per bundle,
/// and a server run for a test or beside an installed Wietty would read the user's own.
///
/// Read once and held in memory. Never logged.
package final class RemoteAccessToken: @unchecked Sendable {
    package static let fileName = "remote-token"
    private static let legacyKey = "wietty.remote.token"

    private let file: URL
    private let legacy: UserDefaults?
    private let lock = NSLock()
    private var cached: String?
    private var failed = false

    /// - Parameter legacy: where older builds kept the token. A first read with no file
    ///   takes it from there and leaves it, so an older build still finds its own. Nil
    ///   reads no `UserDefaults`.
    package init(file: URL, legacy: UserDefaults?) {
        self.file = file
        self.legacy = legacy
    }

    package var value: String {
        lock.withLock {
            if let cached { return cached }
            let state = Self.read(file)
            if case let .holds(kept?) = state {
                cached = kept
                return kept
            }
            let token = legacy?.string(forKey: Self.legacyKey).flatMap(Self.valid) ?? Self.randomToken()
            switch state {
            case .unreadable:
                // A file is there but could not be read: it may hold the token every
                // paired device has, so it is never replaced. This run's token lives in
                // memory only, and the failure is said as a failed save.
                failed = true
            case .absent, .holds:
                failed = !Self.write(token, to: file)
            }
            cached = token
            return token
        }
    }

    /// Whether the last write of the file failed: the token then lives for this run only.
    package var saveFailed: Bool { lock.withLock { failed } }

    @discardableResult
    package func regenerate() -> String {
        lock.withLock {
            let token = Self.randomToken()
            failed = !Self.write(token, to: file)
            cached = token
            return token
        }
    }

    package func matches(_ candidate: String?) -> Bool {
        guard let candidate, !candidate.isEmpty else { return false }
        return candidate == value
    }

    /// What the file is: not there, there but unreadable, or read (with its token, or
    /// nil when its text is not one).
    private enum FileState {
        case absent
        case unreadable
        case holds(String?)
    }

    /// Larger than any token file; a file this long is not one.
    private static let readLimit = 4096

    /// Reads the file. Only "no such file" is `absent`: any other failure (no
    /// permission, an I/O error, a directory) is `unreadable`. A file read whose mode
    /// lets anyone but the user in is narrowed to 0600; a failure of that is ignored.
    private static func read(_ file: URL) -> FileState {
        let fd = open(file.path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { return errno == ENOENT ? .absent : .unreadable }
        defer { close(fd) }
        var bytes = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while bytes.count <= readLimit {
            let n = buffer.withUnsafeMutableBytes { Foundation.read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                return .unreadable
            }
            if n == 0 { break }
            bytes.append(contentsOf: buffer[0..<n])
        }
        var info = stat()
        if fstat(fd, &info) == 0, info.st_mode & 0o077 != 0 { _ = fchmod(fd, 0o600) }
        guard bytes.count <= readLimit, let text = String(bytes: bytes, encoding: .utf8) else {
            return .holds(nil)
        }
        return .holds(valid(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// The text when it is a token as every build has made one (32 ASCII hex digits),
    /// else nil. Either case is taken, so a hand edit to capitals is kept.
    private static func valid(_ text: String) -> String? {
        guard text.utf8.count == 32, text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return text
    }

    /// Writes the token to a temporary file beside `file`, created with mode 0600 so it
    /// is never readable by anyone else, and renames it over `file`. False when any step
    /// fails, and the temporary file is removed then.
    private static func write(_ token: String, to file: URL) -> Bool {
        let directory = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return false
        }
        let temporary = directory.appendingPathComponent("\(fileName).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_CREAT | O_WRONLY | O_EXCL, 0o600)
        guard fd >= 0 else { return false }
        let bytes = Array((token + "\n").utf8)
        var written = 0
        var ok = true
        while written < bytes.count {
            let n = bytes.withUnsafeBufferPointer {
                Foundation.write(fd, $0.baseAddress! + written, $0.count - written)
            }
            if n < 0 {
                if errno == EINTR { continue }
                ok = false
                break
            }
            written += n
        }
        if close(fd) != 0 { ok = false }
        if ok, rename(temporary.path, file.path) == 0 { return true }
        unlink(temporary.path)
        return false
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            // Fall back to the system RNG rather than emit an all-zero token.
            bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
