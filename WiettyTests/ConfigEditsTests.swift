import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// Which kind of section a case runs for. The page sends the same requests for both,
/// which is the point: the Edit page of another Mac's workspace is this Mac's page.
enum EditedSection: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case local, connection

    var testDescription: String { rawValue }
}

/// The Edit workspace page's requests on its section's store (`ConfigEdits`), each case
/// run for a section of this Mac and for one of another Mac.
@MainActor
@Suite struct ConfigEditsTests {
    private let workspace = UUID()
    private let row = UUID()
    private let connection = RemoteConnection(id: UUID(), name: "Studio", host: "127.0.0.1",
                                              port: 9, token: "throwaway")

    private func section(_ kind: EditedSection,
                         reports: @escaping @MainActor () -> Bool = { true })
        async -> (ServedStore, SectionRequests, ConfigEdits) {
        let served = ServedStore(connection: kind == .connection ? connection : nil)
        await served.connect([Workspace(id: workspace, name: "demo", terminals: [])])
        await served.send(config: [WorkspaceConfigState(workspace: workspace, sync: true)])
        let requests = SectionRequests()
        let edits = ConfigEdits.make(store: served.store, requests: requests, workspace: workspace,
                                     reports: reports)
        return (served, requests, edits)
    }

    private func params<Params: Decodable>(_ type: Params.Type, of request: SentRequest?) -> Params? {
        guard let request else { return nil }
        return try? ControlJSON.decode(Params.self, from: Data(request.params.utf8))
    }

    // MARK: every member sends its method

    @Test(arguments: EditedSection.allCases)
    func setItemSendsItsMethodAndAnswersTrueOnSuccess(_ kind: EditedSection) async {
        let (served, requests, edits) = await section(kind)
        let value = ProcessValue(command: "npm run dev", kind: "daemon", env: ["A": "b"])
        async let outcome = edits.setItem("web", "old", .process(value))
        let request = await served.request(1)
        served.answer(request)
        #expect(await outcome)
        #expect(request?.method == ControlMethod.configItemSet)
        #expect(params(ConfigItemSetParams.self, of: request)
                == ConfigItemSetParams(workspace: workspace, name: "web", originalName: "old",
                                       value: .process(value)))
        #expect(requests.message == nil)
        served.store.stop()
    }

    /// An add is a set that replaces nothing: no `original_name` on the wire.
    @Test(arguments: EditedSection.allCases)
    func anAddedItemSendsNoOriginalName(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        async let outcome = edits.setItem("unit", nil, .test(TestValue(command: "phpunit")))
        let request = await served.request(1)
        served.answer(request)
        _ = await outcome
        #expect(params(ConfigItemSetParams.self, of: request)?.originalName == nil)
        #expect(request?.params.contains("original_name") == false)
        #expect(params(ConfigItemSetParams.self, of: request)?.value == .test(TestValue(command: "phpunit")))
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func removeItemSendsItsMethodWithTheJob(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        edits.removeItem(.check, "composer")
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.configItemRemove)
        #expect(params(JobRef.self, of: request) == JobRef(workspace: workspace, kind: .check, name: "composer"))
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func addRowSendsItsMethodWithWhatWasTyped(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        async let outcome = edits.addRow(.agent, "planner", "codex", "[p]", true)
        let request = await served.request(1)
        served.answer(request)
        #expect(await outcome)
        #expect(request?.method == ControlMethod.configRowAdd)
        #expect(params(ConfigRowAddParams.self, of: request)
                == ConfigRowAddParams(workspace: workspace, kind: .agent, slot: "planner", type: "codex",
                                      prefix: "[p]", fixedNaming: true))
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func updateRowSendsItsMethodWithWhatWasTyped(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        async let outcome = edits.updateRow(row, "planner", "claude", "[p]", false)
        let request = await served.request(1)
        served.answer(request)
        #expect(await outcome)
        #expect(request?.method == ControlMethod.configRowUpdate)
        #expect(params(ConfigRowUpdateParams.self, of: request)
                == ConfigRowUpdateParams(workspace: workspace, row: row, slot: "planner", type: "claude",
                                         prefix: "[p]", fixedNaming: false))
        served.store.stop()
    }

    /// A field that is not sent keeps its value on the server, so a cleared prefix has to
    /// reach the wire as an empty string, and a field the page does not send stays out.
    @Test(arguments: EditedSection.allCases)
    func aClearedPrefixReachesTheWireAsAClear(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        async let outcome = edits.updateRow(row, "planner", "claude", "", false)
        let request = await served.request(1)
        served.answer(request)
        _ = await outcome
        #expect(request?.params.contains(#""prefix":"""#) == true)
        #expect(params(ConfigRowUpdateParams.self, of: request)?.prefix == "")
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func aTerminalRowsUpdateSendsOnlyItsSlot(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        async let outcome = edits.updateRow(row, "logs", nil, nil, nil)
        let request = await served.request(1)
        served.answer(request)
        _ = await outcome
        #expect(params(ConfigRowUpdateParams.self, of: request)
                == ConfigRowUpdateParams(workspace: workspace, row: row, slot: "logs"))
        #expect(request?.params.contains("prefix") == false)
        #expect(request?.params.contains("fixed_naming") == false)
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func removeRowSendsItsMethodWithTheRow(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        edits.removeRow(row)
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.configRowRemove)
        #expect(params(ConfigRowParams.self, of: request) == ConfigRowParams(workspace: workspace, row: row))
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func moveRowSendsItsMethodWithTheIndexAfterTheMove(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        async let outcome = edits.moveRow(row, 2)
        let request = await served.request(1)
        served.answer(request)
        #expect(await outcome)
        #expect(request?.method == ControlMethod.configRowMove)
        #expect(params(ConfigRowMoveParams.self, of: request)
                == ConfigRowMoveParams(workspace: workspace, row: row, to: 2))
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func setShellInitSendsItsMethodWithTheLines(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        async let outcome = edits.setShellInit(["source .env", "nvm use 20"])
        let request = await served.request(1)
        served.answer(request)
        #expect(await outcome)
        #expect(request?.method == ControlMethod.configSetShellInit)
        #expect(params(ConfigShellInitParams.self, of: request)
                == ConfigShellInitParams(workspace: workspace, lines: ["source .env", "nvm use 20"]))
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func enableSyncSendsItsMethodWithTheWorkspace(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        edits.enableSync()
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.configEnableSync)
        #expect(params(WorkspaceParams.self, of: request)?.workspace == workspace)
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func approveSendsExactlyTheLinesItIsHanded(_ kind: EditedSection) async {
        let (served, _, edits) = await section(kind)
        edits.approve(["npm run dev", "phpstan analyse"])
        let request = await served.request(1)
        #expect(request?.method == ControlMethod.configApprove)
        #expect(params(ConfigApproveParams.self, of: request)
                == ConfigApproveParams(workspace: workspace, commands: ["npm run dev", "phpstan analyse"]))
        #expect(served.requests.count == 1)
        served.store.stop()
    }

    // MARK: what a refusal leaves

    @Test(arguments: EditedSection.allCases)
    func anInvalidEditAnswersFalseWithTheServersWords(_ kind: EditedSection) async {
        let (served, requests, edits) = await section(kind)
        async let outcome = edits.addRow(.terminal, "logs", nil, nil, nil)
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.invalid, message: "That slot is already in use."))
        #expect(await !outcome)
        #expect(requests.message == "That slot is already in use.")
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func aFailedWriteAnswersFalseWithTheServersWords(_ kind: EditedSection) async {
        let (served, requests, edits) = await section(kind)
        async let outcome = edits.setShellInit(["x"])
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.failed, message: "Permission denied."))
        #expect(await !outcome)
        #expect(requests.message == "Permission denied.")
        served.store.stop()
    }

    @Test(arguments: EditedSection.allCases)
    func aNotFoundAnswersFalseAndLeavesNoMessage(_ kind: EditedSection) async {
        let (served, requests, edits) = await section(kind)
        async let outcome = edits.updateRow(row, "x", nil, nil, nil)
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.notFound, message: "No such row."))
        #expect(await !outcome)
        #expect(requests.message == nil)
        served.store.stop()
    }

    /// A started request's `not-found` says nothing either: a request of the test's own
    /// after it, through the same requests, shows its message once the first was read.
    @Test(arguments: EditedSection.allCases)
    func aStartedRequestsNotFoundLeavesNoMessage(_ kind: EditedSection) async {
        let (served, requests, edits) = await section(kind)
        edits.removeRow(row)
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.notFound, message: "No such row."))
        async let second = edits.moveRow(row, 0)
        served.fail(await served.request(2),
                    ControlError(code: ControlErrorCode.invalid, message: "second"))
        #expect(await !second)
        #expect(requests.message == "second")
        served.store.stop()
    }

    /// A request made on a store that was replaced since (an edited connection) is not
    /// the section's to show.
    @Test(arguments: EditedSection.allCases)
    func aRefusalOnAReplacedStoreLeavesNoMessage(_ kind: EditedSection) async {
        final class Asked { var count = 0 }
        let asked = Asked()
        let (served, requests, edits) = await section(kind, reports: { asked.count += 1; return false })
        async let outcome = edits.setItem("web", nil, .check(CheckValue(command: "x")))
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.invalid, message: "That name is already in use."))
        #expect(await !outcome)
        #expect(asked.count == 1)
        #expect(requests.message == nil)
        served.store.stop()
    }
}

/// What the page draws, from its section's state.
@Suite struct WorkspaceSettingsContentTests {
    private let id = UUID()
    private let row = UUID()

    private var workspace: Workspace {
        Workspace(id: id, name: "demo", terminals: [
            TerminalRow(id: row, session: "sess", label: "Claude 1", kind: RowKind.claude,
                        running: true, exited: false, needsAttention: false),
        ])
    }

    @Test func noWorkspaceIsRemoved() {
        #expect(WorkspaceSettingsContent.resolve(workspace: nil, entry: WorkspaceConfigState(workspace: id, sync: true))
                == .removed)
    }

    /// A missing entry is unknown (a section with no `config` part, or one that has not
    /// sent the workspace's entry), never sync off.
    @Test func noEntryIsRemovedAndNotSyncOff() {
        #expect(WorkspaceSettingsContent.resolve(workspace: workspace, entry: nil) == .removed)
    }

    @Test func pendingLinesArePending() {
        let entry = WorkspaceConfigState(workspace: id, sync: true, pending: ["npm run dev"])
        #expect(WorkspaceSettingsContent.resolve(workspace: workspace, entry: entry) == .pending(["npm run dev"]))
    }

    @Test func anErrorIsUnreadable() {
        let entry = WorkspaceConfigState(workspace: id, sync: true, error: "bad json at line 3")
        #expect(WorkspaceSettingsContent.resolve(workspace: workspace, entry: entry)
                == .unreadable("bad json at line 3"))
    }

    @Test func syncOffIsSyncOff() {
        let entry = WorkspaceConfigState(workspace: id, sync: false)
        #expect(WorkspaceSettingsContent.resolve(workspace: workspace, entry: entry) == .syncOff)
    }

    @Test func syncOnIsTheEditorsWithTheWorkspacesRows() {
        let entry = WorkspaceConfigState(workspace: id, sync: true, shellInit: ["source .env"])
        #expect(WorkspaceSettingsContent.resolve(workspace: workspace, entry: entry)
                == .editors(entry, rows: workspace.terminals))
    }

    @Test func pendingWinsOverAnErrorAndAnErrorOverSyncOff() {
        let both = WorkspaceConfigState(workspace: id, sync: false, pending: ["a"], error: "broken")
        #expect(WorkspaceSettingsContent.resolve(workspace: workspace, entry: both) == .pending(["a"]))
        let errorAndOff = WorkspaceConfigState(workspace: id, sync: false, error: "broken")
        #expect(WorkspaceSettingsContent.resolve(workspace: workspace, entry: errorAndOff) == .unreadable("broken"))
    }
}

/// A draft against what arrives, and the index a drag sends.
@Suite struct ConfigDraftTests {
    @Test func aCleanDraftFollowsWhatArrives() {
        #expect(ConfigDraft.next(draft: ["a"], shown: ["a"], arrived: ["b"]) == ["b"])
    }

    @Test func anEditedDraftIsKept() {
        #expect(ConfigDraft.next(draft: ["mine"], shown: ["a"], arrived: ["b"]) == ["mine"])
    }

    // MARK: the one move a drag sends on drop

    private let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()

    @Test func aDragDownSendsTheIndexItWasDroppedAt() {
        #expect(ConfigDraft.drop(a, dropped: [b, c, a, d], state: [a, b, c, d]) == 2)
    }

    @Test func aDragUpSendsTheIndexItWasDroppedAt() {
        #expect(ConfigDraft.drop(c, dropped: [c, a, b, d], state: [a, b, c, d]) == 0)
        #expect(ConfigDraft.drop(d, dropped: [a, d, b, c], state: [a, b, c, d]) == 1)
    }

    /// Over B and C and back to where it started: nothing is sent.
    @Test func aDragOverAndBackSendsNothing() {
        #expect(ConfigDraft.drop(a, dropped: [a, b, c, d], state: [a, b, c, d]) == nil)
        #expect(ConfigDraft.drop(c, dropped: [a, b, c, d], state: [a, b, c, d]) == nil)
    }

    /// A state that arrives mid drag: the row goes right behind the row it was dropped
    /// behind, as the state now has the rows, so a row another client added or removed
    /// meanwhile does not shift the drop.
    @Test func aStateThatArrivesMidDragKeepsTheRowBehindTheRowItWasDroppedBehind() {
        // E was added at the front meanwhile: A dropped behind C lands behind C.
        #expect(ConfigDraft.drop(a, dropped: [b, c, a, d], state: [e, a, b, c, d]) == 3)
        // C was removed meanwhile: A dropped behind C lands behind B, the row before C.
        #expect(ConfigDraft.drop(a, dropped: [b, c, a, d], state: [a, b, d]) == 1)
        // The dragged row itself left: nothing to move.
        #expect(ConfigDraft.drop(a, dropped: [b, c, a, d], state: [b, c, d]) == nil)
        // The state already has the row where it was dropped (another client moved it).
        #expect(ConfigDraft.drop(a, dropped: [b, c, a, d], state: [b, c, a, d]) == nil)
    }
}

/// When a list's own dragged order ends without a move being sent.
@Suite struct RowDragEndTests {
    /// A list that holds no drag refuses a drop, so a row dragged from the other list
    /// snaps back, and the page ends that drag.
    @Test func aListWithoutADragOfItsOwnRefusesTheDrop() {
        #expect(!RowDragEnd.accepts(holdsDrag: false))
        #expect(RowDragEnd.accepts(holdsDrag: true))
    }

    /// A state that arrives with no mouse button down ends a drag order that is left: the
    /// drop went somewhere the page could not see. While a button is down the drag lasts.
    @Test func aStateWithNoButtonDownEndsALeftOrder() {
        #expect(RowDragEnd.endsOnState(holdsOrder: true, buttonDown: false))
        #expect(!RowDragEnd.endsOnState(holdsOrder: true, buttonDown: true))
        #expect(!RowDragEnd.endsOnState(holdsOrder: false, buttonDown: false))
    }
}
