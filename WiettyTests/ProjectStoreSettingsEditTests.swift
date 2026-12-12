import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The mutators the control channel calls: each saves before it keeps a change and
/// refuses, changing nothing, when the file cannot be written.
@MainActor
@Suite struct ProjectStoreSettingsEditTests {
    @MainActor private struct Rig {
        let defaults = UserDefaults(suiteName: "test.\(UUID().uuidString)")!
        let config: WiettyConfigFile
        let fixture: SettingsFixture
        var store: ProjectStore { fixture.store }

        init(config: WiettyConfigFile = .temporary()) {
            self.config = config
            fixture = SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService())
        }

        /// A second store on the same file: what a restart would read.
        func reopened() -> ProjectStore {
            SettingsFixture(defaults: defaults, config: config, service: FakeTerminalService()).store
        }
    }

    private static func unwritable() -> WiettyConfigFile {
        WiettyConfigFile(url: URL(fileURLWithPath: "/dev/null/wietty/config"))
    }

    // MARK: Settings

    @Test func scrollbackAloneIsKeptAndSaved() throws {
        let rig = Rig()
        try rig.store.applySettings(SettingsChange(scrollbackLines: 5000))
        #expect(rig.store.scrollbackLines == 5000)
        #expect(rig.reopened().scrollbackLines == 5000)
    }

    @Test func eachIntervalAloneMovesOnlyItself() throws {
        let rig = Rig()
        let start = rig.store.checkIntervals
        try rig.store.applySettings(SettingsChange(fast: 20))
        #expect(rig.store.checkIntervals == CheckIntervals(fast: 20, normal: start.normal, slow: start.slow))
        try rig.store.applySettings(SettingsChange(normal: 90))
        try rig.store.applySettings(SettingsChange(slow: 400))
        let expected = CheckIntervals(fast: 20, normal: 90, slow: 400)
        #expect(rig.store.checkIntervals == expected)
        #expect(rig.reopened().checkIntervals == expected)
    }

    @Test func notificationSourceAloneIsKeptAndSaved() throws {
        let rig = Rig()
        try rig.store.applySettings(SettingsChange(notificationSource: .programStatus))
        #expect(rig.store.notificationSource == .programStatus)
        #expect(rig.reopened().notificationSource == .programStatus)
    }

    @Test func remoteEnabledAloneIsKeptAndSaved() throws {
        let rig = Rig()
        try rig.store.applySettings(SettingsChange(remoteEnabled: true))
        #expect(rig.store.remoteEnabled)
        #expect(rig.reopened().remoteEnabled)
    }

    @Test func remotePortAloneIsKeptAndSaved() throws {
        let rig = Rig()
        try rig.store.applySettings(SettingsChange(remotePort: 9100))
        #expect(rig.store.remotePort == 9100)
        #expect(rig.reopened().remotePort == 9100)
    }

    @Test func mcpPortAloneIsKeptAndSaved() throws {
        let rig = Rig()
        try rig.store.applySettings(SettingsChange(mcpPort: 4100))
        #expect(rig.store.mcpPort == 4100)
        #expect(rig.reopened().mcpPort == 4100)
    }

    @Test func aValueOutOfRangeIsClampedAndSavedClamped() throws {
        let rig = Rig()
        try rig.store.applySettings(SettingsChange(scrollbackLines: -5, fast: 1, remotePort: 80))
        #expect(rig.store.scrollbackLines == TerminalScrollback.clamped(-5))
        #expect(rig.store.checkIntervals.fast == CheckIntervals(fast: 1, normal: 60, slow: 300).clamped().fast)
        #expect(rig.store.remotePort == ProjectStore.portRange.lowerBound)
        let again = rig.reopened()
        #expect(again.scrollbackLines == rig.store.scrollbackLines)
        #expect(again.checkIntervals.fast == rig.store.checkIntervals.fast)
        #expect(again.remotePort == ProjectStore.portRange.lowerBound)
    }

    @Test func severalFieldsInOneChangeAreAllKept() throws {
        let rig = Rig()
        try rig.store.applySettings(SettingsChange(
            scrollbackLines: 4000, fast: 25, slow: 500, notificationSource: .programStatus,
            remoteEnabled: true, remotePort: 9200, mcpPort: 4200))
        let again = rig.reopened()
        for store in [rig.store, again] {
            #expect(store.scrollbackLines == 4000)
            #expect(store.checkIntervals.fast == 25)
            #expect(store.checkIntervals.slow == 500)
            #expect(store.notificationSource == .programStatus)
            #expect(store.remoteEnabled)
            #expect(store.remotePort == 9200)
            #expect(store.mcpPort == 4200)
        }
    }

    @Test func anEmptyChangeWritesNothing() throws {
        let rig = Rig()
        try rig.store.applySettings(SettingsChange(remotePort: 9100))
        let bytes = try Data(contentsOf: rig.config.url)
        let stamp = try FileManager.default.attributesOfItem(atPath: rig.config.url.path)[.modificationDate] as? Date
        try rig.store.applySettings(SettingsChange())
        #expect(try Data(contentsOf: rig.config.url) == bytes)
        #expect(try FileManager.default.attributesOfItem(atPath: rig.config.url.path)[.modificationDate] as? Date == stamp)
    }

    @Test func aChangeToTheValuesItAlreadyHasWritesNothing() throws {
        let rig = Rig()
        try rig.store.applySettings(SettingsChange(remotePort: 9100))
        try FileManager.default.removeItem(at: rig.config.url)
        try rig.store.applySettings(SettingsChange(remotePort: 9100))
        #expect(!FileManager.default.fileExists(atPath: rig.config.url.path))
    }

    @Test func anUnwritableFileRefusesAndKeepsEverything() throws {
        let rig = Rig(config: Self.unwritable())
        let store = rig.store
        store.notices.raise("an earlier message")
        let errorBefore = store.notices.messages.last
        #expect(errorBefore == "an earlier message")
        let before = (store.scrollbackLines, store.checkIntervals, store.notificationSource,
                      store.remoteEnabled, store.remotePort, store.mcpPort)
        #expect(throws: SettingsEditError.writeFailed) {
            try store.applySettings(SettingsChange(
                scrollbackLines: 4000, fast: 25, notificationSource: .programStatus,
                remoteEnabled: true, remotePort: 9200, mcpPort: 4200))
        }
        #expect(store.scrollbackLines == before.0)
        #expect(store.checkIntervals == before.1)
        #expect(store.notificationSource == before.2)
        #expect(store.remoteEnabled == before.3)
        #expect(store.remotePort == before.4)
        #expect(store.mcpPort == before.5)
        #expect(store.notices.messages.last == errorBefore)
    }

    // MARK: Agents

    private func rigWithThree() throws -> (Rig, [UUID]) {
        let rig = Rig()
        rig.store.agents = []
        let ids = try ["A", "B", "C"].map {
            try rig.store.createAgent(name: $0, command: $0.lowercased(), defaultArguments: "")
        }
        return (rig, ids)
    }

    @Test func createAgentAppendsAndSaves() throws {
        let rig = Rig()
        rig.store.agents = []
        let id = try rig.store.createAgent(name: " Codex ", command: "codex", defaultArguments: "--x")
        #expect(rig.store.agents.map(\.id) == [id])
        #expect(rig.store.agents[0].name == " Codex ")
        let again = rig.reopened().agents
        #expect(again.map(\.command) == ["codex"])
        #expect(again.first?.defaultArguments == "--x")
    }

    @Test func createAgentRefusesAnEmptyNameBeforeAnEmptyCommand() {
        let rig = Rig()
        let before = rig.store.agents
        #expect(throws: SettingsEditError.emptyName) {
            try rig.store.createAgent(name: "  ", command: "", defaultArguments: "")
        }
        #expect(throws: SettingsEditError.emptyCommand) {
            try rig.store.createAgent(name: "X", command: " \n", defaultArguments: "")
        }
        #expect(rig.store.agents == before)
    }

    @Test func updateAgentAppliesOnlyTheFieldsGiven() throws {
        let (rig, ids) = try rigWithThree()
        try rig.store.updateAgent(id: ids[1], name: nil, command: "bb", defaultArguments: "-q")
        #expect(rig.store.agents[1].name == "B")
        #expect(rig.store.agents[1].command == "bb")
        #expect(rig.store.agents[1].defaultArguments == "-q")
        try rig.store.updateAgent(id: ids[1], name: nil, command: nil, defaultArguments: "")
        #expect(rig.reopened().agents[1].defaultArguments == "")
    }

    @Test func updateAgentRefusalsChangeNothing() throws {
        let (rig, ids) = try rigWithThree()
        let before = rig.store.agents
        #expect(throws: SettingsEditError.unknownAgent) {
            try rig.store.updateAgent(id: UUID(), name: "Z", command: nil, defaultArguments: nil)
        }
        #expect(throws: SettingsEditError.emptyName) {
            try rig.store.updateAgent(id: ids[0], name: " ", command: "z", defaultArguments: nil)
        }
        #expect(throws: SettingsEditError.emptyCommand) {
            try rig.store.updateAgent(id: ids[0], name: nil, command: "", defaultArguments: nil)
        }
        #expect(rig.store.agents == before)
    }

    @Test(arguments: [0, 1, 2])
    func moveAgentToEveryIndex(to: Int) throws {
        for from in 0..<3 {
            let (rig, ids) = try rigWithThree()
            try rig.store.moveAgent(id: ids[from], to: to)
            var expected = ids
            expected.insert(expected.remove(at: from), at: to)
            #expect(rig.store.agents.map(\.id) == expected)
            #expect(rig.reopened().agents.map(\.name) == rig.store.agents.map(\.name))
        }
    }

    @Test func moveAgentRefusals() throws {
        let (rig, ids) = try rigWithThree()
        #expect(throws: SettingsEditError.unknownAgent) { try rig.store.moveAgent(id: UUID(), to: 0) }
        #expect(throws: SettingsEditError.unknownAgent) { try rig.store.moveAgent(id: UUID(), to: 9) }
        #expect(throws: SettingsEditError.badPosition) { try rig.store.moveAgent(id: ids[0], to: 3) }
        #expect(throws: SettingsEditError.badPosition) { try rig.store.moveAgent(id: ids[0], to: -1) }
        #expect(rig.store.agents.map(\.id) == ids)
    }

    @Test func aMoveToTheSameIndexWritesNothing() throws {
        let (rig, ids) = try rigWithThree()
        try FileManager.default.removeItem(at: rig.config.url)
        try rig.store.moveAgent(id: ids[1], to: 1)
        #expect(!FileManager.default.fileExists(atPath: rig.config.url.path))
    }

    @Test func deleteAgentRemovesAndSaves() throws {
        let (rig, ids) = try rigWithThree()
        try rig.store.deleteAgent(id: ids[1])
        #expect(rig.store.agents.map(\.name) == ["A", "C"])
        #expect(rig.reopened().agents.map(\.name) == ["A", "C"])
        #expect(throws: SettingsEditError.unknownAgent) { try rig.store.deleteAgent(id: ids[1]) }
    }

    @Test func anUnwritableFileRefusesEachAgentMutator() throws {
        let rig = Rig(config: Self.unwritable())
        let store = rig.store
        store.agents = [AgentDefinition(name: "A", command: "a"), AgentDefinition(name: "B", command: "b")]
        let before = store.agents
        store.notices.raise("an earlier message")
        let errorBefore = store.notices.messages.last
        let ids = before.map(\.id)
        #expect(throws: SettingsEditError.writeFailed) {
            try store.createAgent(name: "N", command: "n", defaultArguments: "")
        }
        #expect(throws: SettingsEditError.writeFailed) {
            try store.updateAgent(id: ids[0], name: "Z", command: nil, defaultArguments: nil)
        }
        #expect(throws: SettingsEditError.writeFailed) { try store.moveAgent(id: ids[0], to: 1) }
        #expect(throws: SettingsEditError.writeFailed) { try store.deleteAgent(id: ids[0]) }
        #expect(store.agents == before)
        #expect(store.notices.messages.last == "an earlier message")
    }

    // MARK: Notices

    /// The list as it stands before a refused change, with a notice of its own open.
    private static func noticesWithOneOpen(_ store: ProjectStore) -> [ServerNotice] {
        store.notices.raise("an earlier notice")
        #expect(store.notices.messages.contains("an earlier notice"))
        return store.notices.notices
    }

    @Test func aRefusedApplySettingsLeavesTheNoticesAsTheyWere() throws {
        let rig = Rig(config: Self.unwritable())
        let store = rig.store
        let before = Self.noticesWithOneOpen(store)
        #expect(throws: SettingsEditError.writeFailed) {
            try store.applySettings(SettingsChange(scrollbackLines: 4000, remotePort: 9200))
        }
        #expect(store.notices.notices == before)
    }

    @Test func eachRefusedAgentMutatorLeavesTheNoticesAsTheyWere() throws {
        let rig = Rig(config: Self.unwritable())
        let store = rig.store
        store.agents = [AgentDefinition(name: "A", command: "a"), AgentDefinition(name: "B", command: "b")]
        let ids = store.agents.map(\.id)
        let before = Self.noticesWithOneOpen(store)
        #expect(throws: SettingsEditError.writeFailed) {
            try store.createAgent(name: "N", command: "n", defaultArguments: "")
        }
        #expect(store.notices.notices == before, "createAgent")
        #expect(throws: SettingsEditError.writeFailed) {
            try store.updateAgent(id: ids[0], name: "Z", command: nil, defaultArguments: nil)
        }
        #expect(store.notices.notices == before, "updateAgent")
        #expect(throws: SettingsEditError.writeFailed) { try store.moveAgent(id: ids[0], to: 1) }
        #expect(store.notices.notices == before, "moveAgent")
        #expect(throws: SettingsEditError.writeFailed) { try store.deleteAgent(id: ids[0]) }
        #expect(store.notices.notices == before, "deleteAgent")
    }
}
