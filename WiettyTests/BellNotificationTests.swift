import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// What a bell notification carries, and what tapping it routes to.
@Suite struct BellTargetTests {
    private let connection = UUID()

    @Test func aLocalTargetSurvivesTheRoundTrip() throws {
        let refId = UUID()
        let target = BellTarget.local(refId: refId)
        #expect(BellTarget(userInfo: target.userInfo) == target)
    }

    @Test func aRemoteTargetSurvivesTheRoundTrip() throws {
        let target = BellTarget.remote(connection: connection, terminal: UUID())
        #expect(BellTarget(userInfo: target.userInfo) == target)
    }

    /// The tap arrives from the system, with whatever was written when the
    /// notification was posted, possibly by an older build. Anything that does not
    /// decode has to be ignored rather than guessed at, because guessing means
    /// activating the wrong terminal.
    @Test func nonsenseDecodesToNothing() {
        #expect(BellTarget(userInfo: [:]) == nil)
        #expect(BellTarget(userInfo: ["wietty.bell.kind": "sideways"]) == nil)
        // Local, with no row id.
        #expect(BellTarget(userInfo: ["wietty.bell.kind": "local"]) == nil)
        // Local, with something that is not a uuid.
        #expect(BellTarget(userInfo: ["wietty.bell.kind": "local",
                                      "wietty.bell.ref": "not-a-uuid"]) == nil)
        // Remote, missing the connection.
        #expect(BellTarget(userInfo: ["wietty.bell.kind": "remote",
                                      "wietty.bell.terminal": UUID().uuidString]) == nil)
        // Remote, missing the row.
        #expect(BellTarget(userInfo: ["wietty.bell.kind": "remote",
                                      "wietty.bell.connection": connection.uuidString]) == nil)
        // Remote, with a row id that is not a uuid.
        #expect(BellTarget(userInfo: ["wietty.bell.kind": "remote",
                                      "wietty.bell.connection": connection.uuidString,
                                      "wietty.bell.terminal": "%3"]) == nil)
    }

    /// A build before selection by row addressed a remote terminal by its session.
    /// Its notifications can still be in Notification Center, and a tap on one is
    /// ignored: a session says nothing about which row it was.
    @Test func aRemoteNotificationOfABuildThatNamedASessionDecodesToNothing() {
        #expect(BellTarget(userInfo: ["wietty.bell.kind": "remote",
                                      "wietty.bell.connection": connection.uuidString,
                                      "wietty.bell.session": "%3"]) == nil)
    }

    /// A target is a row's address, of whichever Mac: the row keeps it through a
    /// restart, so the notification of a row that got another session since is still
    /// that row's, and a tap selects exactly what the target names.
    @Test func aTargetIsTheRowsAddress() {
        let terminal = UUID()
        #expect(BellTarget.remote(connection: connection, terminal: terminal).row
                == RowAddress(source: .connection(connection), terminal: terminal))
        #expect(BellTarget.local(refId: terminal).row == RowAddress(source: .local, terminal: terminal))
        #expect(BellTarget(.local(terminal)) == .local(refId: terminal))
    }

    /// One shape for both, and each still written as it was, so a notification an
    /// earlier build posted decodes: a row of this Mac as `local` with its id, a row
    /// of another Mac as `remote` with the connection and the row.
    @Test func whatANotificationCarriesIsWhatItCarriedBefore() {
        let terminal = UUID()
        #expect(BellTarget.local(refId: terminal).userInfo
                == ["wietty.bell.kind": "local", "wietty.bell.ref": terminal.uuidString])
        #expect(BellTarget.remote(connection: connection, terminal: terminal).userInfo
                == ["wietty.bell.kind": "remote", "wietty.bell.connection": connection.uuidString,
                    "wietty.bell.terminal": terminal.uuidString])
        #expect(BellTarget.local(refId: terminal).notificationIdentifier
                == "bell.local.\(terminal.uuidString)")
        #expect(BellTarget.remote(connection: connection, terminal: terminal).notificationIdentifier
                == "bell.remote.\(connection.uuidString).\(terminal.uuidString)")
    }

    /// A row of this Mac and a row of another with the same id are two targets.
    @Test func theSameIdOnThisMacAndOnAnotherAreTwoTargets() {
        let terminal = UUID()
        let mine = BellTarget.local(refId: terminal)
        let theirs = BellTarget.remote(connection: connection, terminal: terminal)
        #expect(mine != theirs)
        #expect(mine.notificationIdentifier != theirs.notificationIdentifier)
        #expect(BellTarget(userInfo: mine.userInfo) == mine)
        #expect(BellTarget(userInfo: theirs.userInfo) == theirs)
    }

    /// The identifier is what makes a second bell replace the first rather than
    /// stack another copy, so it has to be the same for one terminal and different
    /// for any other.
    @Test func theIdentifierIsStablePerTerminalAndUniqueBetweenThem() {
        let refId = UUID()
        #expect(BellTarget.local(refId: refId).notificationIdentifier
                == BellTarget.local(refId: refId).notificationIdentifier)
        #expect(BellTarget.local(refId: refId).notificationIdentifier
                != BellTarget.local(refId: UUID()).notificationIdentifier)

        let terminal = UUID()
        let remote = BellTarget.remote(connection: connection, terminal: terminal)
        #expect(remote.notificationIdentifier
                == BellTarget.remote(connection: connection, terminal: terminal).notificationIdentifier)
        #expect(remote.notificationIdentifier
                != BellTarget.remote(connection: connection, terminal: UUID()).notificationIdentifier)
        // The same row id on another Mac is another terminal.
        #expect(remote.notificationIdentifier
                != BellTarget.remote(connection: UUID(), terminal: terminal).notificationIdentifier)
    }
}

/// The words in the banner, for each event that posts one (`BellNotification.forEvent`).
@Suite struct BellNotificationContentTests {
    private let terminal = UUID()
    private let connection = UUID()

    /// One workspace with the row the events are about. The label is the row's
    /// `label` on the wire, which carries a live title when there is one.
    private func state(label: String = "Claude Code", workspace: String = "Wietty") -> [Workspace] {
        [Workspace(id: UUID(), name: workspace, terminals: [
            TerminalRow(id: terminal, session: "gt:s", label: label, kind: RowKind.claude,
                        running: true, exited: false, needsAttention: true),
        ])]
    }

    private func local(_ event: ControlEvent, label: String = "Claude Code", workspace: String = "Wietty",
                       sound: BellSound = .systemDefault) -> BellNotification? {
        BellNotification.forEvent(event, from: .local, workspaces: state(label: label, workspace: workspace),
                                  connectionName: nil, sound: sound)
    }

    private func remote(_ event: ControlEvent, name: String? = "mac-mini") -> BellNotification? {
        BellNotification.forEvent(event, from: .connection(connection),
                                  workspaces: state(label: "Claude Code", workspace: "api"),
                                  connectionName: name, sound: .systemDefault)
    }

    @Test func aLocalBellNamesTheWorkspaceAndTheRow() throws {
        let notification = try #require(local(.bell(terminal: terminal)))
        #expect(notification.title == "Wietty / Claude Code")
        // macOS already puts the app's name above the banner, so nothing here repeats
        // it, and there is no second Mac to name.
        #expect(notification.subtitle == "")
        #expect(notification.body == "Rang the bell.")
        #expect(notification.target == .local(refId: terminal))
        #expect(notification.identifier == BellTarget.local(refId: terminal).notificationIdentifier)
    }

    /// A notification a process sent says what the process wanted said, with the
    /// terminal underneath: with two agents running, "Waiting for input" on its own
    /// does not say which one.
    @Test func aSentNotificationLeadsWithTheProcessesOwnTitle() throws {
        let notification = try #require(local(.notification(terminal: terminal, title: "Claude",
                                                             body: "Waiting for input")))
        #expect(notification.title == "Claude")
        #expect(notification.subtitle == "Wietty / Claude Code")
        #expect(notification.body == "Waiting for input")
        // The same target a bell from that row has, so the newer banner replaces the
        // older one rather than the two stacking.
        #expect(notification.target == .local(refId: terminal))
    }

    /// `OSC 9;text` carries a body and no title, so the terminal moves up into the
    /// title rather than leaving it empty. A blank subtitle line is what
    /// `ContentUnavailableView` taught us to avoid, and the same holds in a banner.
    @Test func aSentNotificationWithoutATitleNamesTheTerminalInstead() throws {
        let notification = try #require(local(.notification(terminal: terminal, title: "",
                                                             body: "Waiting for input")))
        #expect(notification.title == "Wietty / Claude Code")
        #expect(notification.subtitle == "")
        #expect(notification.body == "Waiting for input")
    }

    /// A program status banner (`OSC 7501`) leads with what the program called the
    /// work, and says which terminal underneath, the same layout a sent message has.
    @Test func aProgramStatusBannerLeadsWithTheProgramsOwnTitle() throws {
        let status = ProgramStatus(state: .blocked, kind: .permission, app: "claude-code",
                                   title: "Fix the parser", msg: "Allow Bash: make test?")
        let notification = try #require(local(.programStatus(terminal: terminal, status: status),
                                              label: "Claude 1", sound: .named("Ping")))
        #expect(notification.title == "Fix the parser")
        #expect(notification.subtitle == "Wietty / Claude 1")
        #expect(notification.body == "Allow Bash: make test?")
        #expect(notification.target == .local(refId: terminal))
        #expect(notification.sound == .named("Ping"))
    }

    @Test func aProgramStatusBannerWithoutATitleLeadsWithTheApp() throws {
        let status = ProgramStatus(state: .done, app: "brew", msg: "Upgraded 12 packages")
        let notification = try #require(local(.programStatus(terminal: terminal, status: status),
                                              label: "Terminal 1"))
        #expect(notification.title == "brew")
        #expect(notification.subtitle == "Wietty / Terminal 1")
    }

    /// A program may send nothing but its state, and an empty banner says less than
    /// none, so the state is put into words.
    @Test func aProgramStatusBannerWithoutWordsSaysWhatTheStateMeans() {
        func body(_ status: ProgramStatus) -> String? {
            local(.programStatus(terminal: terminal, status: status))?.body
        }
        #expect(body(ProgramStatus(state: .blocked)) == "Waiting on you")
        #expect(body(ProgramStatus(state: .blocked, kind: .permission)) == "Waiting for your permission")
        #expect(body(ProgramStatus(state: .blocked, kind: .question)) == "Waiting for your answer")
        #expect(body(ProgramStatus(state: .blocked, kind: .auth)) == "Waiting for you to sign in")
        #expect(body(ProgramStatus(state: .done)) == "Finished")
        #expect(body(ProgramStatus(state: .error)) == "Failed")
    }

    @Test func aProgramStatusBannerWithNothingToLeadWithNamesTheTerminal() throws {
        let notification = try #require(local(.programStatus(terminal: terminal,
                                                             status: ProgramStatus(state: .error)),
                                              label: "Terminal 1"))
        #expect(notification.title == "Wietty / Terminal 1")
        #expect(notification.subtitle == "")
        #expect(notification.body == "Failed")
    }

    /// The chosen sound rides on the notification rather than being read inside the
    /// sink, so it is the one thing about the preference that reaches a test.
    @Test func theChosenSoundIsCarried() {
        #expect(local(.bell(terminal: terminal), sound: .silent)?.sound == .silent)
        #expect(local(.notification(terminal: terminal, title: "t", body: "b"),
                      sound: .named("Ping"))?.sound == .named("Ping"))
        #expect(local(.bell(terminal: terminal))?.sound == .systemDefault)
    }

    /// The Test button's banner. Its target matches no row on purpose, and it is a
    /// fresh one per press so two presses do not replace each other.
    @Test func theTestNotificationIsSelfExplanatoryAndUnique() {
        let first = BellNotification.test()
        let second = BellNotification.test()
        #expect(!first.body.isEmpty)
        #expect(first.identifier != second.identifier)
    }

    /// A remote bell is otherwise indistinguishable from a local one, and which Mac
    /// rang is the first thing you need.
    @Test func aRemoteBellNamesTheConnectionToo() throws {
        let notification = try #require(remote(.bell(terminal: terminal)))
        #expect(notification.title == "api / Claude Code")
        #expect(notification.subtitle == "mac-mini")
        #expect(notification.body == "Rang the bell.")
        #expect(notification.target == .remote(connection: connection, terminal: terminal))
    }

    /// A message or a status from another Mac has the program's own words, as a
    /// local one has, and says which Mac under the title: the terminal "on" it, or the
    /// Mac alone when the terminal is the title already.
    @Test func aRemoteMessageCarriesTheProgramsWordsAndTheMacsName() throws {
        let sent = try #require(remote(.notification(terminal: terminal, title: "Claude",
                                                     body: "Waiting for input")))
        #expect(sent.title == "Claude")
        #expect(sent.subtitle == "api / Claude Code on mac-mini")
        #expect(sent.body == "Waiting for input")
        #expect(sent.target == .remote(connection: connection, terminal: terminal))

        let untitled = try #require(remote(.notification(terminal: terminal, title: "", body: "Done")))
        #expect(untitled.title == "api / Claude Code")
        #expect(untitled.subtitle == "mac-mini")

        let status = try #require(remote(.programStatus(
            terminal: terminal, status: ProgramStatus(state: .blocked, kind: .question, app: "claude"))))
        #expect(status.title == "claude")
        #expect(status.subtitle == "api / Claude Code on mac-mini")
        #expect(status.body == "Waiting for your answer")
    }

    /// A connection with no name at that instant (being edited) still posts, under a
    /// word that says it is not this Mac, as it did.
    @Test func aRemoteBellOfAConnectionWithNoNameSaysRemote() {
        #expect(remote(.bell(terminal: terminal), name: nil)?.subtitle == "Remote")
    }

    /// The row and its workspace come from the state, which came first. An event for
    /// a row no state has posts nothing, and two events post no banner at all.
    @Test func eventsThatPostNothing() {
        #expect(BellNotification.forEvent(.bell(terminal: UUID()), from: .local, workspaces: state(),
                                          connectionName: nil, sound: .systemDefault) == nil)
        #expect(local(.attentionCleared(terminal: terminal)) == nil)
        #expect(local(.showTerminal(terminal: terminal)) == nil)
    }
}

/// What tapping a notification does: for a row of another Mac, what it puts in the
/// pane, and for a row of this Mac, which row it activates.
@Suite struct BellTapTests {
    private let connection = UUID()
    private let terminal = UUID()

    private var row: RowAddress { RowAddress(source: .connection(connection), terminal: terminal) }

    private func state(session: String, running: Bool = true) -> [Workspace] {
        [Workspace(id: UUID(), name: "api", terminals: [
            TerminalRow(id: UUID(), session: "other", label: "zsh", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: false),
            TerminalRow(id: terminal, session: session, label: "Claude Code", kind: RowKind.claude,
                        running: running, exited: !running, needsAttention: true),
        ])]
    }

    @Test func aRowThatIsStillThereIsSelected() {
        #expect(BellTap.selection(for: row, workspaces: state(session: "%3")) == row)
    }

    /// The row was restarted between the bell and the tap. It is the same row, and
    /// it is selected: the pane shows the session it has now.
    @Test func aRowThatWasRestartedSinceIsSelectedAsTheSameRow() {
        #expect(BellTap.selection(for: row, workspaces: state(session: "%9")) == row)
    }

    /// A row that stopped is still a row, and its stopped screen offers Restart.
    @Test func aRowThatStoppedSinceIsSelected() {
        #expect(BellTap.selection(for: row, workspaces: state(session: "", running: false)) == row)
    }

    /// A notification outlives the row it is about. A tap after the row was closed
    /// selects nothing, so the pane stays on what it shows.
    @Test func aRowThatIsGoneSelectsNothing() {
        let others = [Workspace(id: UUID(), name: "api", terminals: [
            TerminalRow(id: UUID(), session: "%3", label: "zsh", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: false),
        ])]
        #expect(BellTap.selection(for: row, workspaces: others) == nil)
        #expect(BellTap.selection(for: row, workspaces: []) == nil)
    }

    /// The connection was removed: it has no store, and so no state.
    @Test func aRowOfAConnectionThatIsGoneSelectsNothing() {
        #expect(BellTap.selection(for: row, workspaces: nil) == nil)
    }

    // MARK: A row of this Mac

    /// The row as the local store has it is what the tap activates, as a click on
    /// its card would.
    @Test func aLocalRowThatIsThereIsActivatedAsItIs() throws {
        let found = try #require(BellTap.local(terminal, workspaces: state(session: "%3")))
        #expect(found.row.id == terminal)
        #expect(found.row.session == "%3")
        #expect(RowTap.rule(for: found.row) == .showThenActivate)
    }

    /// A row the local store's state lacks is gone: closed by the action the tap
    /// waited for, or by anyone. Nothing is activated, so nothing can fail as not
    /// found, and nothing is reported.
    @Test func aLocalRowTheStateLacksActivatesNothing() {
        let others = [Workspace(id: UUID(), name: "api", terminals: [
            TerminalRow(id: UUID(), session: "%3", label: "zsh", kind: RowKind.terminal,
                        running: true, exited: false, needsAttention: false),
        ])]
        #expect(BellTap.local(terminal, workspaces: others) == nil)
        #expect(BellTap.local(terminal, workspaces: []) == nil)
    }

    /// Which states of the local store end the wait of a tap: the first state, or
    /// one that says the store cannot connect. Only `connecting` waits.
    @Test func onlyAConnectingStoreKeepsATapWaiting() {
        #expect(!BellTap.endsWait(.connecting))
        #expect(BellTap.endsWait(.connected))
        #expect(BellTap.endsWait(.unreachable))
        #expect(BellTap.endsWait(.unauthorized))
        #expect(BellTap.endsWait(.incompatible(server: 0, client: ControlProtocol.version)))
    }

    /// A tap carried out with a state already there: the wait ends at once, and the
    /// row is looked up in that state.
    @MainActor
    @Test func aTapWithAStateAlreadyThereFindsItsRowInIt() async throws {
        let served = ServedStore()
        await served.connect(state(session: "%3"))
        defer { served.store.stop() }
        await BellTap.firstState(of: served.store)
        let found = try #require(BellTap.local(terminal, workspaces: served.store.workspaces))
        #expect(found.row.session == "%3")
    }

    /// A tap that launched the app comes before the local store has a state. It
    /// waits for the state, and looks the row up in it. The tap began waiting while
    /// the store was connecting, so a tap that looked at once would have found
    /// nothing: finding the row is the proof that it waited.
    @MainActor
    @Test func aTapBeforeAnyStateWaitsForTheFirstAndFindsItsRowInIt() async throws {
        let served = ServedStore()
        served.greet()
        defer { served.store.stop() }
        let terminal = terminal
        let tap = TapProbe()
        let task = Task { @MainActor in
            tap.stateAtStart = served.store.state
            await BellTap.firstState(of: served.store)
            return BellTap.local(terminal, workspaces: served.store.workspaces)?.row.session
        }
        await controlUntil("the tap waiting") { tap.stateAtStart != nil }
        #expect(tap.stateAtStart == .connecting)
        #expect(served.store.workspaces.isEmpty)
        await served.send(state(session: "%3"))
        #expect(await task.value == "%3")
    }

    /// A store that cannot connect ends the wait when it says so, and a tap then
    /// finds no row and does nothing.
    @MainActor
    @Test func aTapEndsItsWaitWhenTheStoreCannotConnect() async {
        let served = ServedStore()
        served.greet()
        defer { served.store.stop() }
        let terminal = terminal
        let tap = TapProbe()
        let task = Task { @MainActor in
            tap.stateAtStart = served.store.state
            await BellTap.firstState(of: served.store)
            return (served.store.state, BellTap.local(terminal, workspaces: served.store.workspaces) == nil)
        }
        await controlUntil("the tap waiting") { tap.stateAtStart != nil }
        #expect(tap.stateAtStart == .connecting)
        served.drop()
        let (state, foundNothing) = await task.value
        #expect(state == .unreachable)
        #expect(foundNothing)
    }

    /// The first state does not have the row: it is gone, and the tap does nothing.
    @MainActor
    @Test func aTapForARowTheFirstStateLacksFindsNothing() async {
        let served = ServedStore()
        served.greet()
        defer { served.store.stop() }
        let terminal = terminal
        let task = Task { @MainActor in
            await BellTap.firstState(of: served.store)
            return BellTap.local(terminal, workspaces: served.store.workspaces) == nil
        }
        let others = [Workspace(id: UUID(), name: "api", terminals: [])]
        await served.send(others)
        #expect(await task.value)
    }

    /// And a row closed in the moment between that look and the core's own answers
    /// `not-found`, which a tap does not say. Every other failure is said.
    @Test func aTapDoesNotSayThatItsRowWasNotFound() {
        #expect(!BellTap.reports(ControlError(code: ControlErrorCode.notFound, message: "No such terminal.")))
        #expect(BellTap.reports(ControlError(code: "failed", message: "no pty left")))
        #expect(BellTap.reports(ControlError(code: "connection-lost", message: "gone")))
        #expect(BellTap.reports(SectionActionFailure.busy))
    }
}

/// Whether a bell is worth interrupting for.
@Suite struct BellAlertTests {
    /// The one case that is suppressed: the app is in front and its pane is already
    /// showing the terminal that rang, so the user is looking at it.
    @Test func aTerminalTheUserIsWatchingIsNotAnnounced() {
        #expect(!BellAlert.shouldPost(appIsFrontmost: true, terminalIsOnScreen: true))
    }

    /// Frontmost is not the same as watched. With the sidebar in front of you, a bell
    /// from another workspace's agent is exactly what you want to be told.
    @Test func everythingElseIsAnnounced() {
        #expect(BellAlert.shouldPost(appIsFrontmost: true, terminalIsOnScreen: false))
        #expect(BellAlert.shouldPost(appIsFrontmost: false, terminalIsOnScreen: true))
        #expect(BellAlert.shouldPost(appIsFrontmost: false, terminalIsOnScreen: false))
    }
}

/// Posting, and the permission it needs.
@MainActor
@Suite struct BellNotifierTests {
    /// Records what a real notification centre would have been asked to do. Shared
    /// with the Settings panel's render tests, which also need a notifier that is
    /// not the real one (`FakeNotificationSink`).
    private typealias FakeSink = FakeNotificationSink
    private typealias SinkRefusal = FakeSinkRefusal

    private func notification(_ label: String = "Claude Code") -> BellNotification {
        BellNotification(target: .local(refId: UUID()), title: "Wietty / \(label)", subtitle: "",
                         body: "Rang the bell.", sound: .systemDefault)
    }

    @Test func anAuthorizedBellIsPosted() async {
        let sink = FakeSink()
        let notifier = BellNotifier(sink: sink)
        let bell = notification()
        await notifier.post(bell)
        #expect(sink.added == [bell])
    }

    /// Denied means silent, forever and without complaint. The 🔔 in the sidebar is
    /// still there, and an alert about a failed notification would be an interruption
    /// complaining about an interruption.
    @Test func aDeniedBellIsDropped() async {
        let sink = FakeSink()
        sink.granted = false
        let notifier = BellNotifier(sink: sink)
        await notifier.post(notification())
        #expect(sink.added.isEmpty)
    }

    /// Permission is asked for once, not once per bell, and a denial is not
    /// re-litigated on every ring.
    @Test func permissionIsAskedForOnce() async {
        let sink = FakeSink()
        let notifier = BellNotifier(sink: sink)
        await notifier.post(notification("one"))
        await notifier.post(notification("two"))
        await notifier.post(notification("three"))
        #expect(sink.authorizationRequests == 1)
        #expect(sink.added.count == 3)
    }

    @Test func aDenialIsNotAskedAgain() async {
        let sink = FakeSink()
        sink.granted = false
        let notifier = BellNotifier(sink: sink)
        await notifier.post(notification("one"))
        await notifier.post(notification("two"))
        #expect(sink.authorizationRequests == 1)
    }

    @Test func withdrawingReachesTheCentre() async {
        let sink = FakeSink()
        let notifier = BellNotifier(sink: sink)
        let bell = notification()
        await notifier.post(bell)
        notifier.withdraw([bell.target])
        #expect(sink.withdrawn == [[bell.identifier]])
    }

    /// Withdrawing must never be what triggers the permission prompt: the first thing
    /// someone who has never had a bell would see is then a request caused by them
    /// clicking a row.
    @Test func withdrawingBeforeAnyBellAsksForNothing() {
        let sink = FakeSink()
        let notifier = BellNotifier(sink: sink)
        notifier.withdraw([.local(refId: UUID())])
        #expect(sink.authorizationRequests == 0)
        #expect(sink.withdrawn.isEmpty)
    }

    @Test func withdrawingNothingDoesNothing() async {
        let sink = FakeSink()
        let notifier = BellNotifier(sink: sink)
        await notifier.post(notification())
        notifier.withdraw([])
        #expect(sink.withdrawn.isEmpty)
    }

    /// A centre that refuses the request is silent on the bell path, the same way a
    /// denial is. This is what a bundle macOS does not consider properly signed gets.
    @Test func aRefusedPostIsSwallowedOnTheBellPath() async {
        let sink = FakeSink()
        sink.addFailure = SinkRefusal()
        let notifier = BellNotifier(sink: sink)
        await notifier.post(notification())
        #expect(sink.added.isEmpty)
    }

    // MARK: - What the settings tab asks

    /// Reading the state must never be what puts the prompt on screen: the tab shows
    /// it whenever it is opened, and a panel that asks for permission because it was
    /// looked at is exactly the prompt the lazy request avoids.
    @Test func readingPermissionAsksForNothing() async {
        let sink = FakeSink()
        sink.status = .notAsked
        let notifier = BellNotifier(sink: sink)
        #expect(await notifier.permission() == .notAsked)
        #expect(sink.authorizationRequests == 0)
    }

    /// And it is read afresh every time, because permission can be taken away in
    /// System Settings while the app runs.
    @Test func permissionIsNotCached() async {
        let sink = FakeSink()
        let notifier = BellNotifier(sink: sink)
        #expect(await notifier.permission() == .granted)
        sink.status = .denied
        #expect(await notifier.permission() == .denied)
        #expect(sink.statusReads == 2)
    }

    /// Permission granted from the tab has to reach the bell path too. Without the
    /// cache being updated, a first bell before the button was pressed would leave
    /// `granted` false and every later bell silent.
    @Test func permissionGrantedFromTheTabUnblocksBells() async {
        let sink = FakeSink()
        sink.granted = false
        let notifier = BellNotifier(sink: sink)
        await notifier.post(notification("before"))
        #expect(sink.added.isEmpty)

        sink.granted = true
        #expect(await notifier.permission() == .granted)
        await notifier.post(notification("after"))
        #expect(sink.added.count == 1)
    }

    @Test func askingFromTheTabPromptsAndReportsTheAnswer() async {
        let sink = FakeSink()
        let notifier = BellNotifier(sink: sink)
        #expect(await notifier.requestPermission() == .decided(.granted))
        #expect(sink.authorizationRequests == 1)
    }

    /// The bug this pair exists for. macOS turns a request from a bundle it does not
    /// accept down in about a millisecond, without showing anyone a prompt, and the
    /// state afterwards is the state before. Reported as a denial, or as another
    /// "not asked yet", the button is indistinguishable from a dead one, which is
    /// exactly what it looked like.
    @Test func aRefusedRequestSaysMacOSTurnedItDown() async {
        let sink = FakeSink()
        sink.requestFailure = SinkRefusal()
        sink.status = .notAsked
        let notifier = BellNotifier(sink: sink)
        #expect(await notifier.requestPermission()
                == .failed(reason: "Notifications are not allowed for this application"))
    }

    /// And a denial still reads as a denial rather than as a failure: one is the
    /// user's answer and the other is the request never reaching them.
    @Test func aDenialIsNotReportedAsAFailure() async {
        let sink = FakeSink()
        sink.granted = false
        let notifier = BellNotifier(sink: sink)
        #expect(await notifier.requestPermission() == .decided(.denied))
    }

    /// A test notification after a refused request says the same thing, rather than
    /// blaming System Settings for a switch the user never touched.
    @Test func aTestAfterARefusedRequestBlamesTheRefusal() async {
        let sink = FakeSink()
        sink.requestFailure = SinkRefusal()
        sink.status = .notAsked
        let notifier = BellNotifier(sink: sink)
        #expect(await notifier.sendTest(sound: .systemDefault)
                == .failed(reason: "Notifications are not allowed for this application"))
        #expect(sink.added.isEmpty)
    }

    /// A refusal must not turn into permanent silence once the app is signed and
    /// permission is granted: the next read of the state re-arms the request.
    @Test func aRefusalIsNotCachedForever() async {
        let sink = FakeSink()
        sink.requestFailure = SinkRefusal()
        sink.status = .notAsked
        let notifier = BellNotifier(sink: sink)
        #expect(await notifier.requestPermission()
                == .failed(reason: "Notifications are not allowed for this application"))

        sink.requestFailure = nil
        sink.status = nil
        #expect(await notifier.permission() == .granted)
        await notifier.post(notification())
        #expect(sink.added.count == 1)
        // And the tab agrees with itself: a reason held over from the refused request
        // would have this button report a refusal directly under a green "Allowed".
        #expect(await notifier.requestPermission() == .decided(.granted))
    }

    /// The order that used to break it: a bell rings before anyone opens Settings, the
    /// centre turns that request down, and the permission is granted afterwards. The
    /// Test button asks again rather than replaying the refusal, so it posts.
    @Test func aTestNotificationIsPostedAfterAnEarlierRefusalWasResolved() async {
        let sink = FakeSink()
        sink.requestFailure = SinkRefusal()
        let notifier = BellNotifier(sink: sink)
        await notifier.post(notification())
        #expect(sink.added.isEmpty)

        sink.requestFailure = nil
        #expect(await notifier.sendTest(sound: .systemDefault) == .posted)
        #expect(sink.added.count == 1)
    }

    /// A refusal is not an answer, so it is not cached: the next bell asks again.
    /// Caching it silenced every notification for the rest of the session.
    @Test func aBellAfterARefusedRequestAsksAgain() async {
        let sink = FakeSink()
        sink.requestFailure = SinkRefusal()
        let notifier = BellNotifier(sink: sink)
        await notifier.post(notification())
        #expect(sink.authorizationRequests == 1)

        sink.requestFailure = nil
        await notifier.post(notification())
        #expect(sink.authorizationRequests == 2)
        #expect(sink.added.count == 1)
    }

    @Test func aTestNotificationIsPostedWithTheChosenSound() async {
        let sink = FakeSink()
        let notifier = BellNotifier(sink: sink)
        #expect(await notifier.sendTest(sound: .named("Submarine")) == .posted)
        #expect(sink.added.count == 1)
        #expect(sink.added.first?.sound == .named("Submarine"))
    }

    /// The whole point of the button: `UNUserNotificationCenter` refuses to ask on
    /// behalf of a bundle it does not consider properly signed, and a Test button that
    /// fails silently answers the opposite question from the one it was pressed to
    /// answer.
    @Test func aRefusedTestNotificationSaysWhy() async {
        let sink = FakeSink()
        sink.addFailure = SinkRefusal()
        let notifier = BellNotifier(sink: sink)
        let result = await notifier.sendTest(sound: .systemDefault)
        #expect(result == .failed(reason: "Notifications are not allowed for this application"))
    }

    /// A denied test says so in the tab's own words, because the centre is never
    /// reached at all and has no error to give.
    @Test func aDeniedTestNotificationSaysSo() async {
        let sink = FakeSink()
        sink.granted = false
        let notifier = BellNotifier(sink: sink)
        guard case .failed(let reason) = await notifier.sendTest(sound: .systemDefault) else {
            Issue.record("a denied test notification reported success")
            return
        }
        #expect(reason.contains("System Settings"))
        #expect(sink.added.isEmpty)
    }
}

/// The one thing about the real notification centre adapter that can be asserted
/// without an authorized bundle, and the failure it would otherwise hide.
///
/// `SystemNotificationSink` implements the two delegate callbacks as Swift `async`
/// methods, which only work because Swift emits an Objective C thunk onto the
/// completion handler selectors the framework actually calls. If that ever stops
/// happening, or a signature drifts, nothing fails to compile: the app simply stops
/// being told about taps, and a tapped notification silently does nothing.
@Suite struct SystemNotificationSinkTests {
    @Test func theDelegateSelectorsExist() {
        let selectors = [
            "userNotificationCenter:willPresentNotification:withCompletionHandler:",
            "userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:"
        ]
        for name in selectors {
            #expect(class_getInstanceMethod(SystemNotificationSink.self, Selector(name)) != nil,
                    "SystemNotificationSink does not answer \(name)")
        }
        // The control, so the two above cannot be passing because every selector
        // answers. This is the third optional method of the same protocol, which is
        // deliberately not implemented: there is no in app settings screen to open.
        //
        // `NSSelectorFromString` rather than `Selector("…")`, which warns precisely
        // because nothing declares this selector. That is the assertion, so the
        // spelling that does not treat it as a mistake is the right one.
        #expect(class_getInstanceMethod(
            SystemNotificationSink.self,
            NSSelectorFromString("userNotificationCenter:openSettingsForNotification:")) == nil)
    }
}

/// The store's two hooks, which are what a local bell and a visited row reach.
@MainActor
@Suite struct BellHookTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test.bells.\(UUID().uuidString)")!
    }

    private func makeTempFolder(named name: String) -> URL {
        let base = TestScratch.root.appendingPathComponent(UUID().uuidString)
        let url = base.appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore(_ fake: FakeTerminalService) -> ProjectStore {
        ProjectStore(defaults: makeDefaults(), service: fake)
    }

    @Test func aBellOnATrackedRowFiresOnce() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])
        let ref = store.projects[0].terminals[0]

        var rung: [(String, UUID)] = []
        store.events.onBell { project, ref in rung.append((project.name, ref.id)) }

        store.handle(.bell(sessionId: "sess-A"))
        #expect(rung.count == 1)
        #expect(rung.first?.0 == "proj")
        #expect(rung.first?.1 == ref.id)
    }

    /// The rule that makes a beeping tab completion one notification rather than
    /// dozens: a row already asking for attention has nothing new to say.
    @Test func aSecondBellOnTheSameRowIsSilent() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])

        var count = 0
        store.events.onBell { _, _ in count += 1 }
        store.handle(.bell(sessionId: "sess-A"))
        store.handle(.bell(sessionId: "sess-A"))
        store.handle(.bell(sessionId: "sess-A"))
        #expect(count == 1)
    }

    /// And it re-arms once the row has been visited, so the next real bell is
    /// announced.
    @Test func aBellAfterTheRowWasVisitedFiresAgain() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        fake.focusResult = FocusResult(found: true, jobName: "node")
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])
        let ref = store.projects[0].terminals[0]

        var count = 0
        store.events.onBell { _, _ in count += 1 }
        store.handle(.bell(sessionId: "sess-A"))
        await store.activate(ref, in: store.projects[0])
        store.handle(.bell(sessionId: "sess-A"))
        #expect(count == 2)
    }

    @Test func aBellForAnUnknownSessionFiresNothing() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])

        var count = 0
        store.events.onBell { _, _ in count += 1 }
        store.handle(.bell(sessionId: "someone-elses-session"))
        #expect(count == 0)
    }

    /// A notification a process asked for carries its words through, and raises the
    /// same flag a bell raises: the 🔔 means "this terminal wants you" whichever way
    /// the terminal said so.
    @Test func aNotificationCarriesItsWordsAndRaisesTheFlag() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])
        let ref = store.projects[0].terminals[0]

        var posted: [(String, UUID, String, String)] = []
        store.events.onNotification { project, ref, title, body in
            posted.append((project.name, ref.id, title, body))
        }

        store.handle(.notification(sessionId: "sess-A", title: "Claude Code",
                                   body: "Waiting for input"))
        #expect(posted.count == 1)
        #expect(posted.first?.0 == "proj")
        #expect(posted.first?.1 == ref.id)
        #expect(posted.first?.2 == "Claude Code")
        #expect(posted.first?.3 == "Waiting for input")
        #expect(store.attention.contains(ref.id))
    }

    /// The rule that differs from bells. A bell is ambiguous, and a run of them says
    /// nothing new, so only the first is reported. An `OSC 9` is a program choosing
    /// to send words, and "waiting for input" followed by "build failed" is two
    /// things: swallowing the second because the row had not been visited would lose
    /// the one that matters.
    @Test func aSecondNotificationOnTheSameRowIsStillReported() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])

        var bodies: [String] = []
        store.events.onNotification { _, _, _, body in bodies.append(body) }
        store.handle(.notification(sessionId: "sess-A", title: "", body: "Waiting for input"))
        store.handle(.notification(sessionId: "sess-A", title: "", body: "Build failed"))
        #expect(bodies == ["Waiting for input", "Build failed"])
    }

    /// And a bell that follows a notification is still swallowed by its own rule:
    /// the flag is up, so the bell has nothing to add.
    @Test func aBellAfterANotificationIsStillSilent() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])

        var bells = 0
        store.events.onBell { _, _ in bells += 1 }
        store.handle(.notification(sessionId: "sess-A", title: "", body: "Waiting for input"))
        store.handle(.bell(sessionId: "sess-A"))
        #expect(bells == 0)
    }

    @Test func aNotificationForAnUnknownSessionReportsNothing() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])

        var count = 0
        store.events.onNotification { _, _, _, _ in count += 1 }
        store.handle(.notification(sessionId: "someone-elses-session", title: "", body: "hi"))
        #expect(count == 0)
        #expect(store.attention.isEmpty)
    }

    /// Visiting a row reports its id, which is what withdraws its notification. The
    /// hook is on the attention set itself rather than on `activate`, because a dozen
    /// paths clear a flag and the next one added would forget to call it.
    @Test func clearingAttentionReportsTheRow() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        fake.focusResult = FocusResult(found: true, jobName: "node")
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])
        let ref = store.projects[0].terminals[0]

        var cleared: [Set<UUID>] = []
        store.events.onAttentionCleared { cleared.append($0) }

        store.handle(.bell(sessionId: "sess-A"))
        #expect(cleared.isEmpty)
        await store.activate(ref, in: store.projects[0])
        #expect(cleared == [[ref.id]])
    }

    /// Closing a row also clears it, through a different path, which is the point of
    /// putting the hook on the set.
    @Test func closingARowAlsoReportsIt() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])
        let ref = store.projects[0].terminals[0]

        store.handle(.bell(sessionId: "sess-A"))
        var cleared: [Set<UUID>] = []
        store.events.onAttentionCleared { cleared.append($0) }
        await store.closeTerminal(ref, in: store.projects[0])
        #expect(cleared == [[ref.id]])
    }

    /// A notification outlives the session it was posted about, so the tap is routed
    /// by row id.
    @Test func aRowIsFoundByItsId() async throws {
        let fake = FakeTerminalService()
        fake.handles = [TerminalHandle(sessionId: "sess-A", windowId: "win-1")]
        let store = makeStore(fake)
        try store.addProject(url: makeTempFolder(named: "proj"))
        await store.openClaude(for: store.projects[0])
        let ref = store.projects[0].terminals[0]

        let found = store.session(withRefId: ref.id)
        #expect(found?.ref.id == ref.id)
        #expect(found?.project.name == "proj")
        #expect(store.session(withRefId: UUID()) == nil)
    }
}

/// What a waiting tap saw when it began, read by the test that started it.
@MainActor
private final class TapProbe {
    var stateAtStart: WorkspaceStoreState?
}
