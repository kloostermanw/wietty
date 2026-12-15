import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The seven methods that change the server's settings and agent list, through `handle`.
/// Every token here is the throwaway one of a store on a defaults suite of its own, and
/// none is printed: a comparison that could fail on one is made into a Bool first.
@MainActor
@Suite struct ControlDispatcherSettingsTests {
    private final class Counter { var calls = 0 }

    @MainActor private struct Rig {
        let config: WiettyConfigFile
        let store: ProjectStore
        let dispatcher: ControlDispatcher
        let restarts = Counter()

        init(config: WiettyConfigFile = .temporary(), address: String? = "192.0.2.7") {
            self.config = config
            store = SettingsFixture(config: config).store
            dispatcher = ControlDispatcher(store: store, primaryAddress: { address })
            let counter = restarts
            dispatcher.onRestartMCP = { counter.calls += 1 }
        }

        func ask<T: Encodable>(_ method: String, _ params: T, local: Bool = true) async throws -> Result<Data, ControlError> {
            await dispatcher.handle(method: method, params: try ControlJSON.encode(params), local: local)
        }

        func askRaw(_ method: String, _ json: String, local: Bool = true) async -> Result<Data, ControlError> {
            await dispatcher.handle(method: method, params: Data(json.utf8), local: local)
        }

        /// What the file holds now.
        func fileBytes() -> Data? { try? Data(contentsOf: config.url) }
    }

    private static func unwritable() -> WiettyConfigFile {
        WiettyConfigFile(url: URL(fileURLWithPath: "/dev/null/wietty/config"))
    }

    private func isEmptyObject(_ result: Result<Data, ControlError>, sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
        if case let .success(data) = result { return data == ControlJSON.emptyObject }
        Issue.record("not an empty success: \(result)", sourceLocation: sourceLocation)
        return false
    }

    private func failure(_ result: Result<Data, ControlError>) -> ControlError? {
        if case let .failure(error) = result { return error }
        return nil
    }

    private func expectFailure(_ result: Result<Data, ControlError>, _ code: String, _ message: String,
                               sourceLocation: SourceLocation = #_sourceLocation) {
        let error = failure(result)
        #expect(error?.code == code, sourceLocation: sourceLocation)
        #expect(error?.message == message, sourceLocation: sourceLocation)
    }

    // MARK: settings.update

    @Test func eachFieldAloneIsKept() async throws {
        let rig = Rig()
        let start = rig.store.checkIntervals
        #expect(isEmptyObject(try await rig.ask(ControlMethod.settingsUpdate, SettingsUpdateParams(scrollbackLines: 5000))))
        #expect(rig.store.scrollbackLines == 5000)
        #expect(isEmptyObject(try await rig.ask(ControlMethod.settingsUpdate,
                                                SettingsUpdateParams(checkIntervals: CheckIntervalsChange(fast: 20)))))
        #expect(rig.store.checkIntervals == CheckIntervals(fast: 20, normal: start.normal, slow: start.slow))
        #expect(isEmptyObject(try await rig.ask(ControlMethod.settingsUpdate,
                                                SettingsUpdateParams(checkIntervals: CheckIntervalsChange(normal: 90)))))
        #expect(isEmptyObject(try await rig.ask(ControlMethod.settingsUpdate,
                                                SettingsUpdateParams(checkIntervals: CheckIntervalsChange(slow: 400)))))
        #expect(rig.store.checkIntervals == CheckIntervals(fast: 20, normal: 90, slow: 400))
        #expect(isEmptyObject(try await rig.ask(ControlMethod.settingsUpdate,
                                                SettingsUpdateParams(notificationSource: "osc-7501"))))
        #expect(rig.store.notificationSource == .programStatus)
        #expect(isEmptyObject(try await rig.ask(ControlMethod.settingsUpdate, SettingsUpdateParams(remoteEnabled: true))))
        #expect(rig.store.remoteEnabled)
        #expect(isEmptyObject(try await rig.ask(ControlMethod.settingsUpdate, SettingsUpdateParams(remotePort: 9100))))
        #expect(rig.store.remotePort == 9100)
        #expect(isEmptyObject(try await rig.ask(ControlMethod.settingsUpdate, SettingsUpdateParams(mcpPort: 4200))))
        #expect(rig.store.mcpPort == 4200)
    }

    @Test func severalFieldsTogetherAreKeptAndSaved() async throws {
        let rig = Rig()
        let result = try await rig.ask(ControlMethod.settingsUpdate, SettingsUpdateParams(
            scrollbackLines: 6000, checkIntervals: CheckIntervalsChange(fast: 15, slow: 500),
            notificationSource: "osc-7501", remoteEnabled: true, remotePort: 9300, mcpPort: 4300))
        #expect(isEmptyObject(result))
        #expect(rig.store.scrollbackLines == 6000)
        #expect(rig.store.checkIntervals.fast == 15)
        #expect(rig.store.checkIntervals.slow == 500)
        #expect(rig.store.notificationSource == .programStatus)
        #expect(rig.store.remoteEnabled)
        #expect(rig.store.remotePort == 9300)
        #expect(rig.store.mcpPort == 4300)
        #expect(rig.fileBytes() != nil)
    }

    @Test func aValueOutOfRangeIsClampedAndAnswered() async throws {
        let rig = Rig()
        #expect(isEmptyObject(try await rig.ask(ControlMethod.settingsUpdate,
                                                SettingsUpdateParams(scrollbackLines: -5, remotePort: 99_999_999))))
        #expect(rig.store.scrollbackLines >= 0)
        #expect(rig.store.remotePort <= 65_535)
    }

    @Test func anUnknownNotificationSourceChangesNothing() async throws {
        let rig = Rig()
        let portBefore = rig.store.mcpPort
        let fileBefore = rig.fileBytes()
        let sent = "zzz-unique-source"
        let result = try await rig.ask(ControlMethod.settingsUpdate,
                                       SettingsUpdateParams(notificationSource: sent, mcpPort: portBefore + 1))
        expectFailure(result, "invalid", "notification_source must be 'osc-9-777' or 'osc-7501'.")
        #expect(rig.store.mcpPort == portBefore)
        #expect(rig.fileBytes() == fileBefore)
        let repeated = failure(result)?.message.contains(sent)
        #expect(repeated == false)
    }

    @Test func anUnwritableFileAnswersFailedAndKeepsEverything() async throws {
        let rig = Rig(config: Self.unwritable())
        let before = rig.store.scrollbackLines
        let result = try await rig.ask(ControlMethod.settingsUpdate, SettingsUpdateParams(scrollbackLines: before + 100))
        expectFailure(result, "failed", "The settings could not be saved.")
        #expect(rig.store.scrollbackLines == before)
    }

    @Test func aFailedWriteLeavesTheStoresLastErrorAlone() async throws {
        let rig = Rig(config: Self.unwritable())
        rig.store.notices.raise("an earlier message")
        _ = try await rig.ask(ControlMethod.settingsUpdate, SettingsUpdateParams(mcpPort: 4999))
        #expect(rig.store.notices.messages.last == "an earlier message")
    }

    @Test func emptyParamsAnswerAnEmptyObject() async throws {
        let rig = Rig()
        #expect(isEmptyObject(await rig.askRaw(ControlMethod.settingsUpdate, "{}")))
    }

    @Test func malformedParamsAreInvalid() async {
        let rig = Rig()
        expectFailure(await rig.askRaw(ControlMethod.settingsUpdate, #"{"mcp_port":"x"}"#),
                      "invalid", "The parameters are missing or malformed.")
    }

    // MARK: settings.restart_mcp and settings.remote_access

    @Test func restartMCPCallsTheClosureOnceAndAnswersAnEmptyObject() async throws {
        let rig = Rig()
        #expect(isEmptyObject(await rig.askRaw(ControlMethod.settingsRestartMCP, "not even json")))
        #expect(rig.restarts.calls == 1)
    }

    @Test func remoteAccessAnswersTheURLOfTheInjectedAddress() async throws {
        let rig = Rig(address: "192.0.2.7")
        rig.store.remotePort = 4100
        let result = try await rig.ask(ControlMethod.settingsRemoteAccess, [String: String]())
        guard case let .success(data) = result else {
            Issue.record("no answer")
            return
        }
        let value = try ControlJSON.decode(RemoteAccessResult.self, from: data)
        // A Bool, so a failure prints no token.
        let matches = value.url == "http://192.0.2.7:4100/?token=\(rig.store.remoteToken.value)"
        #expect(matches)
    }

    @Test func remoteAccessWithNoAddressAnswersANullURL() async throws {
        let rig = Rig(address: nil)
        let result = await rig.askRaw(ControlMethod.settingsRemoteAccess, "{}")
        guard case let .success(data) = result else {
            Issue.record("no answer")
            return
        }
        // A Bool, so a failure prints no URL.
        let isNull = String(decoding: data, as: UTF8.self) == #"{"url":null}"#
        #expect(isNull)
    }

    // MARK: Agents

    @Test func createAnswersTheIdAndAddsTheAgent() async throws {
        let rig = Rig()
        let result = try await rig.ask(ControlMethod.agentCreate,
                                       AgentCreateParams(name: "Aider", command: "aider", defaultArguments: "--x"))
        guard case let .success(data) = result else {
            Issue.record("no answer")
            return
        }
        let created = try ControlJSON.decode(AgentCreateResult.self, from: data)
        let agent = try #require(rig.store.agents.first { $0.id == created.agent })
        #expect(agent.name == "Aider")
        #expect(agent.command == "aider")
        #expect(agent.defaultArguments == "--x")
    }

    @Test func updateMovesAndDeleteAreCarriedOut() async throws {
        let rig = Rig()
        let first = try rig.store.createAgent(name: "One", command: "one", defaultArguments: "")
        let second = try rig.store.createAgent(name: "Two", command: "two", defaultArguments: "-a")
        #expect(isEmptyObject(try await rig.ask(ControlMethod.agentUpdate,
                                                AgentUpdateParams(agent: first, name: "Uno", defaultArguments: "-b"))))
        let updated = try #require(rig.store.agents.first { $0.id == first })
        #expect(updated.name == "Uno")
        #expect(updated.command == "one")
        #expect(updated.defaultArguments == "-b")

        #expect(isEmptyObject(try await rig.ask(ControlMethod.agentMove, AgentMoveParams(agent: second, to: 0))))
        #expect(rig.store.agents.first?.id == second)

        #expect(isEmptyObject(try await rig.ask(ControlMethod.agentDelete, AgentParams(agent: first))))
        #expect(!rig.store.agents.contains { $0.id == first })
    }

    @Test func everyRefusalHasItsCodeAndMessage() async throws {
        let rig = Rig()
        let known = try rig.store.createAgent(name: "One", command: "one", defaultArguments: "")
        let none = UUID()
        expectFailure(try await rig.ask(ControlMethod.agentCreate, AgentCreateParams(name: "  ", command: "c", defaultArguments: "")),
                      "invalid", "The name is empty.")
        expectFailure(try await rig.ask(ControlMethod.agentCreate, AgentCreateParams(name: "n", command: " ", defaultArguments: "")),
                      "invalid", "The command is empty.")
        expectFailure(try await rig.ask(ControlMethod.agentUpdate, AgentUpdateParams(agent: none, name: "x")),
                      "not-found", "No agent has that id.")
        expectFailure(try await rig.ask(ControlMethod.agentUpdate, AgentUpdateParams(agent: known, name: " ")),
                      "invalid", "The name is empty.")
        expectFailure(try await rig.ask(ControlMethod.agentUpdate, AgentUpdateParams(agent: known, command: "")),
                      "invalid", "The command is empty.")
        expectFailure(try await rig.ask(ControlMethod.agentMove, AgentMoveParams(agent: none, to: 0)),
                      "not-found", "No agent has that id.")
        expectFailure(try await rig.ask(ControlMethod.agentMove, AgentMoveParams(agent: known, to: 99)),
                      "invalid", "The position is outside the list.")
        expectFailure(try await rig.ask(ControlMethod.agentDelete, AgentParams(agent: none)),
                      "not-found", "No agent has that id.")
        expectFailure(await rig.askRaw(ControlMethod.agentDelete, "{}"),
                      "invalid", "The parameters are missing or malformed.")
    }

    @Test func anUnwritableFileAnswersFailedForEachAgentMethod() async throws {
        let rig = Rig(config: Self.unwritable())
        let message = "The settings could not be saved."
        // The unwritable file refuses creating one, so the agent is put in the list directly.
        let agent = AgentDefinition(name: "One", command: "one")
        rig.store.agents = [agent, AgentDefinition(name: "Two", command: "two")]
        let known = try #require(rig.store.agents.first?.id)
        expectFailure(try await rig.ask(ControlMethod.agentCreate, AgentCreateParams(name: "n", command: "c", defaultArguments: "")),
                      "failed", message)
        expectFailure(try await rig.ask(ControlMethod.agentUpdate, AgentUpdateParams(agent: known, name: "z")),
                      "failed", message)
        expectFailure(try await rig.ask(ControlMethod.agentMove, AgentMoveParams(agent: known, to: 1)),
                      "failed", message)
        expectFailure(try await rig.ask(ControlMethod.agentDelete, AgentParams(agent: known)), "failed", message)
        #expect(rig.store.agents.count == 2)
        #expect(rig.store.agents.first?.id == known)
        #expect(rig.store.agents.first?.name == "One")
    }

    @Test func noMessageRepeatsWhatWasSent() async throws {
        let rig = Rig()
        let result = try await rig.ask(ControlMethod.agentCreate,
                                       AgentCreateParams(name: "   ", command: "zzz-unique", defaultArguments: ""))
        let repeated = failure(result)?.message.contains("zzz-unique")
        #expect(repeated == false)
        #expect(failure(result) != nil)
    }

    // MARK: The gate

    private static let validParams: [String: String] = [
        ControlMethod.settingsUpdate: #"{"mcp_port":4999}"#,
        ControlMethod.settingsRestartMCP: "{}",
        ControlMethod.settingsRemoteAccess: "{}",
        ControlMethod.agentCreate: #"{"name":"n","command":"c","default_arguments":""}"#,
        ControlMethod.agentUpdate: #"{"agent":"00000000-0000-0000-0000-000000000001","name":"n"}"#,
        ControlMethod.agentMove: #"{"agent":"00000000-0000-0000-0000-000000000001","to":0}"#,
        ControlMethod.agentDelete: #"{"agent":"00000000-0000-0000-0000-000000000001"}"#,
    ]

    /// The seven, `notice.dismiss`, `terminal.set_profile` and `server.stop`, which have tests of
    /// their own (`ControlDispatcherNoticeTests`, `ControlDispatcherProfileTests`,
    /// `ControlDispatcherServerStopTests`).
    @Test func localOnlyMethodsAreTen() {
        #expect(ControlDispatcher.localOnlyMethods
            == Set(Self.validParams.keys).union([ControlMethod.noticeDismiss, ControlMethod.terminalSetProfile,
                                                 ControlMethod.serverStop]))
        #expect(ControlDispatcher.localOnlyMethods.count == 10)
        #expect(ControlDispatcher.localOnlyMethods.contains(ControlMethod.serverStop))
    }

    @Test(arguments: ["settings.update", "settings.restart_mcp", "settings.remote_access",
                      "agent.create", "agent.update", "agent.move", "agent.delete"],
          ["valid", "malformed"])
    func aSessionThatIsNotLocalIsAnsweredAsForAMethodThatDoesNotExist(method: String, kind: String) async throws {
        let rig = Rig()
        let params = kind == "valid" ? try #require(Self.validParams[method]) : "this is not json"
        let fileBefore = rig.fileBytes()
        let settingsBefore = ControlStateEncoder.settings(from: rig.store)
        let agentsBefore = rig.store.agents

        let answer = await rig.askRaw(method, params, local: false)
        let expected = await rig.askRaw("no.such.method", params, local: false)

        #expect(failure(answer)?.code == "unknown-method")
        #expect(failure(answer) == failure(expected))
        #expect(rig.restarts.calls == 0)
        #expect(rig.fileBytes() == fileBefore)
        #expect(ControlStateEncoder.settings(from: rig.store) == settingsBefore)
        #expect(rig.store.agents == agentsBefore)
    }

    @Test func theDefaultIsASessionThatIsNotLocal() async {
        let rig = Rig()
        let answer = await rig.dispatcher.handle(method: ControlMethod.settingsRestartMCP, params: Data("{}".utf8))
        #expect(failure(answer)?.code == "unknown-method")
        #expect(rig.restarts.calls == 0)
    }

    // MARK: Where the token goes

    /// What a session wrote, as the text the wire would carry, and which of those messages hold the token.
    /// The bytes are searched and never printed: only Bools and counts reach an expectation.
    private struct Written {
        var texts: [String] = []
        var responseIds: [Int] = []
        var heldBy: [Int] { texts.indices.filter { texts[$0].contains(token) } }
        let token: String
    }

    private final class Recorder {
        var messages: [ControlMessage] = []
        var onWrite: (@MainActor () -> Void)?
    }

    /// Drives a session through hello and the seven methods (a refusal and a failed write among them
    /// when `exercise` says so), then `settings.remote_access`.
    private func drive(_ rig: Rig, local: Bool, writeFails: Bool) async throws -> (Written, remoteAccessId: Int) {
        let recorder = Recorder()
        let session = ControlSession(dispatcher: rig.dispatcher, source: ControlStateSource(store: rig.store), local: local,
                                     write: { recorder.messages.append($0); recorder.onWrite?() }, close: {})
        defer { session.end() }
        // A transport that is always ready: a written message is followed by `writable()`.
        recorder.onWrite = { Task { @MainActor in session.writable() } }
        await session.receive(.hello(protocolVersion: ControlProtocol.version))
        session.writable()
        var id = 0
        func request(_ method: String, _ json: String) async {
            id += 1
            await session.receive(.request(id: id, method: method, params: Data(json.utf8)))
        }
        let agent = "00000000-0000-0000-0000-000000000001"
        await request(ControlMethod.settingsUpdate, #"{"mcp_port":4999}"#)
        await request(ControlMethod.settingsUpdate, #"{"notification_source":"nope"}"#)
        await request(ControlMethod.settingsRestartMCP, "{}")
        await request(ControlMethod.agentCreate, #"{"name":"n","command":"c","default_arguments":""}"#)
        await request(ControlMethod.agentUpdate, #"{"agent":"\#(agent)","name":"n"}"#)
        await request(ControlMethod.agentMove, #"{"agent":"\#(agent)","to":0}"#)
        await request(ControlMethod.agentDelete, #"{"agent":"\#(agent)"}"#)
        await request(ControlMethod.settingsRemoteAccess, "{}")
        let remoteAccessId = id

        var written = Written(token: rig.store.remoteToken.value)
        for message in recorder.messages {
            written.texts.append(ControlCodec.text(for: message))
            if case let .response(responseId, _) = message { written.responseIds.append(responseId) } else { written.responseIds.append(-1) }
        }
        return (written, remoteAccessId)
    }

    @Test func theTokenIsInTheRemoteAccessResponseOfALocalSessionAndNowhereElse() async throws {
        for writeFails in [false, true] {
            let rig = Rig(config: writeFails ? Self.unwritable() : .temporary())
            let (written, remoteAccessId) = try await drive(rig, local: true, writeFails: writeFails)
            let held = written.heldBy
            let heldCount = held.count
            #expect(heldCount == 1)
            let heldOnlyByRemoteAccess = held.allSatisfy { written.responseIds[$0] == remoteAccessId }
            #expect(heldOnlyByRemoteAccess)
            // The failed write and the refusals were really among what was written.
            let responses = written.responseIds.filter { $0 >= 0 }.count
            #expect(responses == remoteAccessId)
        }
    }

    @Test func theTokenIsInNothingANonLocalSessionWrote() async throws {
        let rig = Rig()
        let (written, _) = try await drive(rig, local: false, writeFails: false)
        let heldCount = written.heldBy.count
        #expect(heldCount == 0)
        let responses = written.responseIds.filter { $0 >= 0 }.count
        #expect(responses == 8)
    }
}
