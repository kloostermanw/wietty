import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// Groups are a machine-local list the store carries, like the agents: the set of
/// groups, which workspace belongs to which, and which group is active all persist to
/// `~/.config/wietty/config` and come back on the next launch.
@Suite @MainActor struct ProjectStoreGroupTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test.\(UUID().uuidString)")!
    }

    private func makeTempFolder(named name: String) -> URL {
        let base = TestScratch.root
            .appendingPathComponent(UUID().uuidString)
        let url = base.appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func store(_ defaults: UserDefaults) -> ProjectStore {
        ProjectStore(defaults: defaults, service: FakeTerminalService())
    }

    /// The active group is the store's, and `UIPreferences` forwards to it until the
    /// menu and the sidebar read the store, so these build the pair the app builds
    /// and go through the forwarder the app still uses.
    private func fixture(_ defaults: UserDefaults) -> SettingsFixture {
        SettingsFixture(defaults: defaults)
    }

    /// A fresh install has no groups and no active group: the sidebar shows every
    /// workspace until the user makes a group and picks it.
    @Test func aFreshStoreHasNoGroupsAndNoSelection() {
        let fixture = fixture(makeDefaults())
        #expect(fixture.store.groups.isEmpty)
        #expect(fixture.preferences.selectedGroupId == nil)
    }

    @Test func anAddedGroupSurvivesARelaunch() {
        let defaults = makeDefaults()
        let first = store(defaults)
        first.addGroup(WorkspaceGroup(name: "Work"))
        #expect(store(defaults).groups.map(\.name) == ["Work"])
    }

    /// Dragging a group to reorder the list is a real reorder that survives a relaunch.
    @Test func movingAGroupReordersAndPersists() {
        let defaults = makeDefaults()
        let first = store(defaults)
        first.addGroup(WorkspaceGroup(name: "Work"))
        first.addGroup(WorkspaceGroup(name: "Private"))
        first.addGroup(WorkspaceGroup(name: "Side"))
        // Work, Private, Side -> move Side (index 2) to the front.
        first.moveGroup(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(first.groups.map(\.name) == ["Side", "Work", "Private"])
        #expect(store(defaults).groups.map(\.name) == ["Side", "Work", "Private"])
    }

    @Test func updatingAGroupRenamesTheOneWithThatId() {
        let store = store(makeDefaults())
        store.addGroup(WorkspaceGroup(name: "Wrok"))
        var group = store.groups[0]
        group.name = "Work"
        store.updateGroup(group)
        #expect(store.groups.map(\.name) == ["Work"])
    }

    /// An update for a group deleted in the meantime adds nothing back: the Settings
    /// row is on screen while the list can change under it.
    @Test func updatingAnUnknownGroupChangesNothing() {
        let store = store(makeDefaults())
        store.updateGroup(WorkspaceGroup(name: "Ghost"))
        #expect(store.groups.isEmpty)
    }

    @Test func assigningAWorkspaceToAGroupSurvivesARelaunch() throws {
        let defaults = makeDefaults()
        let first = store(defaults)
        first.addGroup(WorkspaceGroup(name: "Work"))
        try first.addProject(url: makeTempFolder(named: "alpha"))
        let group = first.groups[0]
        first.assignGroup(first.projects[0], to: group.id)

        let second = store(defaults)
        #expect(second.projects.first?.groupId == group.id)
    }

    @Test func assigningToNilClearsAWorkspacesGroup() throws {
        let store = store(makeDefaults())
        store.addGroup(WorkspaceGroup(name: "Work"))
        try store.addProject(url: makeTempFolder(named: "alpha"))
        store.assignGroup(store.projects[0], to: store.groups[0].id)
        store.assignGroup(store.projects[0], to: nil)
        #expect(store.projects[0].groupId == nil)
    }

    /// Deleting a group unfiles every workspace that was in it rather than leaving a
    /// dangling id that no group answers to.
    @Test func removingAGroupClearsItsAssignments() throws {
        let store = store(makeDefaults())
        store.addGroup(WorkspaceGroup(name: "Work"))
        try store.addProject(url: makeTempFolder(named: "alpha"))
        let id = store.groups[0].id
        store.assignGroup(store.projects[0], to: id)
        store.removeGroup(id: id)
        #expect(store.groups.isEmpty)
        #expect(store.projects[0].groupId == nil)
    }

    /// A removed group is gone from a reloaded store, not just from memory: the list
    /// is written back with its trailing `group.N.*` lines dropped (the `groupPrefix`
    /// in `SettingsKeys.prefixes`), so a deleted group cannot resurface on relaunch.
    @Test func aRemovedGroupDoesNotSurviveARelaunch() {
        let defaults = makeDefaults()
        let first = store(defaults)
        first.addGroup(WorkspaceGroup(name: "Work"))
        first.addGroup(WorkspaceGroup(name: "Private"))
        first.removeGroup(id: first.groups[0].id)

        #expect(store(defaults).groups.map(\.name) == ["Private"])
    }

    /// Removing the active group puts the sidebar back to "All".
    @Test func removingTheActiveGroupClearsTheSelection() {
        let fixture = fixture(makeDefaults())
        fixture.store.addGroup(WorkspaceGroup(name: "Work"))
        let id = fixture.store.groups[0].id
        fixture.preferences.selectedGroupId = id
        fixture.store.removeGroup(id: id)
        #expect(fixture.preferences.selectedGroupId == nil)
    }

    @Test func theActiveGroupSurvivesARelaunch() {
        let defaults = makeDefaults()
        let first = fixture(defaults)
        first.store.addGroup(WorkspaceGroup(name: "Work"))
        let id = first.store.groups[0].id
        first.preferences.selectedGroupId = id
        #expect(fixture(defaults).preferences.selectedGroupId == id)
    }

    /// A stored selection that no group answers to (a hand-edited file, or a group
    /// removed by an older build) falls back to "All" rather than filtering every
    /// workspace away against a group that is gone.
    @Test func aSelectionForAMissingGroupFallsBackToAll() {
        let defaults = makeDefaults()
        let first = fixture(defaults)
        first.preferences.selectedGroupId = UUID()  // no group has this id
        #expect(fixture(defaults).preferences.selectedGroupId == nil)
    }
}

/// The group changes the control channel makes, addressed by id, and the active
/// group now that the store holds it.
@Suite @MainActor struct ProjectStoreGroupManagementTests {
    private func store(_ config: WiettyConfigFile = .temporary()) -> ProjectStore {
        ProjectStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
                     config: config, service: FakeTerminalService())
    }

    @Test func createGroupAppendsAndPersists() {
        let config = WiettyConfigFile.temporary()
        let store = store(config)
        let work = store.createGroup(named: "Work")
        let home = store.createGroup(named: "Home")
        #expect(store.groups == [work, home])
        #expect(self.store(config).groups == [work, home])
    }

    @Test func renameGroupRenamesTheOneWithThatId() {
        let store = store()
        let group = store.createGroup(named: "Wrok")
        #expect(store.renameGroup(id: group.id, to: "Work"))
        #expect(store.groups.map(\.name) == ["Work"])
        #expect(store.groups[0].id == group.id)
    }

    @Test func renameGroupWithAnUnknownIdIsFalse() {
        let store = store()
        #expect(!store.renameGroup(id: UUID(), to: "Ghost"))
        #expect(store.groups.isEmpty)
    }

    private func three(_ store: ProjectStore) -> [UUID] {
        ["a", "b", "c"].map { store.createGroup(named: $0).id }
    }

    @Test func moveGroupBeforeAnother() {
        let config = WiettyConfigFile.temporary()
        let store = store(config)
        let ids = three(store)
        #expect(store.moveGroup(id: ids[2], before: ids[0]))
        #expect(store.groups.map(\.id) == [ids[2], ids[0], ids[1]])
        #expect(self.store(config).groups.map(\.id) == [ids[2], ids[0], ids[1]])
    }

    @Test func moveGroupToTheEnd() {
        let store = store()
        let ids = three(store)
        #expect(store.moveGroup(id: ids[0], before: nil))
        #expect(store.groups.map(\.id) == [ids[1], ids[2], ids[0]])
    }

    @Test func moveGroupBeforeItselfChangesNothing() {
        let store = store()
        let ids = three(store)
        #expect(store.moveGroup(id: ids[1], before: ids[1]))
        #expect(store.groups.map(\.id) == ids)
    }

    @Test func moveGroupWithUnknownIdsIsFalse() {
        let store = store()
        let ids = three(store)
        #expect(!store.moveGroup(id: UUID(), before: ids[0]))
        #expect(!store.moveGroup(id: ids[0], before: UUID()))
        #expect(!store.moveGroup(id: UUID(), before: nil))
        #expect(store.groups.map(\.id) == ids)
    }

    // MARK: the active group

    @Test func removingTheSelectedGroupClearsTheSelection() {
        let store = store()
        let group = store.createGroup(named: "Work")
        store.selectedGroupId = group.id
        store.removeGroup(id: group.id)
        #expect(store.selectedGroupId == nil)
        // A group made later with the same id would not bring the selection back:
        // the stored value is cleared, not only resolved away.
        store.groups = [group]
        #expect(store.selectedGroupId == nil)
    }

    @Test func removingAnotherGroupKeepsTheSelection() {
        let store = store()
        let work = store.createGroup(named: "Work")
        let home = store.createGroup(named: "Home")
        store.selectedGroupId = work.id
        store.removeGroup(id: home.id)
        #expect(store.selectedGroupId == work.id)
    }

    @Test func theSelectionIsWrittenUnderSelectedGroupAndSurvivesAReload() throws {
        let config = WiettyConfigFile.temporary()
        let store = store(config)
        let group = store.createGroup(named: "Work")
        store.selectedGroupId = group.id
        #expect(try config.read()[SettingsKeys.selectedGroup] == group.id.uuidString)
        #expect(self.store(config).selectedGroupId == group.id)
        store.selectedGroupId = nil
        #expect(try config.read()[SettingsKeys.selectedGroup] == nil)
        #expect(self.store(config).selectedGroupId == nil)
    }

    /// A file the old code wrote, where `UIPreferences` put the line, loads the same
    /// selection into the store with no migration.
    @Test func anExistingConfigWithSelectedGroupLoadsIt() throws {
        let config = WiettyConfigFile.temporary()
        let id = UUID()
        try FileManager.default.createDirectory(at: config.url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try """
        group.0.id = \(id.uuidString)
        group.0.name = Work
        selected-group = \(id.uuidString)

        """.write(to: config.url, atomically: true, encoding: .utf8)
        #expect(store(config).selectedGroupId == id)
    }

    @Test func aStoredSelectionNamingNoGroupReadsNil() throws {
        let config = WiettyConfigFile.temporary()
        try FileManager.default.createDirectory(at: config.url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try """
        group.0.id = \(UUID().uuidString)
        group.0.name = Work
        selected-group = \(UUID().uuidString)

        """.write(to: config.url, atomically: true, encoding: .utf8)
        #expect(store(config).selectedGroupId == nil)
    }
}
