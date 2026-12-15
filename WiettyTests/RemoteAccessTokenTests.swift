import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The token is a secret: every comparison of two tokens, or of a file's content with a
/// token, goes through a Bool, so a failure never prints one.
@Suite struct RemoteAccessTokenTests {
    private static let legacyKey = "wietty.remote.token"

    /// A `remote-token` file in a directory of its own, not yet made.
    private func freshFile() -> URL {
        TestScratch.root.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent(RemoteAccessToken.fileName)
    }

    private func suite() -> UserDefaults {
        UserDefaults(suiteName: "test.token.\(UUID().uuidString)")!
    }

    private func contents(of file: URL) -> String? {
        (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isHexToken(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy(\.isHexDigit)
    }

    @Test func theFileNameIsRemoteToken() {
        #expect(RemoteAccessToken.fileName == "remote-token")
    }

    @Test func aTokenIsGeneratedOnceAndKept() {
        let file = freshFile()
        let token = RemoteAccessToken(file: file, legacy: nil)
        let first = token.value
        let stable = token.value == first
        #expect(stable)
        #expect(isHexToken(first))
        let written = contents(of: file) == first
        #expect(written)
        #expect(!token.saveFailed)
    }

    @Test func anotherInstanceOnTheSameFileReadsTheSameToken() {
        let file = freshFile()
        let first = RemoteAccessToken(file: file, legacy: nil).value
        let same = RemoteAccessToken(file: file, legacy: nil).value == first
        #expect(same)
    }

    @Test func theFileIsOnlyTheUsers() throws {
        let file = freshFile()
        _ = RemoteAccessToken(file: file, legacy: nil).value
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
    }

    @Test func aFirstReadTakesTheTokenOfTheOldDefaults() {
        let file = freshFile()
        let defaults = suite()
        let old = "0123456789abcdef0123456789abcdef"
        defaults.set(old, forKey: Self.legacyKey)

        let value = RemoteAccessToken(file: file, legacy: defaults).value
        let taken = value == old
        #expect(taken)
        let written = contents(of: file) == old
        #expect(written)
        let left = defaults.string(forKey: Self.legacyKey) == old
        #expect(left)
    }

    @Test func anExistingFileWinsOverTheOldDefaults() throws {
        let file = freshFile()
        let kept = RemoteAccessToken(file: file, legacy: nil).value
        let defaults = suite()
        defaults.set("fedcba9876543210fedcba9876543210", forKey: Self.legacyKey)

        let value = RemoteAccessToken(file: file, legacy: defaults).value
        let fileWins = value == kept
        #expect(fileWins)
    }

    @Test func noLegacyMeansNoDefaultsAreRead() {
        let file = freshFile()
        let defaults = suite()
        let old = "0123456789abcdef0123456789abcdef"
        defaults.set(old, forKey: Self.legacyKey)

        let value = RemoteAccessToken(file: file, legacy: nil).value
        #expect(isHexToken(value))
        let generated = value != old
        #expect(generated)
    }

    @Test func regenerateReplacesTheFile() {
        let file = freshFile()
        let token = RemoteAccessToken(file: file, legacy: nil)
        let old = token.value
        let new = token.regenerate()
        let changed = new != old
        #expect(changed)
        let held = token.value == new
        #expect(held)
        let reread = RemoteAccessToken(file: file, legacy: nil).value == new
        #expect(reread)
    }

    @Test func matchesComparesWithTheValue() {
        let token = RemoteAccessToken(file: freshFile(), legacy: nil)
        #expect(token.matches(token.value))
        #expect(!token.matches(nil))
        #expect(!token.matches(""))
        #expect(!token.matches("wrong"))
    }

    @Test func anUnwritableDirectoryKeepsTheTokenForThisRun() {
        let file = URL(fileURLWithPath: "/dev/null/x").appendingPathComponent(RemoteAccessToken.fileName)
        let token = RemoteAccessToken(file: file, legacy: nil)
        let first = token.value
        let stable = token.value == first
        #expect(stable)
        #expect(isHexToken(first))
        #expect(token.saveFailed)
    }

    @Test func aFileThatIsEmptyOrNotHexIsReplaced() throws {
        let file = freshFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("\n".utf8).write(to: file)
        let value = RemoteAccessToken(file: file, legacy: nil).value
        #expect(isHexToken(value))
        let written = contents(of: file) == value
        #expect(written)

        try Data("not a token\n".utf8).write(to: file)
        let other = RemoteAccessToken(file: file, legacy: nil).value
        #expect(isHexToken(other))
        let rewritten = contents(of: file) == other
        #expect(rewritten)
    }
}

extension RemoteAccessToken {
    /// A token on a file of its own under `TestScratch`, reading no `UserDefaults`.
    static func temporary() -> RemoteAccessToken {
        RemoteAccessToken(file: TestScratch.root.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent(fileName), legacy: nil)
    }
}
