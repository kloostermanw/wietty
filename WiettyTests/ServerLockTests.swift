import Foundation
import Testing
import WiettyCore

struct ServerLockTests {
    private func scratch() throws -> URL {
        let url = TestScratch.root.appendingPathComponent("lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.appendingPathComponent(ServerLock.fileName)
    }

    /// What a user reads after "Could not start the server: ", never the case's name.
    @Test func theDescriptionsAreSentences() {
        #expect(String(describing: ServerLockError.held) == "another Wietty serves this settings directory")
        #expect(String(describing: ServerLockError.failed(EACCES))
                == "could not lock server.lock (\(String(cString: strerror(EACCES))))")
    }

    @Test func aSecondTakerIsRefused() throws {
        let url = try scratch()
        let first = try ServerLock(at: url)
        #expect(throws: ServerLockError.held) { _ = try ServerLock(at: url) }
        withExtendedLifetime(first) {}
    }

    @Test func aReleasedLockCanBeTakenAgain() throws {
        let url = try scratch()
        do { _ = try ServerLock(at: url) }
        _ = try ServerLock(at: url)
    }

    @Test func theDirectoryIsMadeWhenItIsMissing() throws {
        let url = TestScratch.root.appendingPathComponent("lock-\(UUID().uuidString)/deep/\(ServerLock.fileName)")
        _ = try ServerLock(at: url)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    /// A lock of `flock` belongs to the open file and a child inherits the descriptor:
    /// a shell that held it would keep the directory locked after its server died.
    @Test func theDescriptorIsClosedInAChild() throws {
        let lock = try ServerLock(at: try scratch())
        #expect(lock.closesOnExec)
    }

    @Test func aDirectoryThatCannotBeWrittenFails() throws {
        let url = URL(fileURLWithPath: "/dev/null/\(ServerLock.fileName)")
        do {
            _ = try ServerLock(at: url)
            Issue.record("expected a failure")
        } catch let error as ServerLockError {
            #expect(error != .held)
        }
    }

    @Test func theFileIsOnlyTheUsers() throws {
        let url = try scratch()
        let lock = try ServerLock(at: url)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        #expect(mode & 0o077 == 0)
        withExtendedLifetime(lock) {}
    }
}
