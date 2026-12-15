import Foundation

/// Where Wietty's files are: `config`, `frontend`, `ghostty.cfg`, the prompt
/// templates and the saved terminal profile.
///
/// One server serves one directory (issue #84, phase 5), so this is also what says
/// which server an app belongs to. Under a test host it is the run's sandbox and
/// nothing overrides that, so a test run cannot be pointed at a real directory.
package enum SettingsDirectory {
    /// Moves the directory, for a build run beside an installed Wietty.
    package static let environmentKey = "WIETTY_CONFIG_DIR"

    package static var url: URL {
        resolve(testHost: TestHost.isActive, sandbox: TestHost.sandbox,
                environment: ProcessInfo.processInfo.environment, home: NSHomeDirectory())
    }

    /// Whether `WIETTY_CONFIG_DIR` moved the directory. A server of a moved directory
    /// reads no `UserDefaults`: no old settings are migrated and no token is taken over,
    /// so it shares nothing with the Wietty installed beside it.
    package static var isMoved: Bool {
        isMoved(testHost: TestHost.isActive, environment: ProcessInfo.processInfo.environment)
    }

    package static func isMoved(testHost: Bool, environment: [String: String]) -> Bool {
        !testHost && !(environment[environmentKey] ?? "").isEmpty
    }

    /// `sandbox` is evaluated only for a test host: making `TestHost.sandbox` empties it,
    /// and a server or an app launched beside a test run, with the same `TMPDIR`, would
    /// otherwise remove that run's settings, lock and sockets.
    package static func resolve(testHost: Bool, sandbox: @autoclosure () -> URL, environment: [String: String],
                                home: String) -> URL {
        if testHost { return sandbox() }
        if let moved = environment[environmentKey], !moved.isEmpty {
            return URL(fileURLWithPath: moved, isDirectory: true)
        }
        return URL(fileURLWithPath: home).appendingPathComponent(".config/wietty")
    }
}
