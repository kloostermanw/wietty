import Testing
import AppKit
import SwiftUI
import WiettyCore
import WiettyShared
@testable import Wietty

/// What Settings has to survive now that it is the pane rather than a window of its
/// own.
///
/// A window sized itself to the form. The pane's width is a divider the user drags
/// and its height is the window's, so the panel has to fill what it is offered and
/// carry the same floor as everything else the pane can hold. Measured through
/// `RightTerminalView` rather than `SettingsView` directly, because the branch that
/// puts the panel in the pane is part of what is being asserted, and measured with
/// `NSHostingController` the way `SurfaceContainerTests` measures the pane, which
/// needs neither a window nor a Metal device.
@MainActor
@Suite struct SettingsPaneTests {
    /// A pane over an empty store and no connections, whose local section is a
    /// connected store with a `settings` part.
    private func pane(_ selection: PaneSelection) async -> RightTerminalView {
        let local = await ServedStore.local()
        return pane(selection, local: local.store, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    }

    private func pane(_ selection: PaneSelection, local: WorkspaceStore,
                      defaults: UserDefaults) -> RightTerminalView {
        let connections = RemoteConnectionsStore(defaults: defaults)
        let requests = SectionRequests()
        return RightTerminalView(
            store: SettingsFixture(defaults: defaults, service: FakeTerminalService()).store,
            preferences: SettingsFixture(defaults: defaults, service: FakeTerminalService()).preferences,
            terminals: TerminalStack.testing(),
            remoteConnections: connections,
            remoteWorkspaces: WorkspaceStoresController(connections: connections),
            bells: notifier(),
            desktopNotifications: setting(),
            ghosttyColors: colors(),
            promptTemplates: PromptTemplateStore(file: .temporary()),
            selection: selection,
            onRestartRow: { _ in },
            workspaceManagement: { $0 == .local ? WorkspaceManagement(store: local, requests: requests) : nil })
    }

    /// The page over a local store, on `tab`.
    private func settings(_ tab: SettingsTab, local: WorkspaceStore,
                          requests: SectionRequests = SectionRequests(),
                          remoteLink: RemoteAccessLink = RemoteAccessLink()) -> SettingsView {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let connections = RemoteConnectionsStore(defaults: defaults)
        let fixture = SettingsFixture(defaults: defaults, service: FakeTerminalService())
        return SettingsView(
            store: fixture.store,
            local: local,
            requests: requests,
            preferences: fixture.preferences,
            remoteConnections: connections,
            remoteWorkspaces: WorkspaceStoresController(connections: connections),
            bells: notifier(),
            desktopNotifications: setting(),
            ghosttyColors: colors(),
            promptTemplates: PromptTemplateStore(file: .temporary()),
            tab: tab,
            remoteLink: remoteLink)
    }

    /// A notifier over a fake centre. The real one needs an authorized bundle and
    /// would put a permission prompt on screen during a test run, which is the whole
    /// reason `NotificationSink` is a protocol.
    private func notifier() -> BellNotifier {
        BellNotifier(sink: FakeNotificationSink())
    }

    private func setting(overriding: Bool = false) -> DesktopNotificationSetting {
        .fake(overriding: overriding)
    }

    /// Colours over a fake host and a temporary file, so a render never reads or
    /// writes the developer's own `~/.config/wietty/ghostty.cfg`.
    private func colors() -> GhosttyColorSettings {
        GhosttyColorSettings(host: FakeSurfaceHost(), file: .temporary())
    }

    private func sizeOffered<V: View>(_ view: V, _ size: NSSize) -> NSSize {
        NSHostingController(rootView: view).sizeThatFits(in: size)
    }

    /// The panel takes the width it is given. It was a fixed 380 points as a window,
    /// which in a column the user drags to any width would leave dead space beside
    /// it.
    @Test func settingsFillsTheWidthItIsOffered() async {
        #expect(sizeOffered(await pane(.settings), NSSize(width: 900, height: 800)).width == 900)
    }

    /// And the height, by accepting an offer smaller than its content rather than
    /// asking for the height its form wants. The window's minimum height is built from
    /// the pane's floor, so a panel that demanded its content height would resize the
    /// window every time it is opened.
    ///
    /// The unbounded measurement is what makes the equality mean something: it shows
    /// the content really is taller than the offer, so `== 300` is the panel yielding
    /// rather than the form happening to fit. It still cannot tell scrolling from
    /// clipping, which is a manual check.
    @Test func settingsYieldsToAHeightSmallerThanItsContent() async {
        let unbounded = sizeOffered(await pane(.settings),
                                    NSSize(width: 900, height: CGFloat.greatestFiniteMagnitude))
        #expect(unbounded.height > 300)
        #expect(sizeOffered(await pane(.settings), NSSize(width: 900, height: 300)).height == 300)
    }

    /// The same floor the other things in the pane carry, so what is on screen cannot
    /// change how small the window can get.
    @Test func settingsKeepsThePaneMinimumInAWindowSmallerThanIt() async {
        let size = sizeOffered(await pane(.settings), NSSize(width: 100, height: 100))
        #expect(Double(size.width) == SidebarWidth.paneMinimum)
        #expect(Double(size.height) == SidebarWidth.paneMinimumHeight)
    }

    /// Six segments across a 480 point pane is about 80 points each, and
    /// "Notifications" does not fit in that, so the control has to give up label
    /// text rather than width. If it ever asks for its ideal width instead, the pane
    /// floor moves and the window's minimum width moves with it, which is a change
    /// to the whole window made by a control in one panel.
    @Test func theTabControlDoesNotWidenThePaneFloor() async {
        let width = SidebarWidth.paneMinimum
        let size = sizeOffered(await pane(.settings),
                               NSSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        #expect(Double(size.width) == width)
    }

    /// The bar above the pane is the way in that is inside the window. The app menu's
    /// item and ⌘, are the other two, and the window has no title bar of its own.
    ///
    /// The help text is asserted too: the gear is icon only, so that string is the
    /// whole of its name in the tooltip and in `accessibilityLabel`.
    @Test func theBarOffersSettingsAndNothingElse() {
        let buttons = NavBarView.trailingButtons(openSettings: {})
        #expect(buttons.map(\.system) == ["gearshape"])
        #expect(buttons.map(\.help) == ["Settings"])
    }

    /// The spec's id has to survive a redraw. A fresh `UUID` per pass, which is what
    /// this was, gives `ForEach` a new identity every time the bar redraws, so the
    /// button is rebuilt rather than updated and a redraw between mouse down and mouse
    /// up drops the click. The bar redraws on every selection change and every git poll.
    @Test func aButtonSpecKeepsItsIdentityAcrossRebuilds() {
        let first = NavBarView.trailingButtons(openSettings: {})
        let second = NavBarView.trailingButtons(openSettings: {})
        #expect(first.map(\.id) == second.map(\.id))
    }

    /// Forces a real render pass over the whole panel, so a construction or wiring
    /// crash anywhere in it surfaces here rather than the first time it is opened.
    @Test func thePaneRendersSettings() async {
        let renderer = ImageRenderer(content: await pane(.settings).frame(width: 600, height: 800))
        #expect(renderer.nsImage != nil)
    }

    /// The tabs split the panel into six subtrees and only the one that is up gets
    /// built, so the render above now covers a sixth of it. Every tab is rendered
    /// here instead, which is what keeps a crash in a tab nobody opened during
    /// development from waiting for a user to find it.
    ///
    /// Rendered through `SettingsView` rather than the pane, because the tab is the
    /// thing being varied and `RightTerminalView` has no opinion on it.
    @Test func everyTabRenders() async {
        let local = await ServedStore.local()
        defer { local.store.stop() }
        for tab in SettingsTab.allCases {
            let view = settings(tab, local: local.store)
            let renderer = ImageRenderer(content: view.frame(width: 600, height: 800))
            #expect(renderer.nsImage != nil, "\(tab.title) failed to render")
        }
    }

    /// The same while the local store has no `settings` part: the server's fields are
    /// disabled under the line that says the local server is not reachable.
    @Test func everyTabRendersWhileUnreachable() {
        let local = ServedStore()
        #expect(local.store.settings == nil)
        for tab in SettingsTab.allCases {
            let view = settings(tab, local: local.store)
            // What the page draws the fields and the line from (`acceptsChanges`,
            // `notice(on:)`, tested in `ServerSettingsEditsTests`).
            // Read into a value first: a failing expectation on `view` would print the
            // whole page, its remote link included.
            let server = view.server
            #expect(server == .unreachable)
            #expect(server.notice(on: tab) == (tab == .agents || tab == .promptTemplates
                                                        ? nil : ServerSettingsContent.unreachableText))
            let renderer = ImageRenderer(content: view.frame(width: 600, height: 800))
            #expect(renderer.nsImage != nil, "\(tab.title) failed to render")
        }
    }

    /// And with the local section's banner, which every tab draws on top.
    @Test func everyTabRendersTheSectionsBanner() async {
        let local = await ServedStore.local()
        defer { local.store.stop() }
        let requests = SectionRequests()
        await requests.perform {
            throw ControlError(code: ControlErrorCode.failed, message: "The settings could not be saved.")
        }
        #expect(requests.message != nil)
        for tab in SettingsTab.allCases {
            let view = settings(tab, local: local.store, requests: requests)
            let renderer = ImageRenderer(content: view.frame(width: 600, height: 800))
            #expect(renderer.nsImage != nil, "\(tab.title) failed to render")
        }
    }

    /// The General tab now carries the two colour sections, and neither is reached by
    /// an empty store: the app colours draw their reset button only once a colour is
    /// set, and the terminal colours draw theirs only when the override file carries
    /// one. Both are set here so the render covers the wells and their reset buttons.
    @Test func theGeneralTabRendersWithColoursSet() async {
        let local = await ServedStore.local()
        defer { local.store.stop() }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let connections = RemoteConnectionsStore(defaults: defaults)
        let storeFx = SettingsFixture(defaults: defaults, service: FakeTerminalService())
        let store = storeFx.store
        storeFx.preferences.sidebarColors.background = ColorHex.color(from: "#303446")
        storeFx.preferences.sidebarColors.activeTerminalRowForeground = ColorHex.color(from: "#c6d0f5")
        let colours = GhosttyColorSettings(host: FakeSurfaceHost(), file: .temporary())
        colours.setColor(GhosttyOverrideFile.ColorKey.background, to: ColorHex.color(from: "#303446"))
        let view = SettingsView(
            store: store,
            local: local.store,
            requests: SectionRequests(),
            preferences: storeFx.preferences,
            remoteConnections: connections,
            remoteWorkspaces: WorkspaceStoresController(connections: connections),
            bells: notifier(),
            desktopNotifications: setting(),
            ghosttyColors: colours,
            promptTemplates: PromptTemplateStore(file: .temporary()),
            tab: .general)
        #expect(ImageRenderer(content: view.frame(width: 600, height: 1200)).nsImage != nil)
    }

    /// The Notifications tab draws four different things depending on what the
    /// notification centre answered and what the last test did, and `everyTabRenders`
    /// reaches only the "nothing known yet" one: `task` does not run under
    /// `ImageRenderer`, so the permission is never read there. Both are passed in
    /// here instead, which is the same reason `SettingsView.init` takes a `tab:`.
    ///
    /// The permission button and the failure label are the two branches worth the
    /// trouble: one appears in exactly one state, the other only after a refusal.
    @Test func theNotificationsTabRendersInEveryState() async {
        let local = await ServedStore.local()
        defer { local.store.stop() }
        let refusal = "Notifications are not allowed for this application"
        let states: [(NotificationPermission?, BellNotifier.TestResult?, String?)] = [
            (nil, nil, nil),
            (.notAsked, nil, nil),
            (.granted, .posted, nil),
            (.denied, .failed(reason: refusal), nil),
            // The one the button being pressed and nothing happening produces: still
            // not asked, because macOS turned the request down without a prompt.
            (.notAsked, nil, refusal)
        ]
        for (permission, result, failure) in states {
            let defaults = UserDefaults(suiteName: UUID().uuidString)!
            let view = Form {
                NotificationSettings(
                    local: local.store,
                    requests: SectionRequests(),
                    preferences: SettingsFixture(defaults: defaults, service: FakeTerminalService()).preferences,
                    bells: notifier(),
                    desktopNotifications: setting(),
                    permission: permission,
                    testResult: result,
                    requestFailure: failure)
            }
            .formStyle(.grouped)
            let renderer = ImageRenderer(content: view.frame(width: 600, height: 900))
            #expect(renderer.nsImage != nil, "\(String(describing: permission)) failed to render")
        }
    }

    /// The branch that explains the override draws. It only appears when Wietty's
    /// file and the user's own Ghostty config disagree, which is a state no other
    /// render test reaches, so without this the notice would first be seen by
    /// somebody who had already been confused by the toggle.
    @Test func theTabRendersTheOverrideNotice() async {
        let local = await ServedStore.local()
        defer { local.store.stop() }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let setting = setting(overriding: true)
        #expect(setting.overridesUserConfig)
        let view = Form {
            NotificationSettings(local: local.store, requests: SectionRequests(),
                                 preferences: SettingsFixture(defaults: defaults, service: FakeTerminalService()).preferences,
                                 bells: notifier(),
                                 desktopNotifications: setting, permission: .granted)
        }
        .formStyle(.grouped)
        #expect(ImageRenderer(content: view.frame(width: 600, height: 900)).nsImage != nil)
    }

    /// The preview button's failure is drawn, rather than leaving a button that makes
    /// no sound and says nothing. `play()` is what decides it, and the caller used to
    /// discard the answer.
    @Test func aSoundThatCannotBePlayedReportsItself() {
        // Nothing is installed under this name, so `NSSound(named:)` finds no file.
        #expect(BellSound.named("NoSuchSoundAnywhere").play() == false)
        #expect(BellSound.silent.play() == false)
        #expect(BellSound.systemDefault.play() == true)
    }

    /// A sound the picker does not offer still has to select, or a macOS release that
    /// drops a sound leaves the control blank rather than saying which sound is gone.
    @Test func theSoundPickerRendersASoundItDoesNotOffer() async {
        let local = await ServedStore.local()
        defer { local.store.stop() }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let storeFx = SettingsFixture(defaults: defaults, service: FakeTerminalService())
        storeFx.preferences.bellSound = .named("SoundFromAnotherMac")
        let view = Form {
            NotificationSettings(local: local.store, requests: SectionRequests(),
                                 preferences: storeFx.preferences, bells: notifier(),
                                 desktopNotifications: setting(), permission: .granted)
        }
        .formStyle(.grouped)
        #expect(ImageRenderer(content: view.frame(width: 600, height: 900)).nsImage != nil)
    }

    /// The same, for the sub-trees an empty store never reaches: the URL and QR block
    /// behind `remote.enabled`, "No active network interface found." in its place, the
    /// startup error, and `RemoteConnectionRow`. All draw inside the main window, so a
    /// crash in one takes the window rather than a secondary one.
    ///
    /// On the Remote tab explicitly: they live there, and the panel opens on General,
    /// so without naming the tab this would render none of them and still pass. The URL
    /// is a throwaway one, answered to the link the page is handed, because the ask does
    /// not run under `ImageRenderer`.
    ///
    /// The argument is whether the Mac has an address, not the URL, so that the URL is
    /// in no test name or output.
    @Test(arguments: [true, false])
    func settingsRendersWithRemoteAccessOnAndAConnection(hasAddress: Bool) async {
        let url = hasAddress ? "http://192.0.2.1:7434/?token=throwaway" : nil
        var settings = ServerSettings.sample
        settings.remote.error = "Address already in use"
        let local = await ServedStore.local(settings)
        defer { local.store.stop() }
        let link = RemoteAccessLink()
        async let asked: Void = link.refresh(on: local.store, requests: SectionRequests(), enabled: true)
        let answer = try! ControlJSON.encode(RemoteAccessResult(url: url))
        local.answer(await local.request(1), String(decoding: answer, as: UTF8.self))
        await asked
        let didAsk = link.asked
        #expect(didAsk)

        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let connections = RemoteConnectionsStore(defaults: defaults)
        connections.add(RemoteConnection(id: UUID(), name: "Office Mac",
                                         host: "192.168.1.20", port: 7434, token: "t"))
        let storeFx = SettingsFixture(defaults: defaults, service: FakeTerminalService())
        let view = SettingsView(
            store: storeFx.store,
            local: local.store,
            requests: SectionRequests(),
            preferences: storeFx.preferences,
            remoteConnections: connections,
            remoteWorkspaces: WorkspaceStoresController(connections: connections),
            bells: notifier(),
            desktopNotifications: setting(),
            ghosttyColors: colors(),
            promptTemplates: PromptTemplateStore(file: .temporary()),
            tab: .remote,
            remoteLink: link)
        let renderer = ImageRenderer(content: view.frame(width: 600, height: 1200))
        #expect(renderer.nsImage != nil)
    }

    /// The app menu's item, which is the one part of the way in that no pure type can
    /// answer for.
    ///
    /// Possible only because `WiettyTests` is hosted by the app itself (`TEST_HOST`),
    /// so the real `WiettyApp` has launched and SwiftUI has installed its menu before
    /// this runs. It pins the three things deleting the `Settings` scene put at risk:
    /// that the item survived `CommandGroup(replacing: .appSettings)`, that it kept ⌘,,
    /// and that there is exactly one of it, so re-adding a `Settings` scene later would
    /// fail here rather than double bind the shortcut. It cannot press the item: the
    /// test has no handle on the app's own `PaneRouter`.
    @Test func theAppMenuOffersSettingsOnCommandComma() {
        let items = NSApp.mainMenu?.items
            .compactMap(\.submenu)
            .flatMap(\.items)
            .filter { $0.title == "Settings…" } ?? []
        #expect(items.count == 1)
        #expect(items.first?.keyEquivalent == ",")
        #expect(items.first?.keyEquivalentModifierMask == .command)
    }

    /// The app menu's Group submenu, which the sidebar filter reads its selection
    /// from. The same integration check as Settings, and possible for the same reason:
    /// `WiettyTests` is hosted by the app (`TEST_HOST`), so the real `WiettyApp` has
    /// installed its menu before this runs. It pins that `GroupCommand` landed one
    /// "Group" submenu in the menu bar; no pure type can answer for the wiring itself.
    @Test func theAppMenuOffersAGroupSubmenu() {
        let items = NSApp.mainMenu?.items
            .compactMap(\.submenu)
            .flatMap(\.items)
            .filter { $0.title == "Group" } ?? []
        #expect(items.count == 1)
        #expect(items.first?.submenu != nil)
    }

    /// The app menu's "Prompt templates" item, which opens the picker. The same
    /// integration check as Settings and Group, and possible for the same reason: the
    /// real `WiettyApp` has installed its menu before this runs. It pins that the
    /// command landed one item and that it kept ⌘P. It cannot press it: the test has no
    /// handle on the app's own presentation state, like the Settings item.
    @Test func theAppMenuOffersPromptTemplatesOnCommandP() {
        let items = NSApp.mainMenu?.items
            .compactMap(\.submenu)
            .flatMap(\.items)
            .filter { $0.title == "Prompt templates" } ?? []
        #expect(items.count == 1)
        #expect(items.first?.keyEquivalent == "p")
        #expect(items.first?.keyEquivalentModifierMask == .command)
    }

    /// The item sits between Settings and Group, where the issue's menu shows it. All
    /// three are in the app menu (the one that also holds "Settings…"), so their order
    /// there is a fact worth pinning: a later change that re-anchored one of the
    /// commands could shuffle them without failing anything else.
    @Test func promptTemplatesSitsBetweenSettingsAndGroup() {
        let appMenu = NSApp.mainMenu?.items
            .compactMap(\.submenu)
            .first { menu in menu.items.contains { $0.title == "Settings…" } }
        let titles = appMenu?.items.map(\.title) ?? []
        let settings = titles.firstIndex(of: "Settings…")
        let prompts = titles.firstIndex(of: "Prompt templates")
        let group = titles.firstIndex(of: "Group")
        #expect(settings != nil && prompts != nil && group != nil)
        if let settings, let prompts, let group {
            #expect(settings < prompts)
            #expect(prompts < group)
        }
    }

    /// The bar itself, which this change gave a `Button`, a `ForEach` and a
    /// conditional `foregroundStyle`. Both states, because the tint is the branch.
    @Test func theBarRendersWithAndWithoutTheSettingsPanelUp() {
        for selection in [PaneSelection.settings, .none] {
            let defaults = UserDefaults(suiteName: UUID().uuidString)!
            let connections = RemoteConnectionsStore(defaults: defaults)
            let bar = NavBarView(
                store: SettingsFixture(defaults: defaults, service: FakeTerminalService()).store,
                remoteWorkspaces: WorkspaceStoresController(connections: connections),
                selection: selection,
                onOpenSettings: {})
            let renderer = ImageRenderer(content: bar.frame(width: 600))
            #expect(renderer.nsImage != nil)
        }
    }
}
