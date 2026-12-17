import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The twelve methods of workspace and group management, through `handle`.
@MainActor
@Suite struct ControlDispatcherManagementTests {
    private func makeFolder(named name: String = "proj") -> URL {
        let url = TestScratch.root.appendingPathComponent(UUID().uuidString).appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A store with two workspaces (`one`, `two`) and no group.
    private func make(home: String = FileManager.default.homeDirectoryForCurrentUser.path) throws
        -> (dispatcher: ControlDispatcher, store: ProjectStore) {
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService(), gitProvider: FakeGitInfoProvider())
        try store.addProject(url: makeFolder(named: "one"))
        try store.addProject(url: makeFolder(named: "two"))
        return (ControlDispatcher(store: store, home: home), store)
    }

    private func call<T: Encodable>(_ dispatcher: ControlDispatcher, _ method: String,
                                    _ params: T) async throws -> Result<Data, ControlError> {
        await dispatcher.handle(method: method, params: try ControlJSON.encode(params))
    }

    private func succeeded(_ result: Result<Data, ControlError>,
                           sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
        if case let .success(data) = result { return data == ControlJSON.emptyObject }
        Issue.record("not an empty success: \(result)", sourceLocation: sourceLocation)
        return false
    }

    private func value<T: Decodable>(_ type: T.Type, _ result: Result<Data, ControlError>,
                                     sourceLocation: SourceLocation = #_sourceLocation) throws -> T {
        switch result {
        case let .success(data): return try ControlJSON.decode(type, from: data)
        case let .failure(error):
            Issue.record("answered \(error.code): \(error.message)", sourceLocation: sourceLocation)
            throw error
        }
    }

    private func failure(_ result: Result<Data, ControlError>,
                         sourceLocation: SourceLocation = #_sourceLocation) -> ControlError? {
        if case let .failure(error) = result { return error }
        Issue.record("answered a result where an error was expected", sourceLocation: sourceLocation)
        return nil
    }

    private func expectError(_ result: Result<Data, ControlError>, _ code: String, _ message: String,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        guard let error = failure(result, sourceLocation: sourceLocation) else { return }
        #expect(error.code == code, sourceLocation: sourceLocation)
        #expect(error.message == message, sourceLocation: sourceLocation)
    }

    private let noWorkspace = "No such workspace."
    private let noGroup = "No such group."
    private let emptyName = "A name cannot be empty."

    // MARK: workspace.create

    @Test func createAddsTheFolderAndAnswersItsId() async throws {
        let (dispatcher, store) = try make()
        let folder = makeFolder(named: "three")
        let result = try await call(dispatcher, ControlMethod.workspaceCreate,
                                    WorkspaceCreateParams(path: folder.path))
        let created = try value(WorkspaceCreateResult.self, result)
        #expect(store.projects.last?.id == created.workspace)
        #expect(created.needsApproval == false)
        #expect(store.projects.last?.url.path == folder.standardizedFileURL.path)
    }

    @Test func createExpandsTheTilde() async throws {
        let home = makeFolder(named: "home")
        let (dispatcher, store) = try make(home: home.path)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("repos"),
                                                withIntermediateDirectories: true)
        let result = try await call(dispatcher, ControlMethod.workspaceCreate, WorkspaceCreateParams(path: "~/repos"))
        let created = try value(WorkspaceCreateResult.self, result)
        #expect(store.projects.first { $0.id == created.workspace }?.url.path
                == home.appendingPathComponent("repos").standardizedFileURL.path)
    }

    @Test func createRefusesWhatCannotBeAdded() async throws {
        let (dispatcher, store) = try make()
        let before = store.projects.count
        let missing = makeFolder().appendingPathComponent("absent")
        expectError(try await call(dispatcher, ControlMethod.workspaceCreate,
                                   WorkspaceCreateParams(path: missing.path)),
                    ControlErrorCode.invalid, "The folder does not exist.")
        let file = makeFolder().appendingPathComponent("file")
        try Data().write(to: file)
        expectError(try await call(dispatcher, ControlMethod.workspaceCreate,
                                   WorkspaceCreateParams(path: file.path)),
                    ControlErrorCode.invalid, "The path is not a folder.")
        expectError(try await call(dispatcher, ControlMethod.workspaceCreate,
                                   WorkspaceCreateParams(path: "relative/path")),
                    ControlErrorCode.invalid, "The path is not a folder.")
        expectError(try await call(dispatcher, ControlMethod.workspaceCreate,
                                   WorkspaceCreateParams(path: store.projects[0].url.path)),
                    ControlErrorCode.invalid, "The folder is already a workspace.")
        #expect(store.projects.count == before)
    }

    @Test func createNamesAFolderAddedThroughASymlinkAsAWorkspace() async throws {
        let (dispatcher, store) = try make()
        let link = makeFolder().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: store.projects[0].url)
        expectError(try await call(dispatcher, ControlMethod.workspaceCreate,
                                   WorkspaceCreateParams(path: link.path)),
                    ControlErrorCode.invalid, "The folder is already a workspace.")
    }

    // MARK: workspace.delete, rename, move, collapse, group

    @Test func deleteRemovesTheWorkspace() async throws {
        let (dispatcher, store) = try make()
        let id = store.projects[0].id
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceDelete, WorkspaceParams(workspace: id))))
        #expect(store.projects.map(\.name) == ["two"])
    }

    @Test func renameSetsAndResetsTheName() async throws {
        let (dispatcher, store) = try make()
        let id = store.projects[0].id
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceRename,
                                         WorkspaceRenameParams(workspace: id, name: " Alpha ")))) 
        #expect(store.projects[0].name == "Alpha")
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceRename,
                                         WorkspaceRenameParams(workspace: id, name: nil))))
        #expect(store.projects[0].name == "one")
    }

    @Test func renameRefusesABlankName() async throws {
        let (dispatcher, store) = try make()
        let id = store.projects[0].id
        for name in ["", "   \n"] {
            expectError(try await call(dispatcher, ControlMethod.workspaceRename,
                                       WorkspaceRenameParams(workspace: id, name: name)),
                        ControlErrorCode.invalid, emptyName)
        }
        #expect(store.projects[0].name == "one")
    }

    @Test func moveReordersAndMovingBeforeItselfChangesNothing() async throws {
        let (dispatcher, store) = try make()
        let one = store.projects[0].id, two = store.projects[1].id
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceMove,
                                         WorkspaceMoveParams(workspace: two, before: one))))
        #expect(store.projects.map(\.id) == [two, one])
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceMove,
                                         WorkspaceMoveParams(workspace: two, before: two))))
        #expect(store.projects.map(\.id) == [two, one])
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceMove,
                                         WorkspaceMoveParams(workspace: two, before: nil))))
        #expect(store.projects.map(\.id) == [one, two])
    }

    @Test func collapseSetsTheFlag() async throws {
        let (dispatcher, store) = try make()
        let id = store.projects[0].id
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceSetCollapsed,
                                         WorkspaceCollapsedParams(workspace: id, collapsed: true))))
        #expect(store.projects[0].collapsed)
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceSetCollapsed,
                                         WorkspaceCollapsedParams(workspace: id, collapsed: false))))
        #expect(!store.projects[0].collapsed)
    }

    @Test func setGroupFilesAndUnfilesAWorkspace() async throws {
        let (dispatcher, store) = try make()
        let group = store.createGroup(named: "G")
        let id = store.projects[0].id
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceSetGroup,
                                         WorkspaceGroupParams(workspace: id, group: group.id))))
        #expect(store.projects[0].groupId == group.id)
        #expect(succeeded(try await call(dispatcher, ControlMethod.workspaceSetGroup,
                                         WorkspaceGroupParams(workspace: id, group: nil))))
        #expect(store.projects[0].groupId == nil)
    }

    @Test func aWorkspaceMethodNamingNothingKnownIsNotFound() async throws {
        let (dispatcher, store) = try make()
        let known = store.projects[0].id, group = store.createGroup(named: "G").id
        let unknown = UUID()
        expectError(try await call(dispatcher, ControlMethod.workspaceDelete, WorkspaceParams(workspace: unknown)),
                    ControlErrorCode.notFound, noWorkspace)
        expectError(try await call(dispatcher, ControlMethod.workspaceRename,
                                   WorkspaceRenameParams(workspace: unknown, name: "x")),
                    ControlErrorCode.notFound, noWorkspace)
        expectError(try await call(dispatcher, ControlMethod.workspaceMove,
                                   WorkspaceMoveParams(workspace: unknown, before: nil)),
                    ControlErrorCode.notFound, noWorkspace)
        expectError(try await call(dispatcher, ControlMethod.workspaceMove,
                                   WorkspaceMoveParams(workspace: known, before: unknown)),
                    ControlErrorCode.notFound, noWorkspace)
        expectError(try await call(dispatcher, ControlMethod.workspaceSetCollapsed,
                                   WorkspaceCollapsedParams(workspace: unknown, collapsed: true)),
                    ControlErrorCode.notFound, noWorkspace)
        expectError(try await call(dispatcher, ControlMethod.workspaceSetGroup,
                                   WorkspaceGroupParams(workspace: unknown, group: group)),
                    ControlErrorCode.notFound, noWorkspace)
        expectError(try await call(dispatcher, ControlMethod.workspaceSetGroup,
                                   WorkspaceGroupParams(workspace: known, group: unknown)),
                    ControlErrorCode.notFound, noGroup)
        #expect(store.projects.count == 2)
    }

    // MARK: groups

    @Test func groupCreateAnswersTheNewGroup() async throws {
        let (dispatcher, store) = try make()
        let result = try await call(dispatcher, ControlMethod.groupCreate, GroupCreateParams(name: " Work "))
        let created = try value(GroupCreateResult.self, result)
        #expect(store.groups.map(\.id) == [created.group])
        #expect(store.groups[0].name == "Work")
    }

    @Test func groupCreateAndRenameRefuseABlankName() async throws {
        let (dispatcher, store) = try make()
        let group = store.createGroup(named: "G")
        expectError(try await call(dispatcher, ControlMethod.groupCreate, GroupCreateParams(name: "  ")),
                    ControlErrorCode.invalid, emptyName)
        expectError(try await call(dispatcher, ControlMethod.groupRename,
                                   GroupRenameParams(group: group.id, name: "")),
                    ControlErrorCode.invalid, emptyName)
        #expect(store.groups.map(\.name) == ["G"])
    }

    @Test func groupRenameMoveSelectAndDelete() async throws {
        let (dispatcher, store) = try make()
        let a = store.createGroup(named: "A"), b = store.createGroup(named: "B")
        #expect(succeeded(try await call(dispatcher, ControlMethod.groupRename,
                                         GroupRenameParams(group: a.id, name: "Alpha"))))
        #expect(store.groups.map(\.name) == ["Alpha", "B"])
        #expect(succeeded(try await call(dispatcher, ControlMethod.groupMove,
                                         GroupMoveParams(group: b.id, before: a.id))))
        #expect(store.groups.map(\.id) == [b.id, a.id])
        #expect(succeeded(try await call(dispatcher, ControlMethod.groupMove,
                                         GroupMoveParams(group: b.id, before: b.id))))
        #expect(store.groups.map(\.id) == [b.id, a.id])
        #expect(succeeded(try await call(dispatcher, ControlMethod.groupSelect, GroupSelectParams(group: a.id))))
        #expect(store.selectedGroupId == a.id)
        #expect(succeeded(try await call(dispatcher, ControlMethod.groupSelect, GroupSelectParams(group: nil))))
        #expect(store.selectedGroupId == nil)
        #expect(succeeded(try await call(dispatcher, ControlMethod.groupSelect, GroupSelectParams(group: b.id))))
        #expect(succeeded(try await call(dispatcher, ControlMethod.groupDelete, GroupParams(group: b.id))))
        #expect(store.groups.map(\.id) == [a.id])
        #expect(store.selectedGroupId == nil)
    }

    @Test func aGroupMethodNamingNoKnownGroupIsNotFound() async throws {
        let (dispatcher, store) = try make()
        let known = store.createGroup(named: "G").id
        let unknown = UUID()
        expectError(try await call(dispatcher, ControlMethod.groupRename,
                                   GroupRenameParams(group: unknown, name: "x")),
                    ControlErrorCode.notFound, noGroup)
        expectError(try await call(dispatcher, ControlMethod.groupDelete, GroupParams(group: unknown)),
                    ControlErrorCode.notFound, noGroup)
        expectError(try await call(dispatcher, ControlMethod.groupMove,
                                   GroupMoveParams(group: unknown, before: nil)),
                    ControlErrorCode.notFound, noGroup)
        expectError(try await call(dispatcher, ControlMethod.groupMove,
                                   GroupMoveParams(group: known, before: unknown)),
                    ControlErrorCode.notFound, noGroup)
        expectError(try await call(dispatcher, ControlMethod.groupSelect, GroupSelectParams(group: unknown)),
                    ControlErrorCode.notFound, noGroup)
        #expect(store.selectedGroupId == nil)
    }

    // MARK: fs.list

    @Test func fsListListsAFolderAndMarksAWorkspaceAddedThroughASymlink() async throws {
        let (dispatcher, store) = try make()
        let parent = makeFolder(named: "parent")
        let real = parent.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let other = parent.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        // The workspace is added through a link, the listing names the real folder.
        let link = makeFolder(named: "links").appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let added = try store.addProject(url: link)

        let listing = try value(DirectoryListing.self, try await call(
            dispatcher, ControlMethod.fsList, DirectoryListParams(path: parent.path)))
        #expect(listing.entries.map(\.name) == ["other", "real"])
        #expect(listing.entries.map(\.workspace) == [nil, added.id])
        #expect(listing.path == parent.standardizedFileURL.path)
    }

    @Test func fsListWithNoPathStartsAtHome() async throws {
        let home = makeFolder(named: "home")
        let (dispatcher, _) = try make(home: home.path)
        let listing = try value(DirectoryListing.self, try await call(
            dispatcher, ControlMethod.fsList, DirectoryListParams()))
        #expect(listing.path == home.standardizedFileURL.path)
    }

    @Test func fsListRefusesWhatIsNoFolder() async throws {
        let (dispatcher, _) = try make()
        let missing = makeFolder().appendingPathComponent("absent")
        expectError(try await call(dispatcher, ControlMethod.fsList, DirectoryListParams(path: missing.path)),
                    ControlErrorCode.invalid, "Not a folder.")
    }

    /// Records whether the file system was asked on the main thread.
    private final class ThreadRecordingFileManager: FileManager, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [Bool] = []
        var calls: [Bool] { lock.withLock { _calls } }

        override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
            lock.withLock { _calls.append(Thread.isMainThread) }
            return super.fileExists(atPath: path, isDirectory: isDirectory)
        }

        override func contentsOfDirectory(atPath path: String) throws -> [String] {
            lock.withLock { _calls.append(Thread.isMainThread) }
            return try super.contentsOfDirectory(atPath: path)
        }
    }

    @Test func fsListReadsTheFileSystemOffTheMainThread() async throws {
        let store = ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                                 service: FakeTerminalService(), gitProvider: FakeGitInfoProvider())
        let recorder = ThreadRecordingFileManager()
        let dispatcher = ControlDispatcher(store: store, listingFileManager: recorder)
        let parent = makeFolder(named: "parent")
        try FileManager.default.createDirectory(at: parent.appendingPathComponent("child"),
                                                withIntermediateDirectories: true)
        let listing = try value(DirectoryListing.self, try await call(
            dispatcher, ControlMethod.fsList, DirectoryListParams(path: parent.path)))
        #expect(listing.entries.map(\.name) == ["child"])
        #expect(recorder.calls.count >= 3)
        #expect(!recorder.calls.contains(true))
    }

    // MARK: params

    @Test func malformedParamsAreInvalid() async throws {
        let (dispatcher, _) = try make()
        for method in [ControlMethod.workspaceCreate, ControlMethod.workspaceDelete, ControlMethod.workspaceRename,
                       ControlMethod.workspaceMove, ControlMethod.workspaceSetCollapsed,
                       ControlMethod.workspaceSetGroup, ControlMethod.groupCreate, ControlMethod.groupRename,
                       ControlMethod.groupDelete, ControlMethod.groupMove] {
            let result = await dispatcher.handle(method: method, params: Data("{\"x\":1}".utf8))
            expectError(result, ControlErrorCode.invalid, "The parameters are missing or malformed.")
        }
    }
}
