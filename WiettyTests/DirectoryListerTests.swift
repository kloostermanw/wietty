import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

@MainActor
@Suite struct DirectoryListerTests {
    private let fm = FileManager.default

    /// A fresh folder, resolved, so a path compared with a listing's is the same text.
    private func makeRoot() throws -> URL {
        let url = TestScratch.root.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func mkdir(_ name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func list(_ path: String?, hidden: Bool = false, home: String = "/nonexistent-home",
                      workspaces: [String: UUID] = [:]) throws -> DirectoryListing {
        try DirectoryLister.list(path: path, hidden: hidden, home: home, workspaces: workspaces)
    }

    private func failure(_ path: String?, home: String = "/nonexistent-home") -> ControlError? {
        do {
            _ = try list(path, home: home)
            return nil
        } catch let error as ControlError {
            return error
        } catch { return nil }
    }

    @Test func nilIsHome() throws {
        let home = try makeRoot()
        _ = try mkdir("repos", in: home)
        let listing = try list(nil, home: home.path)
        #expect(listing.path == home.path)
        #expect(listing.entries.map(\.name) == ["repos"])
    }

    @Test func aTildeIsExpandedAgainstHome() throws {
        let home = try makeRoot()
        _ = try mkdir("repos/inner", in: home)
        #expect(try list("~", home: home.path).path == home.path)
        let listing = try list("~/repos", home: home.path)
        #expect(listing.path == home.appendingPathComponent("repos").path)
        #expect(listing.entries.map(\.name) == ["inner"])
    }

    @Test func theAnswersPathIsStandardizedAndTheParentIsTheFolderAbove() throws {
        let root = try makeRoot()
        _ = try mkdir("a/b", in: root)
        let listing = try list(root.path + "/a/../a/b/")
        #expect(listing.path == root.appendingPathComponent("a/b").path)
        #expect(listing.parent == root.appendingPathComponent("a").path)
    }

    @Test func theParentIsNilAtTheRoot() throws {
        let listing = try list("/")
        #expect(listing.path == "/")
        #expect(listing.parent == nil)
    }

    @Test func onlyFoldersAreListedAndASymlinkToAFolderCounts() throws {
        let root = try makeRoot()
        _ = try mkdir("folder", in: root)
        try Data().write(to: root.appendingPathComponent("file.txt"))
        let target = try mkdir("target", in: root)
        try fm.createSymbolicLink(at: root.appendingPathComponent("link-to-folder"), withDestinationURL: target)
        try fm.createSymbolicLink(at: root.appendingPathComponent("link-to-file"),
                                  withDestinationURL: root.appendingPathComponent("file.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("dangling"),
                                  withDestinationURL: root.appendingPathComponent("nowhere"))

        let names = try list(root.path).entries.map(\.name)

        #expect(names == ["folder", "link-to-folder", "target"])
    }

    @Test func hiddenFoldersComeOnlyWhenAsked() throws {
        let root = try makeRoot()
        _ = try mkdir(".hidden", in: root)
        _ = try mkdir("shown", in: root)
        #expect(try list(root.path).entries.map(\.name) == ["shown"])
        #expect(try list(root.path, hidden: true).entries.map(\.name) == [".hidden", "shown"])
    }

    @Test func entriesAreSortedTheWayFinderSortsThem() throws {
        let root = try makeRoot()
        for name in ["b", "C", "item10", "item2", "a"] { _ = try mkdir(name, in: root) }
        let names = try list(root.path).entries.map(\.name)
        #expect(names == ["a", "b", "C", "item2", "item10"])
    }

    @Test func gitAndConfigAreMarked() throws {
        let root = try makeRoot()
        let both = try mkdir("both", in: root)
        _ = try mkdir(".git", in: both)
        try Data("{}".utf8).write(to: both.appendingPathComponent("wietty.json"))
        let worktree = try mkdir("worktree", in: root)
        try Data("gitdir: x".utf8).write(to: worktree.appendingPathComponent(".git"))
        let configAsFolder = try mkdir("config-folder", in: root)
        _ = try mkdir("wietty.json", in: configAsFolder)
        _ = try mkdir("plain", in: root)

        let entries = Dictionary(uniqueKeysWithValues: try list(root.path).entries.map { ($0.name, $0) })

        #expect(entries["both"]?.git == true)
        #expect(entries["both"]?.config == true)
        #expect(entries["worktree"]?.git == true, "a .git file counts, as a worktree has one")
        #expect(entries["worktree"]?.config == false)
        #expect(entries["config-folder"]?.config == false, "wietty.json has to be a file")
        #expect(entries["plain"]?.git == false)
        #expect(entries["plain"]?.config == false)
    }

    @Test func aWorkspaceIsNamedOnItsEntry() throws {
        let root = try makeRoot()
        let project = try mkdir("project", in: root)
        _ = try mkdir("other", in: root)
        let id = UUID()

        let entries = try list(root.path, workspaces: [project.path: id]).entries

        #expect(entries.map(\.workspace) == [nil, id])
    }

    @Test func aWorkspaceAddedThroughASymlinkIsMarkedOnTheRealFolder() throws {
        let root = try makeRoot()
        let real = try mkdir("real", in: root)
        let viaLink = root.appendingPathComponent("via-link")
        try fm.createSymbolicLink(at: viaLink, withDestinationURL: real)
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.lister.\(UUID().uuidString)")!,
                                 service: FakeTerminalService(), gitProvider: FakeGitInfoProvider())
        let added = try store.addProject(url: viaLink)

        let map = store.workspacesByResolvedPath()
        #expect(map == [real.path: added.id])
        // The stored path is the link, as the user added it.
        #expect(added.url.standardizedFileURL.path == viaLink.path)

        let entries = try list(root.path, workspaces: map).entries
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.workspace) })
        #expect(byName["real"] == added.id)
        #expect(byName["via-link"] == added.id, "the link resolves to the same folder")
        // Agrees with the store's own duplicate check.
        #expect(store.workspace(atFolder: real)?.id == added.id)
    }

    @Test func theCapIsTwoThousandAndSaysTruncated() throws {
        let root = try makeRoot()
        for index in 0...DirectoryLister.limit { _ = try mkdir(String(format: "d%04d", index), in: root) }

        let listing = try list(root.path)

        #expect(listing.entries.count == DirectoryLister.limit)
        #expect(listing.truncated)
        #expect(listing.entries.first?.name == "d0000")
    }

    @Test func exactlyTheCapIsNotTruncated() throws {
        let root = try makeRoot()
        for index in 0..<DirectoryLister.limit { _ = try mkdir(String(format: "d%04d", index), in: root) }
        let listing = try list(root.path)
        #expect(listing.entries.count == DirectoryLister.limit)
        #expect(!listing.truncated)
    }

    @Test func aFileIsNotAFolder() throws {
        let root = try makeRoot()
        let file = root.appendingPathComponent("file.txt")
        try Data().write(to: file)
        #expect(failure(file.path) == ControlError(code: "invalid", message: "Not a folder."))
    }

    @Test func aMissingPathIsNotAFolder() throws {
        let root = try makeRoot()
        #expect(failure(root.appendingPathComponent("missing").path)
                == ControlError(code: "invalid", message: "Not a folder."))
    }

    @Test func anUnreadableFolderFails() throws {
        let root = try makeRoot()
        let locked = try mkdir("locked", in: root)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(failure(locked.path) == ControlError(code: "failed", message: "The folder could not be read."))
    }
}
