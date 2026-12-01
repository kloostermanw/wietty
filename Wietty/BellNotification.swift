import Foundation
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
    /// What it plays, from `ProjectStore.bellSound`. Carried on the value rather
    /// than read inside the sink, so the sink stays the untestable part and the
    /// preference reaching a banner is something a test can see.
    let sound: BellSound

    var identifier: String { target.notificationIdentifier }

    /// macOS puts the app's own name above the banner, so the title does not repeat
    /// it and instead says which terminal of which workspace rang, which is the
    /// thing that tells two agents apart.
    static func local(workspace: String, label: String, refId: UUID,
                      sound: BellSound = .systemDefault) -> BellNotification {
        BellNotification(target: .local(refId: refId),
                         title: "\(workspace) / \(label)",
                         subtitle: "",
                         body: Self.body,
                         sound: sound)
    }

    /// A notification a process asked for, with the words it supplied.
    ///
    /// The process's own title goes on top, because it is the thing it wanted read,
    /// and the terminal it came from goes underneath, because with two agents
    /// running "Waiting for input" says nothing about which one. A process that sent
    /// no title (`OSC 9;text`) leaves nothing to put on top, so the terminal moves up
    /// into the title and the subtitle is empty rather than blank: an empty subtitle
    /// closes the gap, a repeated one wastes the line.
    static func sent(workspace: String, label: String, refId: UUID,
                     title: String, body: String,
                     sound: BellSound = .systemDefault) -> BellNotification {
        let terminal = "\(workspace) / \(label)"
        return BellNotification(target: .local(refId: refId),
                                title: title.isEmpty ? terminal : title,
                                subtitle: title.isEmpty ? "" : terminal,
                                body: body,
                                sound: sound)
    }

    /// A program's status (`OSC 7501`) that has just become something to come back
    /// for: waiting on the user, finished, or failed.
    ///
    /// Laid out as a sent message is, because it is one: the program's own label on
    /// top (the record's title, else the program's name), the terminal underneath,
    /// and the program's message as the body, or the state in words when it sent
    /// none.
    static func programStatus(workspace: String, label: String, refId: UUID,
                              record: ProgramStatusRecord,
                              sound: BellSound = .systemDefault) -> BellNotification {
        sent(workspace: workspace, label: label, refId: refId,
             title: record.title ?? record.app ?? "",
             body: record.msg ?? record.stateDescription,
             sound: sound)
    }

    /// The connection's name goes in the subtitle, because a remote bell is
    /// otherwise indistinguishable from a local one and "which Mac" is the first
    /// thing you need to know.
    static func remote(connection: String, workspace: String, label: String,
                       row: RowAddress,
                       sound: BellSound = .systemDefault) -> BellNotification {
        BellNotification(target: BellTarget(row),
                         title: "\(workspace) / \(label)",
                         subtitle: connection,
                         body: Self.body,
                         sound: sound)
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
    /// any action it had to wait for, so a row that action closed is nothing to
    /// activate and nothing to report.
    ///
    /// - Parameter known: the row's workspace as the core has it now, its id and
    ///   its name, or nil when the core has no such row (`ProjectStore.session`).
    ///   The core is asked because a notification can be tapped before the local
    ///   store has a state at all: a tap can launch the app.
    /// - Parameter workspaces: the local store's state. The row as it has it, or,
    ///   when no state has carried it yet, a row that says only which one
    ///   (`LocalRows.unseen`): that one is activated first and shown when that has
    ///   answered.
    static func local(_ terminal: UUID, known: (workspace: UUID, name: String)?,
                      workspaces: [Workspace]) -> (row: TerminalRow, workspace: Workspace)? {
        guard let known else { return nil }
        return SelectedRow.find(terminal, in: workspaces)
            ?? LocalRows.unseen(terminal, workspace: known.workspace, name: known.name)
    }

    /// Whether a failed activation that a tap made is said. Not when the row was
    /// not found: it was closed between the look above and the core's own, the
    /// notification outlived its row, and that is no news to whoever tapped it. A
    /// click on a card says it, since the card was there to be clicked.
    static func reports(_ error: any Error) -> Bool {
        (error as? ControlError)?.code != ControlErrorCode.notFound
    }
}
