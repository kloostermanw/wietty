import AppKit
import Foundation
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What the approval sheet shows and what its buttons send, for any section.
@MainActor
@Suite struct ConfigApprovalTests {
    private let id = UUID()
    private let other = UUID()

    private func address(_ workspace: UUID? = nil, in section: SectionSource = .local) -> WorkspaceAddress {
        WorkspaceAddress(section: section, workspace: workspace ?? id)
    }

    private var workspaces: [Workspace] {
        [Workspace(id: other, name: "other", terminals: []), Workspace(id: id, name: "demo", terminals: [])]
    }

    private func state(_ pending: [String], of workspace: UUID? = nil) -> [WorkspaceConfigState] {
        [WorkspaceConfigState(workspace: other, pending: ["echo not-asked"]),
         WorkspaceConfigState(workspace: workspace ?? id, pending: pending)]
    }

    // MARK: content

    @Test func nothingAskedIsNoContent() {
        #expect(ConfigApproval.content(for: nil, workspaces: workspaces, config: state(["npm run dev"])) == nil)
    }

    @Test func aWorkspaceWithPendingLinesShowsItsNameAndLines() {
        let content = ConfigApproval.content(for: address(), workspaces: workspaces,
                                             config: state(["npm run dev", "phpstan analyse"]))
        #expect(content == ConfigApprovalContent(address: address(), name: "demo",
                                                 lines: ["npm run dev", "phpstan analyse"]))
    }

    /// The sheet follows the state: the same address against other lines shows those.
    @Test func theSameAddressFollowsTheLinesThatPend() {
        let first = ConfigApproval.content(for: address(), workspaces: workspaces, config: state(["a"]))
        let second = ConfigApproval.content(for: address(), workspaces: workspaces, config: state(["b", "c"]))
        #expect(first?.lines == ["a"])
        #expect(second?.lines == ["b", "c"])
    }

    @Test func nothingPendingIsNoContent() {
        #expect(ConfigApproval.content(for: address(), workspaces: workspaces, config: state([])) == nil)
    }

    @Test func aWorkspaceWithNoEntryIsNoContent() {
        let onlyOther = [WorkspaceConfigState(workspace: other, pending: ["echo x"])]
        #expect(ConfigApproval.content(for: address(), workspaces: workspaces, config: onlyOther) == nil)
    }

    @Test func aWorkspaceThatLeftIsNoContent() {
        let gone = [Workspace(id: other, name: "other", terminals: [])]
        #expect(ConfigApproval.content(for: address(), workspaces: gone, config: state(["a"])) == nil)
    }

    @Test func aSectionWithNoConfigPartIsNoContent() {
        #expect(ConfigApproval.content(for: address(), workspaces: workspaces, config: nil) == nil)
    }

    // MARK: askedAfterAdd

    @Test func anAddThatNeedsApprovalAsksForTheNewWorkspace() {
        let connection = UUID()
        let result = WorkspaceCreateResult(workspace: id, needsApproval: true)
        #expect(ConfigApproval.askedAfterAdd(result, in: .connection(connection))
                == WorkspaceAddress(section: .connection(connection), workspace: id))
        #expect(ConfigApproval.askedAfterAdd(result, in: .local) == address())
    }

    @Test func anAddThatNeedsNoApprovalAsksNothing() {
        #expect(ConfigApproval.askedAfterAdd(WorkspaceCreateResult(workspace: id), in: .local) == nil)
    }

    @Test func noAddAsksNothing() {
        #expect(ConfigApproval.askedAfterAdd(nil, in: .local) == nil)
    }

    // MARK: a stale or contentless ask

    // Kept alive: an identifier of a freed object can be reused by the next one.
    private let objectA = NSObject()
    private let objectB = NSObject()
    private var browserA: ObjectIdentifier { ObjectIdentifier(objectA) }
    private var browserB: ObjectIdentifier { ObjectIdentifier(objectB) }

    @Test func anAddOfTheCurrentBrowserAsks() {
        let result = WorkspaceCreateResult(workspace: id, needsApproval: true)
        #expect(ConfigApproval.askedAfterAdd(result, in: .local, by: browserA, current: browserA) == address())
    }

    /// Cancel pressed while the add was in flight: the browser is gone when the answer comes.
    @Test func anAddOfABrowserThatIsNoLongerCurrentAsksNothing() {
        let result = WorkspaceCreateResult(workspace: id, needsApproval: true)
        #expect(ConfigApproval.askedAfterAdd(result, in: .local, by: browserA, current: nil) == nil)
        #expect(ConfigApproval.askedAfterAdd(result, in: .local, by: browserA, current: browserB) == nil)
    }

    @Test func anAddOfTheCurrentBrowserThatNeedsNoApprovalAsksNothing() {
        let result = WorkspaceCreateResult(workspace: id)
        #expect(ConfigApproval.askedAfterAdd(result, in: .local, by: browserA, current: browserA) == nil)
    }

    @Test func anAskWithContentIsKept() {
        #expect(ConfigApproval.asking(address(), workspaces: workspaces, config: state(["a"])) == address())
    }

    @Test func anAskWithNoContentIsDropped() {
        // approved meanwhile
        #expect(ConfigApproval.asking(address(), workspaces: workspaces, config: state([])) == nil)
        // the workspace left
        #expect(ConfigApproval.asking(address(), workspaces: [], config: state(["a"])) == nil)
        // a section with no config part
        #expect(ConfigApproval.asking(address(), workspaces: workspaces, config: nil) == nil)
        #expect(ConfigApproval.asking(nil, workspaces: workspaces, config: state(["a"])) == nil)
    }

    // MARK: an ask that comes late

    /// An ask that arrives while nothing is up is taken.
    @Test func aLateAskIsTakenWhenNothingIsUp() {
        #expect(ConfigApproval.asked(after: address(), asked: nil, otherSheetUp: false) == address())
    }

    /// Another workspace's sheet is open: it stays as it is, the late ask is dropped.
    @Test func aLateAskLeavesAnOpenSheetAsItIs() {
        let open = address(other)
        #expect(ConfigApproval.asked(after: address(), asked: open, otherSheetUp: false) == open)
        // Also from another section.
        #expect(ConfigApproval.asked(after: address(in: .connection(UUID())), asked: open,
                                     otherSheetUp: false) == open)
    }

    /// The folder browser, Manage groups or another sheet or alert of the window is up:
    /// no second sheet is asked for over it.
    @Test func aLateAskIsDroppedWhileAnotherSheetIsUp() {
        #expect(ConfigApproval.asked(after: address(), asked: nil, otherSheetUp: true) == nil)
    }

    /// An ask with nothing to ask (no lines wait) never clears a sheet that is open.
    @Test func anAskWithoutContentNeverClearsAnOpenSheet() {
        let open = address(other)
        #expect(ConfigApproval.asked(after: nil, asked: open, otherSheetUp: false) == open)
        #expect(ConfigApproval.asked(after: nil, asked: nil, otherSheetUp: false) == nil)
    }

    // MARK: the buttons

    private func served(pending: [String]) async throws -> (ServedStore, SectionRequests, ConfigApprovalContent) {
        let served = ServedStore()
        await served.connect(workspaces)
        await served.send(config: state(pending))
        let content = try #require(ConfigApproval.content(
            for: address(), workspaces: served.store.workspaces, config: served.store.config))
        return (served, SectionRequests(), content)
    }

    private func approved(_ request: SentRequest?) -> ConfigApproveParams? {
        guard let request else { return nil }
        return try? ControlJSON.decode(ConfigApproveParams.self, from: Data(request.params.utf8))
    }

    @Test func allowSendsConfigApproveWithTheLinesShownAndNothingElse() async throws {
        let (served, requests, content) = try await served(pending: ["npm run dev", "phpstan analyse"])
        async let outcome = ConfigApproval.allow(content, on: served.store, requests: requests)
        let request = await served.request(1)
        served.answer(request)
        #expect(await outcome)
        #expect(request?.method == ControlMethod.configApprove)
        #expect(approved(request) == ConfigApproveParams(workspace: id,
                                                         commands: ["npm run dev", "phpstan analyse"]))
        #expect(served.requests.count == 1)
        served.store.stop()
    }

    /// The state changed between drawing and pressing: what was drawn is what was read.
    @Test func aStaleAllowSendsTheLinesThatWereDrawn() async throws {
        let (served, requests, content) = try await served(pending: ["drawn"])
        await served.send(config: state(["drawn", "arrived later"]))
        async let outcome = ConfigApproval.allow(content, on: served.store, requests: requests)
        let request = await served.request(1)
        served.answer(request)
        _ = await outcome
        #expect(approved(request)?.commands == ["drawn"])
        served.store.stop()
    }

    @Test func aRefusedAllowSaysTheServersWordsInTheSection() async throws {
        let (served, requests, content) = try await served(pending: ["x"])
        async let outcome = ConfigApproval.allow(content, on: served.store, requests: requests)
        served.fail(await served.request(1),
                    ControlError(code: ControlErrorCode.failed, message: "Could not write the file."))
        #expect(await !outcome)
        #expect(requests.message == "Could not write the file.")
        served.store.stop()
    }

    @Test func notNowSendsNothing() async throws {
        let (served, _, _) = try await served(pending: ["x"])
        var asked: WorkspaceAddress? = address()
        ConfigApproval.notNow(&asked)
        #expect(asked == nil)
        // Nothing was sent, and the lines still wait: nothing is remembered.
        #expect(served.requests.isEmpty)
        #expect(ConfigApproval.content(for: address(), workspaces: served.store.workspaces,
                                       config: served.store.config)?.lines == ["x"])
        served.store.stop()
    }

    // MARK: the view

    private func size(of lines: [String]) -> NSSize {
        let view = ConfigApprovalView(name: "demo", lines: lines, onAllow: {}, onNotNow: {})
        return NSHostingController(rootView: view).sizeThatFits(in: NSSize(width: 420, height: 2000))
    }

    @Test func theViewKeepsItsWidthAndScrollsFiftyLinesInsteadOfGrowingWithThem() {
        let one = size(of: ["npm run dev"])
        let fifty = size(of: (1...50).map { "echo line \($0)" })
        #expect(one.width == 420 && fifty.width == 420)
        // Fifty monospaced lines are about 700 points; the list's own height stops at 200.
        #expect(one.height > 80)
        #expect(fifty.height - one.height < 200)
    }
}
