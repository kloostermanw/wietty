import Foundation
import Observation
import WiettyCore
import WiettyShared

/// Which terminal a bell notification is about, and therefore what tapping it
/// should show.
///
/// One shape for every terminal: the row's address (`RowAddress`), which is what the
/// pane's selection is too. A tap then selects what the notification names, with
/// nothing to translate, for a row of this Mac and for a row of another.
///
/// The row's id rather than its session id, which is deliberate on both halves of
/// the job: the row id survives a restart that mints a new session, so a tap still
/// reaches the right row, and for a row of this Mac it is also the key
/// `ProjectStore.attention` uses, so withdrawing a notification when the row is
/// visited needs no lookup that a removed row could fail. The section is part of
/// the address because two Macs can have a row with the same id.
///
/// What a notification carries on disk keeps the two forms it had (`userInfo`), so
/// one posted by an earlier build still decodes.
struct BellTarget: Equatable, Hashable {
    let row: RowAddress

    init(_ row: RowAddress) {
        self.row = row
    }

    /// The target for a row of this Mac.
    static func local(refId: UUID) -> BellTarget {
        BellTarget(RowAddress(source: .local, terminal: refId))
    }

    /// The target for a row of another Mac.
    static func remote(connection: UUID, terminal: UUID) -> BellTarget {
        BellTarget(RowAddress(source: .connection(connection), terminal: terminal))
    }

    /// The notification's identifier, stable per target so a second bell from one
    /// terminal replaces its notification instead of stacking another copy.
    var notificationIdentifier: String {
        switch row.source {
        case .local:
            return "bell.local.\(row.terminal.uuidString)"
        case .connection(let connection):
            return "bell.remote.\(connection.uuidString).\(row.terminal.uuidString)"
        }
    }

    // MARK: - Carried in the notification

    private enum Key {
        static let kind = "wietty.bell.kind"
        /// The id of a row of this Mac.
        static let ref = "wietty.bell.ref"
        static let connection = "wietty.bell.connection"
        /// The id of a row of another Mac. Notifications of a build that addressed a
        /// remote terminal by its session carry `wietty.bell.session` in its place,
        /// and do not decode.
        static let terminal = "wietty.bell.terminal"
    }

    /// Everything needed to route a tap, as strings.
    ///
    /// A notification's `userInfo` is handed back by the system after an app
    /// relaunch, so what goes in has to survive being written to disk and read by a
    /// later build. Strings and nothing else, for that reason.
    var userInfo: [String: String] {
        switch row.source {
        case .local:
            return [Key.kind: "local", Key.ref: row.terminal.uuidString]
        case .connection(let connection):
            return [Key.kind: "remote",
                    Key.connection: connection.uuidString,
                    Key.terminal: row.terminal.uuidString]
        }
    }

    /// The reverse, and nil for anything that does not decode: a notification left
    /// over from an older build, or one belonging to some other feature entirely.
    /// Nil has to mean "ignore this tap", never a crash and never a wrong target.
    init?(userInfo: [AnyHashable: Any]) {
        switch userInfo[Key.kind] as? String {
        case "local":
            guard let raw = userInfo[Key.ref] as? String, let id = UUID(uuidString: raw) else { return nil }
            self = .local(refId: id)
        case "remote":
            guard let rawConnection = userInfo[Key.connection] as? String,
                  let connectionId = UUID(uuidString: rawConnection),
                  let rawTerminal = userInfo[Key.terminal] as? String,
                  let terminal = UUID(uuidString: rawTerminal) else { return nil }
            self = .remote(connection: connectionId, terminal: terminal)
        default:
            return nil
        }
    }
}

/// One notification from a terminal, ready to hand to the notification centre.
/// Either a bell, which carries only that it rang, or a message a process sent
/// with `OSC 9` or `OSC 777`.
///
/// Built here rather than at the call site so what the banner says is asserted in
/// tests instead of only being visible when something rings.
struct BellNotification: Equatable {
    let target: BellTarget
    let title: String
    let subtitle: String
    let body: String
    /// What it plays, from `UIPreferences.bellSound`. Carried on the value rather
    /// than read inside the sink, so the sink stays the untestable part and the
    /// preference reaching a banner is something a test can see.
    let sound: BellSound

    var identifier: String { target.notificationIdentifier }

    /// The banner for one event of a section's store, or nil for an event that posts
    /// none: `attention_cleared` and `show_terminal`, and an event for a row that no
    /// workspace of `workspaces` has. The state comes before the event it is about
    /// (`docs/remote-access.md`, "The control channel"), so a row that is not there
    /// was closed, and there is nothing to name.
    ///
    /// The row is named by its `label` on the wire, which carries a live title when
    /// the terminal has one, under its workspace's name. A row of another Mac gets
    /// the same banner as a row of this Mac, and also says which Mac: the subtitle is
    /// the terminal "on" it, or the Mac's name alone when the terminal is the title
    /// already (a bell, or a message with no title of its own).
    ///
    /// Whether to post it at all is not decided here (`BellAlert`).
    ///
    /// - Parameter connectionName: the connection's name for a row of another Mac.
    ///   Nil falls back to "Remote" rather than dropping the banner: a connection
    ///   being edited at that instant is no reason to stay silent. Unused for `.local`.
    static func forEvent(_ event: ControlEvent, from source: SectionSource, workspaces: [Workspace],
                         connectionName: String?, sound: BellSound) -> BellNotification? {
        guard let found = SelectedRow.find(event.terminal, in: workspaces) else { return nil }
        let place = Place(terminal: "\(found.workspace.name) / \(found.row.label)",
                          target: BellTarget(RowAddress(source: source, terminal: event.terminal)),
                          mac: source == .local ? nil : (connectionName ?? "Remote"))
        switch event {
        case .bell:
            return place.banner(title: "", body: Self.body, sound: sound)
        case let .notification(_, title, body):
            return place.banner(title: title, body: body, sound: sound)
        case let .programStatus(_, status):
            // The program's own label on top (the status's title, else the program's
            // name), and its message as the body, or the state in words when it sent
            // none.
            return place.banner(title: status.title ?? status.app ?? "",
                                body: status.msg ?? status.stateDescription, sound: sound)
        case .attentionCleared, .showTerminal:
            return nil
        }
    }

    /// Where a banner comes from: the terminal, what a tap selects, and the Mac when
    /// it is another one.
    private struct Place {
        let terminal: String
        let target: BellTarget
        let mac: String?

        /// macOS puts the app's own name above the banner, so the title does not
        /// repeat it. A title the program gave goes on top, because it is what it
        /// wanted read, and the terminal goes underneath, because with two agents
        /// running "Waiting for input" says nothing about which one. With no title
        /// (a bell, or `OSC 9;text`) the terminal moves up into the title and the
        /// subtitle is empty rather than repeated: an empty subtitle closes the gap.
        /// Another Mac's name goes in the subtitle, since "which Mac" is the first
        /// thing to know about a banner that is otherwise like a local one.
        func banner(title: String, body: String, sound: BellSound) -> BellNotification {
            let subtitle: String
            switch (title.isEmpty, mac) {
            case (true, nil): subtitle = ""
            case (true, let mac?): subtitle = mac
            case (false, nil): subtitle = terminal
            case (false, let mac?): subtitle = "\(terminal) on \(mac)"
            }
            return BellNotification(target: target, title: title.isEmpty ? terminal : title,
                                    subtitle: subtitle, body: body, sound: sound)
        }
    }

    /// The one the Test button in Settings posts, so the whole path (permission,
    /// centre, banner, sound) can be checked without waiting for a real bell.
    ///
    /// Its target is a random row id, which matches no row: tapping it reopens the
    /// window and finds nothing to activate, which is the right amount of nothing
    /// for a test banner, and a fresh id per press means two presses do not replace
    /// each other.
    static func test(sound: BellSound = .systemDefault) -> BellNotification {
        BellNotification(target: .local(refId: UUID()),
                         title: "Wietty",
                         subtitle: "",
                         body: "This is what a notification from a terminal looks like.",
                         sound: sound)
    }

    /// Deliberately plain. All a bell carries is that it rang; anything more
    /// specific ("waiting for input") would be a guess about a program we only
    /// received one byte from.
    private static let body = "Rang the bell."
}

/// Whether a bell is worth interrupting for.
///
/// Separate from the notification itself so the rule can be stated once and
/// asserted, rather than living inline in a closure in `ContentView`.
enum BellAlert {
    /// Nothing is posted about a terminal the user is already looking at, which
    /// means this app is frontmost and its pane is showing that exact terminal.
    ///
    /// Answerable because the terminal is inside this window: what is on screen is
    /// a fact the app owns.
    static func shouldPost(appIsFrontmost: Bool, terminalIsOnScreen: Bool) -> Bool {
        !(appIsFrontmost && terminalIsOnScreen)
    }
}

/// What tapping a notification does.
enum BellTap {
    /// The row of another Mac to select, or nil to select nothing: the connection
    /// has no store (it was removed), or no workspace of its state has the row any
    /// more (it was closed). The row is selected by its address, so one that was
    /// restarted since the bell is shown with the session it has now.
    ///
    /// - Parameter workspaces: the state of the row's connection, or nil when the
    ///   connection has no store.
    static func selection(for row: RowAddress, workspaces: [Workspace]?) -> RowAddress? {
        guard let workspaces, SelectedRow.find(row.terminal, in: workspaces) != nil else { return nil }
        return row
    }

    /// The row of this Mac a tap activates, as a click on it would, or nil to do
    /// nothing: the row is gone. Asked when the tap is carried out, which is after
    /// the local store's first state (`firstState(of:)`) and after any action it had
    /// to wait for, so a row that action closed is nothing to activate and nothing to
    /// report.
    ///
    /// - Parameter workspaces: the local store's state. Empty when the store could
    ///   not connect, which finds nothing.
    static func local(_ terminal: UUID, workspaces: [Workspace]) -> (row: TerminalRow, workspace: Workspace)? {
        SelectedRow.find(terminal, in: workspaces)
    }

    /// Whether a state of the local store ends a tap's wait: the store has had its
    /// first state (`connected`), or says it cannot connect. Only `connecting` waits.
    static func endsWait(_ state: WorkspaceStoreState) -> Bool {
        state != .connecting
    }

    /// Returns once the local store has had its first state, or says it cannot
    /// connect (`endsWait`). A tap can launch the app, and is then handled before the
    /// store has received anything; the row it names is looked up after this.
    ///
    /// Not a poll: the store's `state` is observed, and the wait is woken by its next
    /// change and looks again, until a state ends it.
    @MainActor
    static func firstState(of store: WorkspaceStore) async {
        while !endsWait(store.state) {
            await withCheckedContinuation { (woken: CheckedContinuation<Void, Never>) in
                // Registered in the same turn as the look above, so no change can
                // fall between the two. `onChange` is called once, before the change.
                withObservationTracking {
                    _ = store.state
                } onChange: {
                    woken.resume()
                }
            }
        }
    }

    /// Whether a failed activation that a tap made is said. Not when the row was
    /// not found: it was closed between the look above and the core's own, the
    /// notification outlived its row, and that is no news to whoever tapped it. A
    /// click on a card says it, since the card was there to be clicked.
    static func reports(_ error: any Error) -> Bool {
        (error as? ControlError)?.code != ControlErrorCode.notFound
    }
}
