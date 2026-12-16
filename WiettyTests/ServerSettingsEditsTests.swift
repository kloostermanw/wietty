import Foundation
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The Settings page's server fields on the local section's store: what they draw
/// (`ServerSettingsContent`, `MCPServerStatus(_:)`), what a commit sends
/// (`ServerSettingsField`, `ServerSettingsEdits`), how a field's draft meets the state
/// (`SettingDraft`) and the Remote tab's URL (`RemoteAccessLink`).
///
/// The URL holds the remote access token. Every URL here is a throwaway one made by the
/// test, and each is compared through a Bool so that no failure prints it. Every
/// expectation on the link reads its value into a constant first: a failing
/// expectation on `link.asked` would print the whole object, its URL included.
@MainActor
@Suite struct ServerSettingsEditsTests {
    /// A connected local store with a `settings` part, and its section's requests.
    private func served(_ settings: ServerSettings = .sample) async -> (ServedStore, SectionRequests) {
        (await ServedStore.local(settings), SectionRequests())
    }

    /// A request's params as a JSON object, to compare with what a field must send.
    private func object(_ json: String) -> NSDictionary? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? NSDictionary
    }

    /// Sends `change` through `ServerSettingsEdits.send`, answers it with `{}`, and checks
    /// that it went as `settings.update` with exactly `expected` as its params.
    private func expectSent(_ change: SettingsUpdateParams, as expected: String,
                            sourceLocation: SourceLocation = #_sourceLocation) async {
        let (served, requests) = await served()
        async let outcome = ServerSettingsEdits.send(change, on: served.store, requests: requests)
        let request = await served.request(1, sourceLocation: sourceLocation)
        served.answer(request)
        #expect(await outcome, sourceLocation: sourceLocation)
        #expect(request?.method == ControlMethod.settingsUpdate, sourceLocation: sourceLocation)
        #expect(request.flatMap { object($0.params) } == object(expected), sourceLocation: sourceLocation)
        #expect(requests.message == nil, sourceLocation: sourceLocation)
        served.store.stop()
    }

    // MARK: What the fields draw

    @Test func noSettingsPartIsUnreachable() {
        #expect(ServerSettingsContent.resolve(nil, connected: true) == .unreachable)
    }

    @Test func aSettingsPartIsDrawn() {
        #expect(ServerSettingsContent.resolve(ServerSettings.sample,
            connected: true) == .settings(ServerSettings.sample))
        #expect(ServerSettingsContent.resolve(ServerSettings.sample,
            connected: true).shown == ServerSettings.sample)
    }

    @Test func aStoreThatIsNotConnectedIsUnreachableWhateverItHolds() {
        let settings = ServerSettings.sample
        #expect(ServerSettingsContent.resolve(settings, connected: false) == .unreachable)
        #expect(ServerSettingsContent.resolve(settings, connected: true) == .settings(settings))
        #expect(ServerSettingsContent.resolve(nil, connected: true) == .unreachable)
        #expect(!ServerSettingsContent.resolve(settings, connected: false).acceptsChanges)
        #expect(ServerSettingsContent.resolve(settings, connected: false).mcpStatus == .stopped)
    }

    /// A page made while not connected seeds its drafts with the defaults. The store
    /// reconnecting with the settings it kept is no change of `settings`, but it is one of
    /// what the page resolves to, and the drafts take the server's values.
    @Test func aReconnectWithTheKeptSettingsBringsThemToADraftMadeWhileNotConnected() {
        let held = ServerSettings.sample
        let before = ServerSettingsContent.resolve(held, connected: false)
        #expect(before.shown != held)
        var drafts = ServerFieldDrafts(before.shown)
        var source = SettingDraft(before.shown.notificationSource)
        let after = ServerSettingsContent.resolve(held, connected: true)
        #expect(before != after)
        drafts.arrive(after)
        if let arrived = after.arrived { source.arrive(arrived.notificationSource) }
        #expect(drafts == ServerFieldDrafts(held))
        #expect(source.value == held.notificationSource)
        // Not connected brings nothing.
        var kept = ServerFieldDrafts(held)
        kept.arrive(before)
        #expect(kept == ServerFieldDrafts(held))
    }

    /// One workspace with one running terminal, and one group, served on a local store.
    private func servedWithATerminal() async -> ServedStore {
        let served = await ServedStore.local()
        let terminal = TerminalRow(id: UUID(), session: "s", label: "zsh", kind: RowKind.terminal,
                                   running: true, exited: false, needsAttention: false)
        await served.send([Workspace(id: UUID(), name: "api", terminals: [terminal])])
        await served.send(groups: GroupList(groups: [GroupItem(id: UUID(), name: "Work")],
                                            selected: nil))
        return served
    }

    @Test func theStatusBarCountsNothingWhileNotConnected() async {
        let served = await servedWithATerminal()
        let store = served.store
        let nothing = RunningProcessCounts.make(workspaces: [], jobs: [])
        // Connected: the counts see the terminal.
        #expect(StatusBarContainer.counts(of: store) != nothing)
        served.drop()
        await controlUntil("the store dropping") { store.state != .connected }
        // State not connected, and the store still holds its workspaces.
        #expect(!store.workspaces.isEmpty)
        #expect(StatusBarContainer.counts(of: store) == nothing)
        store.stop()
    }

    @Test func theGroupMenuListsOnlyAllWhileNotConnected() async {
        let served = await servedWithATerminal()
        let store = served.store
        #expect(GroupCommand.items(of: store).count == 2)
        served.drop()
        await controlUntil("the store dropping") { store.state != .connected }
        #expect(store.groups != nil)
        #expect(GroupCommand.items(of: store).count == 1)
        store.stop()
    }

    /// While unreachable the disabled fields draw the server's defaults and the MCP
    /// status is stopped.
    @Test func anUnreachableServerDrawsTheDefaultsAndAStoppedMCP() {
        let shown = ServerSettingsContent.unreachable.shown
        #expect(shown.scrollbackLines == TerminalScrollback.defaultLines)
        #expect(shown.checkIntervals == CheckIntervalsValue(fast: CheckIntervals.default.fast,
                                                            normal: CheckIntervals.default.normal,
                                                            slow: CheckIntervals.default.slow))
        #expect(shown.notificationSource == NotificationSource.desktopNotifications.rawValue)
        #expect(shown.remote == RemoteAccessState(enabled: false, port: RemoteServer.defaultPort))
        #expect(shown.mcp.port == MCPServerHost.defaultPort)
        #expect(ServerSettingsContent.unreachable.mcpStatus == .stopped)
        #expect(ServerSettingsContent.resolve(ServerSettings.sample,
            connected: true).mcpStatus == .running(port: 7433))
    }

    @Test func everyKnownMCPStatusMaps() {
        #expect(MCPServerStatus(MCPState(port: 7433, status: MCPState.Status.stopped)) == .stopped)
        #expect(MCPServerStatus(MCPState(port: 7433, status: MCPState.Status.starting, statusPort: 7440))
                == .starting(port: 7440))
        #expect(MCPServerStatus(MCPState(port: 7433, status: MCPState.Status.running, statusPort: 7440))
                == .running(port: 7440))
        #expect(MCPServerStatus(MCPState(port: 7433, status: MCPState.Status.failed, statusPort: 7440,
                                         message: "Address already in use"))
                == .failed(port: 7440, message: "Address already in use"))
    }

    /// A status with no `status_port` speaks of the configured port.
    @Test func aStatusWithoutItsPortSpeaksOfTheConfiguredOne() {
        #expect(MCPServerStatus(MCPState(port: 7433, status: MCPState.Status.running)) == .running(port: 7433))
        #expect(MCPServerStatus(MCPState(port: 7433, status: MCPState.Status.failed))
                == .failed(port: 7433, message: ""))
    }

    @Test func anUnknownMCPStatusReadsAsStopped() {
        #expect(MCPServerStatus(MCPState(port: 7433, status: "paused", statusPort: 7433)) == .stopped)
    }

    // MARK: Each field sends its one key

    @Test func theScrollbackFieldSendsScrollbackLines() async {
        #expect(ServerSettingsField<Int>.scrollbackLines.read(ServerSettings.sample) == 10_000)
        await expectSent(ServerSettingsField<Int>.scrollbackLines.change(11_000), as: #"{"scrollback_lines":11000}"#)
    }

    @Test func theFastFieldSendsOnlyFast() async {
        #expect(ServerSettingsField<Int>.fastInterval.read(ServerSettings.sample) == 15)
        await expectSent(ServerSettingsField<Int>.fastInterval.change(20), as: #"{"check_intervals":{"fast":20}}"#)
    }

    @Test func theNormalFieldSendsOnlyNormal() async {
        #expect(ServerSettingsField<Int>.normalInterval.read(ServerSettings.sample) == 60)
        await expectSent(ServerSettingsField<Int>.normalInterval.change(65), as: #"{"check_intervals":{"normal":65}}"#)
    }

    @Test func theSlowFieldSendsOnlySlow() async {
        #expect(ServerSettingsField<Int>.slowInterval.read(ServerSettings.sample) == 300)
        await expectSent(ServerSettingsField<Int>.slowInterval.change(305), as: #"{"check_intervals":{"slow":305}}"#)
    }

    @Test func theNotificationSourceFieldSendsNotificationSource() async {
        #expect(ServerSettingsField<String>.notificationSource.read(ServerSettings.sample) == "osc-9-777")
        await expectSent(ServerSettingsField<String>.notificationSource.change("osc-7501"),
                         as: #"{"notification_source":"osc-7501"}"#)
    }

    @Test func theRemoteToggleSendsRemoteEnabled() async {
        #expect(ServerSettingsField<Bool>.remoteEnabled.read(ServerSettings.sample) == true)
        await expectSent(ServerSettingsField<Bool>.remoteEnabled.change(false), as: #"{"remote_enabled":false}"#)
    }

    @Test func theRemotePortFieldSendsRemotePort() async {
        #expect(ServerSettingsField<Int>.remotePort.read(ServerSettings.sample) == 7434)
        await expectSent(ServerSettingsField<Int>.remotePort.change(8000), as: #"{"remote_port":8000}"#)
    }

    @Test func theMCPPortFieldSendsMCPPort() async {
        #expect(ServerSettingsField<Int>.mcpPort.read(ServerSettings.sample) == 7433)
        await expectSent(ServerSettingsField<Int>.mcpPort.change(8001), as: #"{"mcp_port":8001}"#)
    }

    @Test func aRefusalAnswersFalseAndIsTheSectionsBanner() async {
        let (served, requests) = await served()
        async let outcome = ServerSettingsEdits.send(ServerSettingsField<Int>.mcpPort.change(8001),
                                                     on: served.store, requests: requests)
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.failed, message: "The settings could not be saved."))
        #expect(await outcome == false)
        #expect(requests.message == "The settings could not be saved.")
        served.store.stop()
    }

    @Test func restartMCPSendsItsMethod() async {
        let (served, requests) = await served()
        ServerSettingsEdits.restartMCP(on: served.store, requests: requests)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.settingsRestartMCP)
        served.store.stop()
    }

    // MARK: The draft rule

    @Test func aDraftThatWasNotEditedFollowsTheState() {
        var draft = SettingDraft(15)
        draft.arrive(20)
        #expect(draft.value == 20)
    }

    @Test func anEditedDraftIsKeptWhenStateArrives() {
        var draft = SettingDraft(15)
        let edited25 = draft.edit(25)
        #expect(edited25)
        draft.arrive(20)
        #expect(draft.value == 25)
        // Not edited since the last state it was shown: it follows again.
        draft.arrive(25)
        draft.arrive(30)
        #expect(draft.value == 30)
    }

    /// The server clamps out of range values and answers a success: the field shows what
    /// it kept, not what was typed.
    @Test func anAcceptedSendShowsTheStatesValue() {
        var draft = SettingDraft(7434)
        let edited99999 = draft.edit(99_999)
        #expect(edited99999)
        draft.arrive(65_535)
        draft.answered(true, sent: 99_999, state: 65_535)
        #expect(draft.value == 65_535)
    }

    @Test func aRefusedSendReturnsTheDraftToTheState() {
        var draft = SettingDraft(7434)
        let edited8000 = draft.edit(8000)
        #expect(edited8000)
        draft.answered(false, sent: 8000, state: 7434)
        #expect(draft.value == 7434)
    }

    /// Two quick clicks: the first one's answer does not undo the second.
    @Test func aDraftEditedAgainKeepsItsValueOverAnEarlierAnswer() {
        var draft = SettingDraft(15)
        let edited20 = draft.edit(20)
        #expect(edited20)
        let edited25 = draft.edit(25)
        #expect(edited25)
        draft.answered(true, sent: 20, state: 20)
        #expect(draft.value == 25)
    }

    @Test func anEditToTheValueShownIsNoEdit() {
        var draft = SettingDraft(15)
        let edited15 = draft.edit(15)
        #expect(!edited15)
    }

    // MARK: A field's binding

    /// The `@State` a field's draft lives in, as a test can hold it.
    private final class DraftBox<Value: Equatable> {
        var draft: SettingDraft<Value>
        init(_ value: Value) { draft = SettingDraft(value) }
        var binding: Binding<SettingDraft<Value>> {
            Binding(get: { self.draft }, set: { self.draft = $0 })
        }
    }

    @Test func aCommittedFieldSendsItsKeyAndShowsTheStateAfterward() async {
        let (served, requests) = await served()
        let box = DraftBox(ServerSettings.sample.scrollbackLines)
        let field = ServerSettingsEdits.field(.scrollbackLines, draft: box.binding,
                                              on: served.store, requests: requests)
        field.wrappedValue = 11_000
        #expect(box.draft.value == 11_000)
        let request = await served.request(1)
        #expect(request.flatMap { object($0.params) } == object(#"{"scrollback_lines":11000}"#))
        // As the server does: the part first, clamped, then the answer.
        var kept = ServerSettings.sample
        kept.scrollbackLines = 12_000
        await served.send(settings: kept)
        served.answer(request)
        await controlUntil("the draft showing the state") { box.draft.value == 12_000 }
        served.store.stop()
    }

    @Test func aRefusedFieldGoesBackToTheState() async {
        let (served, requests) = await served()
        let box = DraftBox(ServerSettings.sample.checkIntervals.fast)
        let field = ServerSettingsEdits.field(.fastInterval, draft: box.binding,
                                              on: served.store, requests: requests)
        field.wrappedValue = 20
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.failed, message: "The settings could not be saved."))
        await controlUntil("the draft going back") { box.draft.value == 15 }
        #expect(requests.message == "The settings could not be saved.")
        served.store.stop()
    }

    /// A commit of the value already shown sends nothing: the first request the store
    /// sends is the commit after it.
    @Test func aCommitOfTheShownValueSendsNothing() async {
        let (served, requests) = await served()
        let box = DraftBox(ServerSettings.sample.remote.port)
        let field = ServerSettingsEdits.field(.remotePort, draft: box.binding,
                                              on: served.store, requests: requests)
        field.wrappedValue = 7434
        field.wrappedValue = 8000
        let request = await served.request(1)
        #expect(request.flatMap { object($0.params) } == object(#"{"remote_port":8000}"#))
        served.answer(request)
        served.store.stop()
    }

    // MARK: The Remote tab's URL

    /// Throwaway URLs holding a token made here.
    private static let firstURL = "http://192.0.2.1:7434/?token=throwaway-first"
    private static let secondURL = "http://192.0.2.1:7434/?token=throwaway-second"

    private func answerJSON(_ url: String?) -> String {
        String(decoding: try! ControlJSON.encode(RemoteAccessResult(url: url)), as: UTF8.self)
    }

    @Test func theLinkIsAskedWhenRemoteAccessIsOn() async {
        let (served, requests) = await served()
        let link = RemoteAccessLink()
        let askedBefore = link.asked
        #expect(!askedBefore)
        async let done: Void = link.refresh(on: served.store, requests: requests, enabled: true, port: 7434)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.settingsRemoteAccess)
        served.answer(request, answerJSON(Self.firstURL))
        await done
        let isFirst = link.url == Self.firstURL
        #expect(isFirst)
        let asked = link.asked
        #expect(asked)
        served.store.stop()
    }

    @Test func theLinkIsNotAskedWhenRemoteAccessIsOffAndIsCleared() async {
        let (served, requests) = await served()
        let link = RemoteAccessLink()
        async let first: Void = link.refresh(on: served.store, requests: requests, enabled: true, port: 7434)
        served.answer(await served.request(1), answerJSON(Self.firstURL))
        await first
        await link.refresh(on: served.store, requests: requests, enabled: false, port: 7434)
        let cleared = link.url == nil
        #expect(cleared)
        let asked = link.asked
        #expect(!asked)
        #expect(served.requests.count == 1)
        served.store.stop()
    }

    /// A new ask (the port changed) clears the URL it replaces at once, so a URL for a
    /// port no longer served is never drawn while the answer is on its way. Of two answers
    /// that arrive out of order the newer is kept.
    @Test func aNewAskClearsTheOldURLAndTheNewerOfTwoAnswersIsKept() async {
        let (served, requests) = await served()
        let link = RemoteAccessLink()
        async let first: Void = link.refresh(on: served.store, requests: requests, enabled: true, port: 7434)
        served.answer(await served.request(1), answerJSON(Self.firstURL))
        await first
        let hadFirst = link.url == Self.firstURL
        #expect(hadFirst)

        let older = Task { await link.refresh(on: served.store, requests: requests, enabled: true, port: 8000) }
        let olderRequest = await served.request(2)
        let clearedOnAsk = link.url == nil
        #expect(clearedOnAsk)
        let asked = link.asked
        #expect(!asked)
        let newer = Task { await link.refresh(on: served.store, requests: requests, enabled: true, port: 8000) }
        let newerRequest = await served.request(3)
        served.answer(newerRequest, answerJSON(Self.secondURL))
        await newer.value
        served.answer(olderRequest, answerJSON(Self.firstURL))
        await older.value
        let isNewer = link.url == Self.secondURL
        #expect(isNewer)
        served.store.stop()
    }

    /// The tab shown again, with remote access still on at the same port: the URL drawn
    /// stays until the new answer replaces it, so the block does not blink, and the URL
    /// is still asked again.
    @Test func aRefreshForTheSameKeyKeepsTheURLUntilTheNewAnswer() async {
        let (served, requests) = await served()
        let link = RemoteAccessLink()
        async let first: Void = link.refresh(on: served.store, requests: requests, enabled: true, port: 7434)
        served.answer(await served.request(1), answerJSON(Self.firstURL))
        await first

        async let second: Void = link.refresh(on: served.store, requests: requests, enabled: true, port: 7434)
        let request = await served.request(2)
        let keptWhileAsking = link.url == Self.firstURL
        #expect(keptWhileAsking)
        let stillAsked = link.asked
        #expect(stillAsked)
        served.answer(request, answerJSON(Self.secondURL))
        await second
        let isSecond = link.url == Self.secondURL
        #expect(isSecond)
        served.store.stop()
    }

    @Test func aNullURLIsAskedWithNoAddress() async {
        let (served, requests) = await served()
        let link = RemoteAccessLink()
        async let done: Void = link.refresh(on: served.store, requests: requests, enabled: true, port: 7434)
        served.answer(await served.request(1), answerJSON(nil))
        await done
        let noURL = link.url == nil
        #expect(noURL)
        let asked = link.asked
        #expect(asked)
        served.store.stop()
    }

    /// A failed ask leaves the URL cleared and is the section's banner, in the store's or
    /// the server's words, which never hold the URL.
    @Test func aFailedAskIsTheSectionsBannerAndLeavesNoURL() async {
        let (served, requests) = await served()
        let link = RemoteAccessLink()
        async let first: Void = link.refresh(on: served.store, requests: requests, enabled: true, port: 7434)
        served.answer(await served.request(1), answerJSON(Self.firstURL))
        await first
        async let second: Void = link.refresh(on: served.store, requests: requests, enabled: true, port: 7434)
        served.fail(await served.request(2),
                    ControlError(code: ControlErrorCode.failed, message: "The address could not be read."))
        await second
        let cleared = link.url == nil
        #expect(cleared)
        let asked = link.asked
        #expect(!asked)
        #expect(requests.message == "The address could not be read.")
        served.store.stop()
    }

    /// The failure of an ask that a newer one replaced is not shown.
    @Test func aFailureOfAReplacedAskIsNotTheBanner() async {
        let (served, requests) = await served()
        let link = RemoteAccessLink()
        let older = Task { await link.refresh(on: served.store, requests: requests, enabled: true, port: 7434) }
        let olderRequest = await served.request(1)
        await link.refresh(on: served.store, requests: requests, enabled: false, port: 7434)
        served.fail(olderRequest, ControlError(code: ControlErrorCode.failed, message: "late"))
        await older.value
        #expect(requests.message == nil)
        served.store.stop()
    }

    // MARK: The Agents tab's requests

    /// Three agents, served as the `agents` part of a connected local store.
    private static let a = Agent(id: UUID(), name: "Claude", command: "claude", defaultArguments: "")
    private static let b = Agent(id: UUID(), name: "Codex", command: "codex", defaultArguments: "--model o3")
    private static let c = Agent(id: UUID(), name: "Aider", command: "aider", defaultArguments: "")

    private func servedAgents() async -> (ServedStore, SectionRequests) {
        let (served, requests) = await served()
        await served.send(agents: [Self.a, Self.b, Self.c])
        return (served, requests)
    }

    @Test func createAgentSendsItsMethodAndItsThreeFields() async {
        let (served, requests) = await served()
        async let outcome = ServerSettingsEdits.createAgent(name: "Codex", command: "codex",
                                                            defaultArguments: "--model o3",
                                                            on: served.store, requests: requests)
        let request = await served.request(1)
        served.answer(request, #"{"agent":"\#(UUID().uuidString)"}"#)
        #expect(await outcome)
        #expect(request?.method == ControlMethod.agentCreate)
        #expect(request.flatMap { object($0.params) }
                == object(#"{"name":"Codex","command":"codex","default_arguments":"--model o3"}"#))
        #expect(requests.message == nil)
        served.store.stop()
    }

    /// The add form stays filled on a refusal, which it learns from this false.
    @Test func aRefusedCreateAnswersFalseAndIsTheSectionsBanner() async {
        let (served, requests) = await served()
        async let outcome = ServerSettingsEdits.createAgent(name: " ", command: "codex", defaultArguments: "",
                                                            on: served.store, requests: requests)
        served.fail(await served.request(1), ControlError(code: ControlErrorCode.invalid, message: "The name is empty."))
        #expect(await outcome == false)
        #expect(requests.message == "The name is empty.")
        served.store.stop()
    }

    /// A Save sends what the row's three fields hold, each of them, so a field the
    /// person cleared is cleared on the server too.
    @Test func updateAgentSendsAllThreeFields() async {
        let (served, requests) = await servedAgents()
        let edited = Agent(id: Self.b.id, name: "Codex 2", command: "codex", defaultArguments: "")
        async let outcome = ServerSettingsEdits.updateAgent(edited, on: served.store, requests: requests)
        let request = await served.request(1)
        served.answer(request)
        #expect(await outcome)
        #expect(request?.method == ControlMethod.agentUpdate)
        #expect(request.flatMap { object($0.params) } == object(
            #"{"agent":"\#(Self.b.id.uuidString)","name":"Codex 2","command":"codex","default_arguments":""}"#))
        served.store.stop()
    }

    /// The row stays in edit mode on a refusal, which it learns from this false. (A
    /// `not-found` answers false too but is no banner: the state already shows the
    /// agent gone, as for every request of a section.)
    @Test func aRefusedUpdateAnswersFalseAndIsTheSectionsBanner() async {
        let (served, requests) = await servedAgents()
        async let outcome = ServerSettingsEdits.updateAgent(Self.b, on: served.store, requests: requests)
        served.fail(await served.request(1), ControlError(code: ControlErrorCode.invalid, message: "The command is empty."))
        #expect(await outcome == false)
        #expect(requests.message == "The command is empty.")
        served.store.stop()
    }

    /// Drops `agent` in the order `dropped` and answers the one `agent.move` it must
    /// send, with `to` the index after the move.
    private func expectMove(_ agent: Agent, dropped: [Agent], to: Int,
                            sourceLocation: SourceLocation = #_sourceLocation) async {
        let (served, requests) = await servedAgents()
        let finished = Finished()
        let move = Task { @MainActor in
            let outcome = await ServerSettingsEdits.moveAgent(agent.id, dropped: dropped.map(\.id),
                                                              on: served.store, requests: requests)
            finished.value = true
            return outcome
        }
        let request = await served.request(1, sourceLocation: sourceLocation)
        // The move answers only once the server has: the list keeps the drag's order
        // until then. The request is sent from a task the move starts, so a move that did
        // not wait for the answer would have finished by now.
        let waitsForTheAnswer = !finished.value
        #expect(waitsForTheAnswer, sourceLocation: sourceLocation)
        served.answer(request)
        #expect(await move.value, sourceLocation: sourceLocation)
        #expect(request?.method == ControlMethod.agentMove, sourceLocation: sourceLocation)
        #expect(request.flatMap { object($0.params) }
                == object(#"{"agent":"\#(agent.id.uuidString)","to":\#(to)}"#), sourceLocation: sourceLocation)
        #expect(served.requests.count == 1, sourceLocation: sourceLocation)
        served.store.stop()
    }

    /// Set by a move's task when the move has answered.
    @MainActor private final class Finished {
        var value = false
    }

    @Test func aDropAtTheStartMovesToZero() async {
        await expectMove(Self.c, dropped: [Self.c, Self.a, Self.b], to: 0)
    }

    @Test func aDropInTheMiddleMovesToOne() async {
        await expectMove(Self.a, dropped: [Self.b, Self.a, Self.c], to: 1)
    }

    /// The middle again, from below.
    @Test func aDropUpwardInTheMiddleMovesToOne() async {
        await expectMove(Self.c, dropped: [Self.a, Self.c, Self.b], to: 1)
    }

    @Test func aDropAtTheEndMovesToTheLastIndex() async {
        await expectMove(Self.a, dropped: [Self.b, Self.c, Self.a], to: 2)
    }

    /// A drag that ends where it started sends nothing: the next request the store sends
    /// is the delete that follows it.
    @Test func aDropBackInPlaceSendsNothing() async {
        let (served, requests) = await servedAgents()
        let moved = await ServerSettingsEdits.moveAgent(Self.b.id, dropped: [Self.a, Self.b, Self.c].map(\.id),
                                                        on: served.store, requests: requests)
        #expect(moved)
        ServerSettingsEdits.deleteAgent(Self.c.id, on: served.store, requests: requests)
        let first = await served.request(1)
        #expect(first?.method == ControlMethod.agentDelete)
        served.store.stop()
    }

    @Test func deleteAgentSendsItsMethodAndTheId() async {
        let (served, requests) = await servedAgents()
        ServerSettingsEdits.deleteAgent(Self.b.id, on: served.store, requests: requests)
        let request = await served.request(1)
        served.answer(request)
        #expect(request?.method == ControlMethod.agentDelete)
        #expect(request.flatMap { object($0.params) } == object(#"{"agent":"\#(Self.b.id.uuidString)"}"#))
        served.store.stop()
    }

    // MARK: What a disabled page draws

    /// The line on top of each tab, and whether the fields and Restart take input.
    @Test func theUnreachableLineIsOnTheTabsWithAServerField() {
        let unreachable = ServerSettingsContent.unreachable
        #expect(!unreachable.acceptsChanges)
        let withLine = SettingsTab.allCases.filter { unreachable.notice(on: $0) != nil }
        #expect(withLine == [.general, .notifications, .agents, .remote, .mcp])
        #expect(unreachable.notice(on: .agents) == "The local server is not reachable.")
        #expect(unreachable.notice(on: .mcp) == "The local server is not reachable.")

        let reachable = ServerSettingsContent.resolve(.sample, connected: true)
        #expect(reachable.acceptsChanges)
        #expect(SettingsTab.allCases.allSatisfy { reachable.notice(on: $0) == nil })
    }
}
