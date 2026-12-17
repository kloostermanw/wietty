import AppKit
import SwiftUI
import WiettyCore
import WiettyShared

@main
struct WiettyApp: App {
    @State private var terminals: TerminalStack
    /// The settings that are this Mac's view of the data rather than part of it.
    /// Owned here, and kept in their own file (`FrontendSettingsFile`), apart from the
    /// core's `config`.
    @State private var preferences: UIPreferences
    /// Which row of this Mac the pane shows. Owned here rather than by `ContentView`
    /// for the reason `router` is. See `TerminalSelection`.
    @State private var selection: TerminalSelection
    /// Finds this Mac's server (`wietty-server`, its store, its terminals, the MCP and
    /// LAN servers) or launches it, and holds the teardown that closes the panes when
    /// the app quits, leaving the server running. Owned here rather than by
    /// `ContentView`, because what runs is the app's business and outlives any window.
    /// See `ServerRuntime`.
    @State private var runtime: ServerRuntime
    @State private var updates = UpdateService()
    @State private var remoteConnections: RemoteConnectionsStore
    @State private var remoteWorkspaces: WorkspaceStoresController
    /// This Mac's own workspaces, as a client of its own core: a `WorkspaceStore` on
    /// the control channel's Unix socket (`LocalControlLink`), which the local
    /// section is drawn from. Made here and started by the window once
    /// `ServerRuntime` has found the server, or given up.
    @State private var localWorkspaces: WorkspaceStore
    /// The local section's management requests and the message of the last that
    /// failed. Owned here rather than by `ContentView` because the Group submenu in
    /// `commands` selects on the local store too, and cannot reach a view's `@State`:
    /// a selection it sends that fails is said in the local section, as one made in
    /// the section's header is.
    @State private var localRequests = SectionRequests()
    /// Sends the ghostty configuration's terminal profile to this Mac's own server over
    /// the local store, on connect and on every change. Made here, where the stack's
    /// configuration and the local store are both at hand; the window's `task` has it
    /// follow the store.
    @State private var profileSender: TerminalProfileSender
    /// Built here rather than in `ContentView` because of what tapping a
    /// notification does when the app is not running: the system delivers that tap as
    /// soon as a notification delegate exists, which is during launch, and a delegate
    /// installed later from a view's `task` would miss it. `SystemNotificationSink`
    /// holds the tap until `ContentView` is ready for it.
    @State private var bells = BellNotifier(sink: SystemNotificationSink())
    /// What the window's pane is showing over its terminal. See `PaneRouter`.
    @State private var router: PaneRouter
    /// The prompt templates the settings page edits and the popup lists. Built here
    /// rather than in `ContentView` for the same reason `router` is: ⌘P and the app
    /// menu item are declared in the scene's `commands`, which cannot reach a view's
    /// `@State`, so the store they read has to live above the window.
    @State private var promptTemplates = PromptTemplateStore()
    /// Whether the prompt-template popup is up. Owned here for the same reason
    /// `promptTemplates` is: ⌘P and the app-menu item that flip it are declared in
    /// `commands` below, which cannot reach a view's `@State`.
    @State private var promptTemplatePresentation = PromptTemplatePresentation()
    /// The window's own sentence and question for its one alert. Owned here rather than
    /// by `ContentView` because Quit and Stop Server, declared in `commands`, says a
    /// refused stop in it. See `WindowNotice`.
    @State private var windowNotice = WindowNotice()

    /// The main window's scene id, shared by the three places that reopen or focus it.
    /// A literal repeated per site fails silently at runtime when one of them is
    /// mistyped: `openWindow` finds no scene and nothing happens.
    static let mainWindowID = "main"

    init() {
        // Every pane holds descriptors (its bridge, its helper's socket, its link), and
        // a process launched from the Finder may hold only 256. The server raises its
        // own limit.
        DescriptorLimit.raise()
        // The server's two sockets, named from the settings directory as the server
        // names them. Nothing is launched or probed here: the window's `task` does that
        // (`ServerRuntime.start`).
        let server = ServerRuntime()
        _runtime = State(wrappedValue: server)
        // The local section's store before the stack, which reads the server's setup
        // error from its `settings`. An empty path is one that could not be named,
        // which the store finds unreachable.
        let local = WorkspaceStore.local(path: {
            let path = server.endpoints.control
            return path.isEmpty ? nil : path
        })
        _localWorkspaces = State(wrappedValue: local)
        // Before the stack, which builds the remote panes on it.
        let connections = RemoteConnectionsStore()
        let stack = TerminalStack(streamPath: server.endpoints.stream,
                                  coreSetupError: {
                                      // Nothing of a server that is gone: its stale error
                                      // would hide the pane's `serverGone`.
                                      local.state == .connected
                                          ? local.settings?.server?.setupError : nil
                                  },
                                  remoteConnections: connections)
        _terminals = State(wrappedValue: stack)
        let paneSelection = TerminalSelection()
        let paneRouter = PaneRouter()
        _selection = State(wrappedValue: paneSelection)
        _router = State(wrappedValue: paneRouter)
        // Before any scene exists. See `TerminalSelectionWiring`. The selection names
        // one of the local store's rows.
        TerminalSelectionWiring.connect(selection: paneSelection, router: paneRouter, local: local)
        // Converted in the closure, so the sender compares profiles, not their wire form.
        let configuration = stack.configuration
        let sender = TerminalProfileSender(current: { configuration.terminalProfile },
                                           send: { try await local.setTerminalProfile($0.settings) })
        configuration.onProfileChanged = { [weak sender] _ in sender?.changed() }
        _profileSender = State(wrappedValue: sender)
        // The window's own settings, in a file of their own (`frontend`), which the
        // core neither reads nor writes.
        _preferences = State(wrappedValue: UIPreferences(file: FrontendSettingsFile()))
        _remoteConnections = State(wrappedValue: connections)
        _remoteWorkspaces = State(wrappedValue: WorkspaceStoresController(connections: connections))
    }

    var body: some Scene {
        Window("Wietty", id: Self.mainWindowID) {
            ContentView(runtime: runtime, selection: selection,
                        preferences: preferences, terminals: terminals,
                        remoteConnections: remoteConnections, remoteWorkspaces: remoteWorkspaces,
                        localWorkspaces: localWorkspaces, localRequests: localRequests, bells: bells, router: router, promptTemplates: promptTemplates,
                        promptTemplatePresentation: promptTemplatePresentation,
                        windowNotice: windowNotice)
                .preferredColorScheme(.dark)
                .updateAlerts(updates)
                .task {
                    await updates.checkForUpdates(userInitiated: false)
                    await updates.runPeriodicChecks()
                }
                .task { await TerminalProfileSender.follow(localWorkspaces, with: profileSender) }
        }
        .windowStyle(.hiddenTitleBar)
        // Wide enough for both halves: 300 points would be narrower than their own
        // minimums (240 and 480) and would open clamped to the smallest terminal the
        // pane allows. Only the default: a window the user has already sized keeps
        // its saved frame.
        .defaultSize(width: 1100, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    Task { await updates.checkForUpdates(userInitiated: true) }
                }
            }
            SettingsCommand(router: router)
            // Declared between Settings and Group, and anchored `after: .appSettings`
            // like Group, so SwiftUI stacks the three same-anchor groups in this
            // order: the item lands between them, where the issue's menu shows it.
            PromptTemplatesCommand(presentation: promptTemplatePresentation)
            GroupCommand(store: localWorkspaces, requests: localRequests)
            QuitAndStopCommand(store: localWorkspaces, runtime: runtime, notice: windowNotice)
        }
        // No `Settings` scene. There is one window, and settings is one of the things
        // its pane can show, so a second window would be the only part of the app that
        // opened one.
    }
}

/// The app menu's Settings item, which puts the panel in the window's pane rather
/// than opening a window.
///
/// A `Commands` type of its own so it can read `openWindow` from the environment. An
/// `App` can hold `@Environment`, so that is not the constraint; a `Commands` value
/// is simply the smallest thing that can, and it keeps the scene declaration above
/// down to one line.
struct SettingsCommand: Commands {
    let router: PaneRouter
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Replacing rather than adding: removing the `Settings` scene took the
        // standard item with it, and this is the placement it had, so the item stays
        // where a Mac user looks for it and keeps ⌘, to itself.
        CommandGroup(replacing: .appSettings) {
            // Shows rather than toggles, unlike the gear. ⌘, is how a Mac opens
            // settings, and a second press closing them again is not what the rest of
            // the system does. The gear is the toggle, and it is the one on screen
            // while the panel is up.
            Button("Settings…") {
                // `openWindow` focuses the window whether or not this process was
                // already running, the same way a tapped bell notification gets back
                // to it. Not for reopening a window closed while the app runs: there
                // is one `Window` scene and no app delegate, so closing it quits the
                // app (established by experiment during issue #84).
                openWindow(id: WiettyApp.mainWindowID)
                NSApp.activate()
                router.show(.settings)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}

/// The app menu's "Prompt templates" item and its ⌘P, which open the picker over the
/// window's pane.
///
/// A `Commands` type of its own, like `SettingsCommand`, so it can read `openWindow`
/// and hold the app-owned presentation flag: the item is declared in `commands`, which
/// cannot reach a view's `@State`, so the flag it flips lives above the window. Opening
/// reuses the same reopen-then-activate the Settings item does, because the popup is a
/// sheet on the main window and there has to be a main window to put it on.
struct PromptTemplatesCommand: Commands {
    let presentation: PromptTemplatePresentation
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            Button("Prompt templates") {
                openWindow(id: WiettyApp.mainWindowID)
                NSApp.activate()
                presentation.show()
            }
            .keyboardShortcut("p", modifiers: .command)
        }
    }
}

/// The app menu's "Quit and Stop Server" (⌥⌘Q): stops this Mac's server, then quits.
/// Plain ⌘Q ("Quit Wietty") stays the system's and closes the window only, leaving the
/// server running.
///
/// Placed `before: .appTermination`, the group of the system's Quit item, which it
/// does not replace, so it sits just above "Quit Wietty". `ServerControl.stopAndQuit`
/// does the work: `server.stop` on the local store, a wait of at most two seconds for
/// the server's socket to go, then the ordinary quit (`NSApp.terminate`), so the panes'
/// teardown still runs. With no server to stop it is a plain quit; a refusal is said in
/// the window's alert and the app stays. Disabled while a stop or a restart runs.
struct QuitAndStopCommand: Commands {
    let store: WorkspaceStore
    let runtime: ServerRuntime
    /// Where a refusal is said.
    let notice: WindowNotice

    var body: some Commands {
        CommandGroup(before: .appTermination) {
            Button("Quit and Stop Server") {
                let control = ServerControl(store: store, runtime: runtime)
                let notice = notice
                Task {
                    await control.stopAndQuit(say: { notice.serverFailed($0) },
                                              terminate: { NSApp.terminate(nil) })
                }
            }
            .keyboardShortcut("q", modifiers: [.command, .option])
            // While a stop or a restart is under way (`ServerRuntime.isControlling`).
            .disabled(runtime.isControlling)
        }
    }
}

/// The app menu's Group submenu: this Mac's groups, from the local section's store,
/// with the selected one checked. Choosing one sends `group.select` on that store, so
/// it is the same selection the local section's header picker shows and every client
/// of this Mac shares (D3). "All" selects none.
///
/// A `Commands` type of its own, like `SettingsCommand`, so it can hold the app-owned
/// store: a submenu declared in `.commands` cannot reach a view's `@State`. Its body
/// re-reads the observable store, so a group made in any section's sheet, or by
/// another client, appears here without a relaunch.
struct GroupCommand: Commands {
    let store: WorkspaceStore
    /// The local section's, where a failed selection is said.
    let requests: SectionRequests

    var body: some Commands {
        // After the Settings item, where the issue's menu shows it. The submenu is
        // present even with no groups yet: it then offers only "All".
        CommandGroup(after: .appSettings) {
            Menu("Group") {
                ForEach(Self.items(of: store)) { item in
                    Button {
                        Self.select(item.id, on: store, requests: requests)
                    } label: {
                        // The checkmark marks the selected group. Driven by the tested
                        // `isSelected` rather than a second comparison here.
                        if item.isSelected {
                            Label(item.title, systemImage: "checkmark")
                        } else {
                            Text(item.title)
                        }
                    }
                }
            }
        }
    }

    /// "All", then the store's groups in the server's order. Only "All" while the
    /// store is not connected (it keeps the last groups of a server that is gone) and
    /// while it has no `groups` part (before the first one arrives).
    @MainActor
    static func items(of store: WorkspaceStore) -> [WorkspaceGroupMenuItem] {
        guard store.state == .connected else {
            return WorkspaceGroupMenu.items(groups: [], selected: nil)
        }
        return WorkspaceGroupMenu.items(groups: store.groups?.groups ?? [],
                                        selected: store.groups?.selected)
    }

    /// Selects `group` on the store, or All for nil: one request, nothing drawn
    /// ahead of the state that answers it.
    @MainActor
    @discardableResult
    static func select(_ group: UUID?, on store: WorkspaceStore, requests: SectionRequests) -> Task<Void, Never> {
        WorkspaceManagement(store: store, requests: requests).selectGroup(group)
    }
}
