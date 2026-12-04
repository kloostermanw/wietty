import CryptoKit
import Foundation

/// One entry in a workspace's freshness cache: the result of a passing check kept
/// against the hash of its `watch` file, so a later tick can let the result stand
/// without running the command while the file is unchanged. The effective script
/// (the command with the workspace-wide `shell_init` prepended) is stored too, so
/// editing the command or a `shell_init` line invalidates a stale passing result.
package struct FreshnessCacheEntry: Equatable, Sendable {
    /// Spelled out because the implicit memberwise one is internal and its
    /// callers are in the other module.
    package init(watchHash: String, command: String, result: FreshnessResult) {
        self.watchHash = watchHash
        self.command = command
        self.result = result
    }

    package var watchHash: String
    package var command: String
    package var result: FreshnessResult
}

/// A workspace's freshness cache, keyed by check name. Held in memory per workspace
/// by `ProjectStore`, written by its scheduled pass and forgotten per check by Run
/// now, so it lives for the session and is rebuilt from launch.
package typealias FreshnessCache = [String: FreshnessCacheEntry]

/// What the cache says about one check. Pure but for `hashFile`.
package enum FreshnessDecision: Equatable {
    /// A cached passing result still stands; run nothing.
    case reuse
    /// The check has to run. `script` is what runs (the workspace-wide `shell_init`
    /// ahead of the command) and the key a pass is remembered against with
    /// `watchHash`; `watchHash` is nil when there is nothing to cache against (no
    /// `watch`, or a watch file that cannot be read).
    case run(script: String, watchHash: String?)
}

/// The cache rule of a workspace's freshness checks. Running a check is
/// `CheckSupervisor`'s, for the scheduled pass and Run now alike; this type only
/// says whether a remembered passing result still stands.
package struct FreshnessService: Sendable {
    /// Hashes a `watch` file's contents, or returns `nil` when it cannot be read.
    /// Injected so tests can drive caching without touching the filesystem.
    private let hashFile: @Sendable (URL) -> String?

    package init(hashFile: @escaping @Sendable (URL) -> String? = FreshnessService.hashFileContents) {
        self.hashFile = hashFile
    }

    /// A check with a readable `watch` file is reused while its file's hash and its
    /// script are those of the remembered pass; otherwise it runs. The script keys
    /// the cache because it is what actually runs: editing the command or a
    /// `shell_init` line busts a stale pass. A file that cannot be hashed cannot be
    /// remembered against, so that check runs on every tick.
    package func decision(for config: CheckConfig, name: String, in folder: URL,
                          cache: FreshnessCache, shellInit: [String]) -> FreshnessDecision {
        let script = ShellPrelude.script(lines: shellInit, command: config.command)
        guard let watch = config.watch,
              let hash = hashFile(folder.appendingPathComponent(watch)) else {
            return .run(script: script, watchHash: nil)
        }
        if let cached = cache[name], cached.watchHash == hash, cached.command == script {
            return .reuse
        }
        return .run(script: script, watchHash: hash)
    }

    /// The default hasher: SHA-256 of the file's contents, hex encoded. A file that
    /// cannot be read (missing, unreadable) hashes to `nil`, which `decision` treats
    /// as "cannot cache", so the check runs.
    package static func hashFileContents(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
