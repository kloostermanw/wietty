import AppKit
import SwiftUI
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What the settings fields must not do to the window.
///
/// The pane's width is a divider the user drags, and its floor
/// (`SidebarWidth.paneMinimum`) is what `SidebarWidth.windowMinimumWidth` is built
/// from. A field that asked for the width of what is typed into it would move that
/// floor, so one long value in one tab would change how small the whole window can
/// get. `SettingsPaneTests.theTabControlDoesNotWidenThePaneFloor` pins the same rule
/// for the tab control; these pin it for the tabs that hold fields.
@MainActor
@Suite struct SettingsFieldTests {
    /// The page over a local store with a `settings` part (`ServedStore.local`), handed
    /// in so a test can serve another part or read what was sent.
    private func settings(_ tab: SettingsTab,
                          local served: ServedStore,
                          agents: [AgentDefinition] = [.claude],
                          connections: [RemoteConnection] = []) -> SettingsView {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let storeFx = SettingsFixture(defaults: defaults, service: FakeTerminalService())
        let store = storeFx.store
        store.agents = agents
        let connectionStore = RemoteConnectionsStore(defaults: defaults)
        for connection in connections { connectionStore.add(connection) }
        return SettingsView(store: store, local: served.store, requests: SectionRequests(),
                            preferences: storeFx.preferences,
                            remoteConnections: connectionStore,
                            remoteWorkspaces: WorkspaceStoresController(connections: connectionStore),
                            bells: BellNotifier(sink: FakeNotificationSink()),
                            desktopNotifications: .fake(),
                            ghosttyColors: GhosttyColorSettings(host: FakeSurfaceHost(), file: .temporary()),
                            promptTemplates: PromptTemplateStore(file: .temporary()),
                            tab: tab)
    }

    /// The width the panel asks for when it is offered the pane's floor.
    private func widthAtPaneFloor<V: View>(_ view: V) -> Double {
        let size = NSHostingController(rootView: view)
            .sizeThatFits(in: NSSize(width: SidebarWidth.paneMinimum,
                                     height: CGFloat.greatestFiniteMagnitude))
        return Double(size.width)
    }

    /// The General tab holds the scrollback stepper. With its value at the ceiling,
    /// the longest it gets, the tab still asks for the floor's width and no more.
    /// That is all this shows: not that the value is drawn in full.
    @Test func theGeneralTabDoesNotWidenThePaneFloorAtTheScrollbackCeiling() async {
        var ceiling = ServerSettings.sample
        ceiling.scrollbackLines = TerminalScrollback.range.upperBound
        let served = await ServedStore.local(ceiling)
        defer { served.store.stop() }
        let view = settings(.general, local: served)
        #expect(view.scrollbackStepper.lines == TerminalScrollback.range.upperBound)
        #expect(widthAtPaneFloor(view) == SidebarWidth.paneMinimum)
    }

    /// The stepper the General tab draws is the server's field: it draws the
    /// `settings` part's value, and a click sends `settings.update` with
    /// `scrollback_lines` alone, by `ScrollbackControl`'s step and inside its range.
    @Test func theGeneralTabsScrollbackStepperSendsScrollbackLines() async {
        let served = await ServedStore.local()
        defer { served.store.stop() }
        let view = settings(.general, local: served)
        #expect(view.scrollbackStepper.lines == TerminalScrollback.defaultLines)

        view.scrollbackStepper.increment()
        let up = await served.request(1)
        #expect(up?.method == ControlMethod.settingsUpdate)
        #expect(up?.params == #"{"scrollback_lines":\#(TerminalScrollback.defaultLines + ScrollbackControl.step)}"#)
        served.answer(up)

        var ceiling = ServerSettings.sample
        ceiling.scrollbackLines = ScrollbackControl.range.upperBound
        await served.send(settings: ceiling)
        let atCeiling = settings(.general, local: served)
        #expect(!atCeiling.scrollbackStepper.canIncrement)
        atCeiling.scrollbackStepper.decrement()
        let down = await served.request(2)
        #expect(down?.params == #"{"scrollback_lines":\#(ScrollbackControl.range.upperBound - ScrollbackControl.step)}"#)
        served.answer(down)
    }

    /// Every other server control is on its own field: a commit through each sends
    /// `settings.update` with that field's one key and nothing else, so two controls
    /// swapped onto each other's field fail here.
    @Test func eachServerControlSendsItsOwnKey() async {
        let served = await ServedStore.local()
        defer { served.store.stop() }
        let view = settings(.general, local: served)
        let notifications = NotificationSettings(local: served.store, requests: SectionRequests(),
                                                 preferences: SettingsFixture().preferences,
                                                 bells: BellNotifier(sink: FakeNotificationSink()),
                                                 desktopNotifications: .fake())
        let commits: [(String, () -> Void)] = [
            (#"{"check_intervals":{"fast":20}}"#, { view.fastIntervalValue.wrappedValue = 20 }),
            (#"{"check_intervals":{"normal":65}}"#, { view.normalIntervalValue.wrappedValue = 65 }),
            (#"{"check_intervals":{"slow":305}}"#, { view.slowIntervalValue.wrappedValue = 305 }),
            (#"{"remote_enabled":false}"#, { view.remoteEnabledValue.wrappedValue = false }),
            (#"{"remote_port":8000}"#, { view.remotePortValue.wrappedValue = 8000 }),
            (#"{"mcp_port":8001}"#, { view.mcpPortValue.wrappedValue = 8001 }),
            (#"{"notification_source":"osc-7501"}"#, { notifications.sourceSelection.wrappedValue = .programStatus }),
        ]
        for (index, (expected, commit)) in commits.enumerated() {
            commit()
            let request = await served.request(index + 1)
            #expect(request?.method == ControlMethod.settingsUpdate)
            #expect(request.flatMap { object($0.params) } == object(expected), "\(expected)")
            served.answer(request)
        }
    }

    private func object(_ json: String) -> NSDictionary? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? NSDictionary
    }

    @Test func theAgentsTabFitsThePaneFloor() async {
        let served = await ServedStore.local()
        defer { served.store.stop() }
        #expect(widthAtPaneFloor(settings(.agents, local: served)) == SidebarWidth.paneMinimum)
    }

    @Test func theRemoteTabFitsThePaneFloor() async {
        let served = await ServedStore.local()
        defer { served.store.stop() }
        let connection = RemoteConnection(id: UUID(), name: "Office Mac",
                                          host: "192.168.1.20", port: 7434, token: "t")
        #expect(widthAtPaneFloor(settings(.remote, local: served, connections: [connection]))
            == SidebarWidth.paneMinimum)
    }

    /// The case in the report: a value longer than the pane is wide. A row that
    /// draws the value as plain text has the string's width as its ideal width; a
    /// field has a field's width, and what does not fit scrolls inside it.
    @Test func aLongValueDoesNotWidenTheAgentsTab() async {
        let served = await ServedStore.local()
        defer { served.store.stop() }
        let long = String(repeating: "123456789abcdefghijklmnopq", count: 8)
        let agent = AgentDefinition(name: long, command: long, defaultArguments: long)
        #expect(widthAtPaneFloor(settings(.agents, local: served, agents: [agent])) == SidebarWidth.paneMinimum)
    }

    /// The same for a token, which is the longest thing anyone pastes into this
    /// panel and is on a tab with four fields in a row.
    @Test func aLongTokenDoesNotWidenTheRemoteTab() async {
        let served = await ServedStore.local()
        defer { served.store.stop() }
        let connection = RemoteConnection(id: UUID(), name: "Office Mac",
                                          host: "192.168.1.20", port: 7434,
                                          token: String(repeating: "a1b2c3d4", count: 24))
        #expect(widthAtPaneFloor(settings(.remote, local: served, connections: [connection]))
            == SidebarWidth.paneMinimum)
    }

    /// A row being edited is the state with the most fields on screen at once, and
    /// the one the report is a screenshot of.
    @Test func anAgentRowBeingEditedFitsThePaneFloor() {
        let long = String(repeating: "123456789abcdefghijklmnopq", count: 8)
        let view = Form {
            AgentRow(agent: AgentDefinition(name: long, command: long, defaultArguments: long),
                     isEditing: true, onUpdate: { _ in }, onDelete: {})
        }
        .formStyle(.grouped)
        #expect(widthAtPaneFloor(view) == SidebarWidth.paneMinimum)
    }

    /// The Prompts tab carries a multi-line body editor and the longest captions in
    /// the panel, so it is the tab most likely to ask for more than the pane's floor.
    @Test func thePromptsTabFitsThePaneFloor() async {
        let served = await ServedStore.local()
        defer { served.store.stop() }
        #expect(widthAtPaneFloor(settings(.promptTemplates, local: served)) == SidebarWidth.paneMinimum)
    }

    /// A template row being edited is the state with the most fields on screen, and it
    /// holds a `TextEditor`, whose job is to keep a long body inside its own bounds
    /// rather than grow the row to fit it.
    @Test func aPromptTemplateRowBeingEditedFitsThePaneFloor() {
        let long = String(repeating: "123456789abcdefghijklmnopq", count: 8)
        let template = PromptTemplate(name: long, summary: long, argumentHint: long,
                                      body: long, fileURL: URL(fileURLWithPath: "/t.md"))
        let view = Form {
            PromptTemplateRow(template: template, isEditing: true,
                              onUpdate: { _ in }, onDelete: {})
        }
        .formStyle(.grouped)
        #expect(widthAtPaneFloor(view) == SidebarWidth.paneMinimum)
    }
}
