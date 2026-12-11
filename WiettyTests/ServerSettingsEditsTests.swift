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
        #expect(ServerSettingsContent.resolve(nil) == .unreachable)
    }

    @Test func aSettingsPartIsDrawn() {
        #expect(ServerSettingsContent.resolve(ServerSettings.sample) == .settings(ServerSettings.sample))
        #expect(ServerSettingsContent.resolve(ServerSettings.sample).shown == ServerSettings.sample)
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
        #expect(ServerSettingsContent.resolve(ServerSettings.sample).mcpStatus == .running(port: 7433))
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
        async let done: Void = link.refresh(on: served.store, requests: requests, enabled: true)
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
        async let first: Void = link.refresh(on: served.store, requests: requests, enabled: true)
        served.answer(await served.request(1), answerJSON(Self.firstURL))
        await first
        await link.refresh(on: served.store, requests: requests, enabled: false)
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
        async let first: Void = link.refresh(on: served.store, requests: requests, enabled: true)
        served.answer(await served.request(1), answerJSON(Self.firstURL))
        await first
        let hadFirst = link.url == Self.firstURL
        #expect(hadFirst)

        let older = Task { await link.refresh(on: served.store, requests: requests, enabled: true) }
        let olderRequest = await served.request(2)
        let clearedOnAsk = link.url == nil
        #expect(clearedOnAsk)
        let asked = link.asked
        #expect(!asked)
        let newer = Task { await link.refresh(on: served.store, requests: requests, enabled: true) }
        let newerRequest = await served.request(3)
        served.answer(newerRequest, answerJSON(Self.secondURL))
        await newer.value
        served.answer(olderRequest, answerJSON(Self.firstURL))
        await older.value
        let isNewer = link.url == Self.secondURL
        #expect(isNewer)
        served.store.stop()
    }

    @Test func aNullURLIsAskedWithNoAddress() async {
        let (served, requests) = await served()
        let link = RemoteAccessLink()
        async let done: Void = link.refresh(on: served.store, requests: requests, enabled: true)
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
        async let first: Void = link.refresh(on: served.store, requests: requests, enabled: true)
        served.answer(await served.request(1), answerJSON(Self.firstURL))
        await first
        async let second: Void = link.refresh(on: served.store, requests: requests, enabled: true)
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
        let older = Task { await link.refresh(on: served.store, requests: requests, enabled: true) }
        let olderRequest = await served.request(1)
        await link.refresh(on: served.store, requests: requests, enabled: false)
        served.fail(olderRequest, ControlError(code: ControlErrorCode.failed, message: "late"))
        await older.value
        #expect(requests.message == nil)
        served.store.stop()
    }

    // MARK: What a disabled page draws

    /// The line on top of each tab, and whether the fields and Restart take input.
    @Test func theUnreachableLineIsOnTheTabsWithAServerField() {
        let unreachable = ServerSettingsContent.unreachable
        #expect(!unreachable.acceptsChanges)
        let withLine = SettingsTab.allCases.filter { unreachable.notice(on: $0) != nil }
        #expect(withLine == [.general, .notifications, .remote, .mcp])
        #expect(unreachable.notice(on: .mcp) == "The local server is not reachable.")

        let reachable = ServerSettingsContent.resolve(.sample)
        #expect(reachable.acceptsChanges)
        #expect(SettingsTab.allCases.allSatisfy { reachable.notice(on: $0) == nil })
    }
}
