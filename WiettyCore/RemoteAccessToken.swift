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
            let token = Self.read(file) ?? legacy?.string(forKey: Self.legacyKey).flatMap(Self.valid)
                ?? Self.randomToken()
            if Self.read(file) != token { failed = !Self.write(token, to: file) }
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

    /// The token the file holds, or nil for no file, an unreadable one, or one whose
    /// text is not a token.
    private static func read(_ file: URL) -> String? {
        guard let data = try? Data(contentsOf: file),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return valid(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The text when it is a token (not empty, ASCII hex digits only), else nil.
    private static func valid(_ text: String) -> String? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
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
