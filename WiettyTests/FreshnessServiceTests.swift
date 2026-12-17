import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The cache rule of a workspace's checks: whether a check's last passing result
/// still stands (`reuse`) or the check has to run, and what to remember it against.
/// Running is `CheckSupervisor`'s; this is only the decision.
@Suite struct FreshnessServiceTests {
    private let folder = URL(fileURLWithPath: "/tmp/x")

    private func service(hash: @escaping @Sendable (URL) -> String?) -> FreshnessService {
        FreshnessService(hashFile: hash)
    }

    private func entry(hash: String, script: String) -> FreshnessCacheEntry {
        FreshnessCacheEntry(watchHash: hash, command: script,
                            result: FreshnessResult(name: "c", actionNeeded: false, message: "c"))
    }

    /// An unchanged watch file and an unchanged script keep the remembered pass.
    @Test func reusesAPassWhenTheHashAndTheScriptAreUnchanged() {
        let svc = service(hash: { _ in "hash-1" })
        let decision = svc.decision(
            for: CheckConfig(command: "check", watch: "composer.lock"), name: "c", in: folder,
            cache: ["c": entry(hash: "hash-1", script: "check")], shellInit: [])
        #expect(decision == .reuse)
    }

    /// A first run of a watched check remembers it against the file's hash.
    @Test func runsAWatchedCheckWithNothingRememberedAndHandsTheHash() {
        let svc = service(hash: { _ in "hash-1" })
        let decision = svc.decision(
            for: CheckConfig(command: "check", watch: "composer.lock"), name: "c", in: folder,
            cache: [:], shellInit: [])
        #expect(decision == .run(script: "check", watchHash: "hash-1"))
    }

    @Test func runsWhenTheWatchFileChanged() {
        let svc = service(hash: { _ in "hash-2" })
        let decision = svc.decision(
            for: CheckConfig(command: "check", watch: "composer.lock"), name: "c", in: folder,
            cache: ["c": entry(hash: "hash-1", script: "check")], shellInit: [])
        #expect(decision == .run(script: "check", watchHash: "hash-2"))
    }

    /// Editing the command invalidates a remembered pass even with the file unchanged.
    @Test func runsWhenTheCommandChanged() {
        let svc = service(hash: { _ in "hash-1" })
        let decision = svc.decision(
            for: CheckConfig(command: "new", watch: "f"), name: "c", in: folder,
            cache: ["c": entry(hash: "hash-1", script: "old")], shellInit: [])
        #expect(decision == .run(script: "new", watchHash: "hash-1"))
    }

    /// The script is the workspace-wide `shell_init` ahead of the command, so editing
    /// a `shell_init` line invalidates a remembered pass too.
    @Test func runsWhenTheShellInitChanged() {
        let svc = service(hash: { _ in "hash-1" })
        let decision = svc.decision(
            for: CheckConfig(command: "check", watch: "f"), name: "c", in: folder,
            cache: ["c": entry(hash: "hash-1", script: "export A=1\ncheck")], shellInit: ["export A=2"])
        #expect(decision == .run(script: "export A=2\ncheck", watchHash: "hash-1"))
    }

    /// A watch file that cannot be read cannot be remembered against, so the check
    /// runs on every tick like an ordinary one.
    @Test func runsWithNothingToCacheAgainstWhenTheWatchFileIsUnreadable() {
        let svc = service(hash: { _ in nil })
        let decision = svc.decision(
            for: CheckConfig(command: "check", watch: "missing.lock"), name: "c", in: folder,
            cache: ["c": entry(hash: "hash-1", script: "check")], shellInit: [])
        #expect(decision == .run(script: "check", watchHash: nil))
    }

    @Test func runsWithNothingToCacheAgainstWithoutAWatch() {
        let svc = service(hash: { _ in "hash-1" })
        let decision = svc.decision(
            for: CheckConfig(command: "git status"), name: "c", in: folder,
            cache: [:], shellInit: ["export PATH=/opt/bin:$PATH", "source .env"])
        #expect(decision == .run(script: "export PATH=/opt/bin:$PATH\nsource .env\ngit status", watchHash: nil))
    }

    /// The `watch` path is resolved against the workspace folder, so "src/composer.lock"
    /// hashes the file inside the workspace, not a bare or absolute path.
    @Test func watchFileResolvesRelativeToWorkspace() {
        let captured = CapturedURL()
        let svc = service(hash: { url in captured.record(url); return "h" })
        _ = svc.decision(for: CheckConfig(command: "x", watch: "src/composer.lock"), name: "c",
                         in: URL(fileURLWithPath: "/tmp/ws"), cache: [:], shellInit: [])
        #expect(captured.path == "/tmp/ws/src/composer.lock")
    }

    /// A workspace needs the marker when any check is asking for action, and not
    /// when every check is clean or there are none.
    @Test func needsAttentionSummarizesActionable() {
        #expect([FreshnessResult]().needsAttention == false)
        #expect([FreshnessResult(name: "a", actionNeeded: false, message: "a")].needsAttention == false)
        #expect([
            FreshnessResult(name: "a", actionNeeded: false, message: "a"),
            FreshnessResult(name: "b", actionNeeded: true, message: "b"),
        ].needsAttention == true)
    }

    /// The real hasher is stable for identical contents and changes when the file
    /// changes, which is the whole basis of "skip until the file changes", and a
    /// missing file hashes to nil so an unreadable watch falls back to running.
    @Test func hashFileContentsIsStableAndContentSensitive() throws {
        let dir = TestScratch.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("composer.lock")

        try "one".write(to: file, atomically: true, encoding: .utf8)
        let first = FreshnessService.hashFileContents(file)
        #expect(first != nil)
        #expect(FreshnessService.hashFileContents(file) == first)

        try "two".write(to: file, atomically: true, encoding: .utf8)
        #expect(FreshnessService.hashFileContents(file) != first)

        #expect(FreshnessService.hashFileContents(dir.appendingPathComponent("missing")) == nil)
    }

    private final class CapturedURL: @unchecked Sendable {
        var path = ""
        func record(_ url: URL) { path = url.path }
    }
}
