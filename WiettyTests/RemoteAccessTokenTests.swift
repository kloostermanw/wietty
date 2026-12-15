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
        let hex = isHexToken(first)
        #expect(hex)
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
        let hex = isHexToken(value)
        #expect(hex)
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
        let matchesValue = token.matches(token.value)
        #expect(matchesValue)
        let matchesNil = token.matches(nil)
        #expect(!matchesNil)
        let matchesEmpty = token.matches("")
        #expect(!matchesEmpty)
        let matchesOther = token.matches("wrong")
        #expect(!matchesOther)
    }

    @Test func anUnwritableDirectoryKeepsTheTokenForThisRun() {
        let file = URL(fileURLWithPath: "/dev/null/x").appendingPathComponent(RemoteAccessToken.fileName)
        let token = RemoteAccessToken(file: file, legacy: nil)
        let first = token.value
        let stable = token.value == first
        #expect(stable)
        let hex = isHexToken(first)
        #expect(hex)
        #expect(token.saveFailed)
    }

    @Test func aFileThatIsEmptyOrNotHexIsReplaced() throws {
        let file = freshFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("\n".utf8).write(to: file)
        let value = RemoteAccessToken(file: file, legacy: nil).value
        let hex = isHexToken(value)
        #expect(hex)
        let written = contents(of: file) == value
        #expect(written)

        try Data("not a token\n".utf8).write(to: file)
        let other = RemoteAccessToken(file: file, legacy: nil).value
        let otherHex = isHexToken(other)
        #expect(otherHex)
        let rewritten = contents(of: file) == other
        #expect(rewritten)
    }

    /// Hex of the wrong length is not a token any build made: replaced like garbage.
    @Test func hexOfTheWrongLengthIsReplaced() throws {
        for text in ["abcd\n", String(repeating: "a", count: 33) + "\n"] {
            let file = freshFile()
            try write(text, to: file, mode: 0o600)
            let value = RemoteAccessToken(file: file, legacy: nil).value
            let hex = isHexToken(value)
            #expect(hex)
            let replaced = contents(of: file) == value
            #expect(replaced)
        }
    }

    /// A file that is there but cannot be read may hold the token every paired device
    /// has: it is not replaced, the token of this run is in memory only, and the failure
    /// is said as a failed save.
    @Test func anUnreadableFileIsKeptAndTheTokenLivesForThisRun() throws {
        let file = freshFile()
        let kept = "00112233445566778899aabbccddeeff"
        try write(kept + "\n", to: file, mode: 0o000)
        defer { chmod(file.path, 0o600) }

        let token = RemoteAccessToken(file: file, legacy: nil)
        let first = token.value
        let stable = token.value == first
        #expect(stable)
        let hex = isHexToken(first)
        #expect(hex)
        #expect(token.saveFailed)

        let defaults = suite()
        let old = "0123456789abcdef0123456789abcdef"
        defaults.set(old, forKey: Self.legacyKey)
        let withLegacy = RemoteAccessToken(file: file, legacy: defaults)
        let takenForTheRun = withLegacy.value == old
        #expect(takenForTheRun)
        #expect(withLegacy.saveFailed)

        chmod(file.path, 0o600)
        let untouched = contents(of: file) == kept
        #expect(untouched)
    }

    @Test func aWideModeIsNarrowedOnRead() throws {
        let file = freshFile()
        let kept = "00112233445566778899aabbccddeeff"
        try write(kept + "\n", to: file, mode: 0o644)

        let value = RemoteAccessToken(file: file, legacy: nil).value
        let same = value == kept
        #expect(same)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
        let unchanged = contents(of: file) == kept
        #expect(unchanged)
    }

    @Test func anEmptyOrNonHexLegacyValueIsNotTaken() {
        for old in ["", "not a token, not hex at all!!!!!"] {
            let file = freshFile()
            let defaults = suite()
            defaults.set(old, forKey: Self.legacyKey)
            let value = RemoteAccessToken(file: file, legacy: defaults).value
            let hex = isHexToken(value)
            #expect(hex)
            let notTaken = value != old
            #expect(notTaken)
            let written = contents(of: file) == value
            #expect(written)
        }
    }

    /// Writes `text` to `file`, making its directory, and gives it `mode`.
    private func write(_ text: String, to file: URL, mode: Int) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }
}

extension RemoteAccessToken {
    /// A token on a file of its own under `TestScratch`, reading no `UserDefaults`.
    static func temporary() -> RemoteAccessToken {
        RemoteAccessToken(file: TestScratch.root.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent(fileName), legacy: nil)
    }
}
