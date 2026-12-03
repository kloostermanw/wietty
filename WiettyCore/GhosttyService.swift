import Foundation
import OSLog

/// The parts of the terminal registry `PaneStreamHub` reads, behind a lock rather
/// than the main actor.
///
/// The hub asks from its own queues and cannot wait for a hop to the main actor.
/// The census gates an attach, which has to be answered before the viewer is
/// registered. A terminal's screen model is fed on the pty's read thread with every
/// chunk and asked for a frame on the hub's delivery queue, under the hub's lock
/// for that session. A remote viewer's input is handed to the terminal's writer on
/// whatever thread it arrived on. Hopping any of them would put a terminal's bytes,
/// a viewer's first frame, or a keystroke behind whatever the UI is doing.
package final class SharedTerminalState: @unchecked Sendable {
    private let lock = NSLock()
    private var live: Set<String> = []
    private var models: [String: any TerminalScreenModel] = [:]
    private var writers: [String: @Sendable ([UInt8]) -> Void] = [:]
    private var resizers: [String: @Sendable (TerminalSize) -> Void] = [:]

    /// `GhosttyService` builds the app's one instance. Reachable from the tests so
    /// `StreamBaselineTests` can wire the hub to a model exactly as `GhosttyStack` does.
    package init() {}

    package var liveSessions: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return live
    }

    package func note(live sessions: Set<String>) {
        lock.lock(); live = sessions; lock.unlock()
    }

    /// The screen model of a terminal, or nil for one that was never opened or has
    /// been torn down. An exited terminal keeps its model until its row is closed:
    /// the last screen a command left is still worth reading.
    ///
    /// Here, behind this lock, because the hub looks it up off the main actor,
    /// to feed it and to paint from it. The lock covers only the lookup. The model serialises its
    /// own calls, so a caller uses what it is handed without holding anything of
    /// this type's.
    package func model(for session: String) -> (any TerminalScreenModel)? {
        lock.lock(); defer { lock.unlock() }
        return models[session]
    }

    package func note(model: any TerminalScreenModel, for session: String) {
        lock.lock(); models[session] = model; lock.unlock()
    }

    /// Releases a terminal's model. This is the registry's only reference once the
    /// relay that fed it has stopped, so the terminal's memory goes with it.
    package func removeModel(for session: String) {
        lock.lock(); models[session] = nil; lock.unlock()
    }

    /// What writes a terminal's input to its pty, for the hub to hand a remote
    /// viewer's bytes to without the main actor. The writer queues them on the
    /// pty's own serial queue, so calling it from any thread is safe and keeps
    /// the order of the calls.
    package func register(writer: @escaping @Sendable ([UInt8]) -> Void, for session: String) {
        lock.lock(); writers[session] = writer; lock.unlock()
    }

    /// The writer of a terminal that is open and has not exited, or nil.
    package func writer(for session: String) -> (@Sendable ([UInt8]) -> Void)? {
        lock.lock(); defer { lock.unlock() }
        return writers[session]
    }

    package func removeWriter(for session: String) {
        lock.lock(); writers[session] = nil; lock.unlock()
    }

    /// What resizes a terminal's pty and then its model, for the hub to call when a
    /// viewer claims a grid, without the main actor. Both serialise their own calls,
    /// so calling it from any thread is safe.
    package func register(resizer: @escaping @Sendable (TerminalSize) -> Void, for session: String) {
        lock.lock(); resizers[session] = resizer; lock.unlock()
    }

    /// The resizer of a terminal that is open and has not exited, or nil.
    package func resizer(for session: String) -> (@Sendable (TerminalSize) -> Void)? {
        lock.lock(); defer { lock.unlock() }
        return resizers[session]
    }

    package func removeResizer(for session: String) {
        lock.lock(); resizers[session] = nil; lock.unlock()
    }
}

/// The libghostty substrate's `TerminalService`.
///
/// A terminal here is three things that live and die together: a `RawPTY` running
/// the user's shell, a `TerminalRelay` reading it into `PaneStreamHub`, and the
/// screen model the hub writes every byte into. This type is what keeps them in
/// step, and it is the only place that knows a terminal is not a single object.
///
/// It makes no surface. A libghostty surface is a viewer of the stream like any
/// other, made by the frontend's pane while it shows the terminal and dropped when
/// it hides it (`TerminalPanes`). What a viewer needs when it joins, the history
/// and the screen, is the model's, so nothing here waits for a viewer either: the
/// pty is read from the moment the terminal is opened.
///
/// A session id is minted here (`gt:<uuid>`) rather than taken from a substrate,
/// because there is no substrate to ask: the PTY belongs to the app.
///
/// Main actor isolated, as the store that drives it is. The byte path is not: it
/// runs on the pty's read thread and touches only `PaneStreamHub`, which is
/// lock protected. That split is deliberate. Hopping every chunk of terminal
/// output to the main actor would put a shell's output behind the UI's work.
@MainActor
package final class GhosttyService: TerminalService {
    private static let log = Logger(subsystem: "eu.kloosterman.wietty", category: "terminal-service")

    private struct Terminal {
        let pty: RawPTY
        let relay: TerminalRelay
        /// Whether the child has exited and been reaped. The entry outlives the
        /// child on purpose: the model, and so the last screen the command left
        /// behind, is kept until the row is closed or reopened.
        ///
        /// Everything that acts on a terminal has to consult this, because an
        /// entry that is still here says nothing about whether there is a terminal
        /// left to act on. `focus` answers not-found for one, so the row reopens on
        /// a click exactly as it does on the other two substrates, and `send`
        /// throws rather than writing into a closed master. `discard` is what frees
        /// the model at the moment of that reopen.
        var exited = false
    }

    private let shell: String
    private let onOutput: @Sendable (String, [UInt8]) -> Void
    /// A terminal's byte stream is over: no further output will ever be reported
    /// for this session id, whether because the child exited or because the row was
    /// closed.
    ///
    /// Separate from `onTerminated`, which is the sidebar's event and fires only on
    /// an exit. This one exists for the viewers of the stream, who have to be told
    /// in both cases: `PaneStreamHub` gates an attach on the census, but an already
    /// attached browser or iPad has nothing else to learn it from and would sit on
    /// a socket that never speaks again. The service is the only thing that knows.
    ///
    /// Defaulted to nothing: a service built with no remote path has nobody to
    /// tell.
    private let onStreamEnded: @Sendable (String) -> Void
    /// A program status report (`OSC 7501`), a new shell prompt or a full reset,
    /// read off a terminal's output. Called on that terminal's read queue, in stream
    /// order, so whoever forwards it has to keep that order. The support query is
    /// answered on the pty here and never reaches this.
    ///
    /// Defaulted to nothing, like `onStreamEnded`: answering the query is part of
    /// running a terminal, hearing the reports is not.
    private let onProgramStatus: @Sendable (String, ProgramStatusScanner.Event) -> Void
    /// A title, a bell or a notification a terminal's model read off its output
    /// (`TerminalModelEffects.report`). Called on the thread that wrote the model,
    /// the pty's read thread, inside the model's lock and the hub's session lock, in
    /// stream order: whoever forwards it must not wait and has to keep that order.
    ///
    /// Defaulted to nothing, like `onProgramStatus`.
    private let onModelEvent: @Sendable (String, TerminalModelEvent) -> Void
    private let onTerminated: @MainActor (String) -> Void
    /// Builds the screen model of a terminal that is being opened, at the grid it
    /// is opened with, keeping at most the history `scrollbackLines` answers with,
    /// answering with `profile` and through the effects `open` hands it. Injected
    /// so a test can hand the service a model it can inspect; the default is the
    /// real one.
    private let makeScreenModel: @MainActor (TerminalSize, _ scrollbackLines: Int, TerminalProfile,
                                             TerminalModelEffects) throws
        -> any TerminalScreenModel

    /// How many lines of history the next terminal's model is built to keep.
    ///
    /// Asked in `open`, on the main actor, once per terminal, and never from the
    /// pty's read thread or the hub's queue: a model is handed its limit when it is built and
    /// nothing reads the setting after that. So a change reaches terminals opened
    /// after it, and one that is already open keeps what it started with.
    ///
    /// A closure the owner of the setting points at itself, rather than a value
    /// passed in, because the service is built before the store that holds the
    /// setting (`GhosttyStack.followScrollbackSetting(of:)`). The default until
    /// then, and for a service nothing is wired to.
    package var scrollbackLines: @MainActor () -> Int = { TerminalScrollback.defaultLines }

    /// What a terminal's model answers a program with: its colours, its device
    /// attributes, its version, whether it clusters graphemes and whether it reports
    /// notifications at all.
    ///
    /// Read by `open`; setting it applies it to every model that is open, so a
    /// colour changed in Settings is the next answer of every terminal. A model
    /// that is open keeps the grapheme clustering in force (the profile only
    /// changes what a reset restores), as a libghostty surface's default modes do.
    package var profile: TerminalProfile = .ghosttyDefault {
        didSet {
            guard profile != oldValue else { return }
            for session in terminals.keys { shared.model(for: session)?.apply(profile) }
        }
    }
    private var terminals: [String: Terminal] = [:]

    /// The terminal the frontend says is on screen, as it last told us, or nil for
    /// none.
    ///
    /// Remembered and nothing more. The service used to own the selection and move
    /// it, which meant an MCP tool call or a tap on an iPad moved the Mac's pane as a
    /// side effect of asking a question. The frontend decides and calls
    /// `displayedSessionChanged`. Nothing here acts on it: when the terminal on
    /// screen is closed the service asks for no other one, because which row takes
    /// the pane is the choice of the client whose pane it is
    /// (`SelectionAfterRemoval` in the app). Nothing that can be read depends on it
    /// either: a terminal's screen is held by its model, displayed or not.
    ///
    /// So nothing in the app reads this today, only tests, which use it to see that
    /// the frontend reports the session its selected row has, through a restart
    /// too. It stays, with `displayedSessionChanged`, because that report is the one
    /// thing the core is told about the window, and the plan of issue #84 keeps its
    /// meaning (the session on screen) through the move to selection by row for
    /// whatever needs it next. No such reader exists yet, and the step that made
    /// MCP's request to show a terminal an event of the control channel
    /// (`show_terminal`) did not need one either.
    package private(set) var displayedSession: String?

    /// The registry as `PaneStreamHub` sees it, off the main actor.
    ///
    /// `nonisolated` rather than plain `let`, and it has to be: the hub reads this
    /// from its own delivery queue, so an access that needed a hop to the main
    /// actor would not compile there at all.
    package nonisolated let shared = SharedTerminalState()

    /// What every session id this app mints starts with.
    ///
    /// One definition, because two things read it: `open`, which mints them, and
    /// `ProjectStore.clearDeadSessions`, which is how the launch wipe tells an id
    /// this build could have minted from a leftover written by an older one.
    ///
    /// `nonisolated` because the store answers that question from its own
    /// `@MainActor` context and a test may ask from anywhere; an immutable string
    /// needs no isolation to be read.
    package nonisolated static let sessionPrefix = "gt:"

    /// The size a terminal starts at, and keeps until a viewer claims a grid (decision
    /// P4). A terminal has to be spawned with some grid, and a full screen program
    /// lays itself out from what it finds; the pane's first claim, made as soon as it
    /// knows the grid that fits it, corrects it.
    package static let initialSize = TerminalSize(cols: 120, rows: 34)

    /// The terminals whose child is still running. A reaped one is deliberately
    /// absent: this is the census a remote viewer's attach is gated on, and an
    /// exited terminal must be answered `ended` rather than streamed.
    package var liveSessions: Set<String> {
        Set(terminals.lazy.filter { !$0.value.exited }.map(\.key))
    }

    package init(shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh",
         profile: TerminalProfile = .ghosttyDefault,
         onOutput: @escaping @Sendable (String, [UInt8]) -> Void,
         onStreamEnded: @escaping @Sendable (String) -> Void = { _ in },
         onProgramStatus: @escaping @Sendable (String, ProgramStatusScanner.Event) -> Void = { _, _ in },
         onModelEvent: @escaping @Sendable (String, TerminalModelEvent) -> Void = { _, _ in },
         makeScreenModel: @escaping @MainActor (TerminalSize, _ scrollbackLines: Int, TerminalProfile,
                                                TerminalModelEffects) throws -> any TerminalScreenModel
             = { try GhosttyVtScreenModel(size: $0, scrollbackLines: $1, profile: $2, effects: $3) },
         onTerminated: @escaping @MainActor (String) -> Void) {
        self.shell = shell
        self.profile = profile
        self.onOutput = onOutput
        self.onStreamEnded = onStreamEnded
        self.onProgramStatus = onProgramStatus
        self.onModelEvent = onModelEvent
        self.makeScreenModel = makeScreenModel
        self.onTerminated = onTerminated
        // Nothing listens to a surface here, on purpose. A surface's own grid report
        // is not a claim and resizes nothing (decision P4): the server is the only
        // thing that resizes a terminal, through the resizer `open` registers, which
        // the hub calls for a viewer's claim. And a surface asking to be closed is
        // its pane's business (`TerminalPanes`): the `close_surface` binding closes
        // the row through the frontend, and a helper that died leaves the terminal
        // running for the pane to show again.
    }

    /// Opens a terminal: a model, a pty running the shell, a writer for its input and
    /// a relay that reads it, from now on.
    ///
    /// **The pty is read at once.** Every byte the child writes goes to the hub and
    /// into the model, whether or not anything shows the terminal: a pane that shows
    /// it later is given what came before in its snapshot, which holds the model's
    /// history and screen. The read starts last, after the model, the writer, the
    /// resizer and the census have the terminal, so the first chunk finds all of them.
    ///
    /// Nothing after the pty can fail, so there is nothing to take back: an open that
    /// throws has spawned nothing (the model is built first) or failed to spawn.
    ///
    /// Asks nobody to show the terminal. The service names a session, and a client
    /// is told to show a row: `ProjectStore` raises `StoreEvent.showTerminal` once
    /// the row has the session, for MCP only.
    package func open(folder: URL, existingWindowId: String?, command: String?) async throws -> TerminalHandle {
        let session = Self.sessionPrefix + UUID().uuidString.lowercased()
        // Before the pty, so a model that cannot be built leaves nothing to clean
        // up. At the grid the pty is about to be spawned with, which is the only
        // grid there is until a viewer claims one.
        //
        // The profile is read here, and with it grapheme clustering, which a
        // terminal that is already open keeps as it started, as a libghostty
        // surface's default modes do. The scrollback limit is read here for the same reason
        // and with the same consequence. Clamped here as well as where the setting
        // is stored, so no caller can build a model outside the documented range.
        //
        // The model is the terminal's answerer. Its replies go to the writer
        // registered below, looked up when it answers, so a reaped terminal (which
        // has no writer) answers nothing. They run on the pty's read thread, inside
        // the model's lock and the hub's session lock: the lookup takes only
        // `shared`'s lock, which never calls out, and the writer queues the bytes on
        // the pty's serial queue and returns. That queue is the one the status tap
        // below answers `OSC 7501 ; ?` through, earlier on the same thread, so a
        // program's `CSI c` behind that query is answered second by construction.
        // Its reports go to `onModelEvent`, with the session. Weakly, so the
        // registry and the models it holds do not keep each other alive.
        let shared = self.shared
        let onModelEvent = self.onModelEvent
        let effects = TerminalModelEffects(
            reply: { [weak shared] bytes in shared?.writer(for: session)?(bytes) },
            report: { event in onModelEvent(session, event) })
        let model = try makeScreenModel(Self.initialSize,
                                        TerminalScrollback.clamped(scrollbackLines()),
                                        profile, effects)
        let pty = try RawPTY.spawn(command: command, directory: folder, environment: [:],
                                   size: Self.initialSize, shell: shell)
        let onOutput = self.onOutput
        let onProgramStatus = self.onProgramStatus
        // Weakly, like every other write a terminal outlives: a pty that has been
        // released has nobody left to answer.
        let status = ProgramStatusTap(reply: { [weak pty] answer in pty?.write(answer) },
                                      report: { event in onProgramStatus(session, event) })
        let relay = TerminalRelay(pty: pty) { bytes in
            // Ahead of everything, because this is what answers `OSC 7501 ; ?`,
            // and that answer has to be queued before the hub writes this chunk to
            // the model, which answers what follows the query.
            // `ProgramStatusTap` says why.
            status.ingest(bytes)
            // The hub next and unconditionally: it is every viewer's path, the
            // pane's own included, and this runs on the pty's thread precisely so
            // no byte waits behind anything else.
            //
            // This is also what feeds the terminal's screen model. Not a line
            // of its own here, on purpose: the hub writes the model in the
            // same step that accepts the chunk for delivery, which is the
            // only way a paint taken from the model can line up with the
            // stream that follows it. See `PaneStreamHub.onIngest`.
            onOutput(session, bytes)
        }

        // Registered before the read starts, so the first chunk the hub accepts
        // finds the model to write it into, and a viewer that attaches meanwhile
        // gets its snapshot from it.
        shared.note(model: model, for: session)
        // Weakly, like the status tap's reply: the registry must not keep a pty
        // alive, and one that has been released has nobody left to read input.
        shared.register(writer: { [weak pty] bytes in pty?.write(bytes) }, for: session)
        // What a viewer's claim of a grid resizes, off the main actor, and the only
        // thing that resizes this terminal: the pty, and then the model, both before
        // the hub takes a repaint. Weakly, for the same reason as the writer.
        shared.register(resizer: { [weak pty, weak model] size in
            pty?.resize(to: size)
            model?.resize(to: size)
        }, for: session)
        terminals[session] = Terminal(pty: pty, relay: relay)
        shared.note(live: liveSessions)
        // Last: the child's exit is noticed by this read, and reaps the terminal.
        relay.start(onExit: { [weak self] _ in
            Task { @MainActor in self?.reap(session) }
        })

        // `windowId` is echoed back rather than minted. Nothing here is a window,
        // and `ProjectStore.recordWorkspaceId` writes whatever comes back onto
        // `Project.windowId`, so minting a value would invent a name nothing reads.
        return TerminalHandle(sessionId: session, windowId: existingWindowId ?? "")
    }

    /// Retires a terminal whose child has exited: the relay and the pty go, the
    /// census stops counting it, and only then is the caller told.
    ///
    /// The service reaps itself rather than leaving it to whoever wired the
    /// callback. `terminals` is the source of truth, so a corpse left in it is a
    /// broken invariant inside the one type that owns
    /// it: the census reports a dead terminal as attachable, and `jobEvents` polls a
    /// closed master until someone remembers to call `close`. Requiring every future construction of this
    /// service to remember that wiring is exactly the seam that gets forgotten.
    ///
    /// The order matters. The viewers are told, and then `onTerminated` last, so a
    /// handler that asks `liveSessions` what is running never sees the terminal it
    /// is being told about.
    ///
    /// The model is deliberately NOT released. The last screen the command left
    /// behind is what an MCP read wants when something died, and what a pane that
    /// shows the stopped row is given; `readOutput` keeps answering from it. `close`,
    /// `discard` and `closeAll` are what tear it down. Guarded by `exited`,
    /// because the child can be reaped once and closed later and neither may free
    /// anything twice.
    private func reap(_ session: String) {
        guard let terminal = terminals[session], !terminal.exited else { return }
        terminals[session]?.exited = true
        terminal.relay.stop()
        terminal.pty.terminate()
        shared.note(live: liveSessions)
        // The writer goes now and the model stays: the master is closed, so input
        // for this terminal is refused here as `send` refuses it, rather than
        // handed to a pty that drops it without a word.
        shared.removeWriter(for: session)
        shared.removeResizer(for: session)
        // Every viewer of this terminal, wherever it is. The census only answers an
        // attach that has not happened yet; a browser or an iPad already watching
        // this session has nothing else to learn from and would otherwise stay on a
        // socket that never speaks again.
        onStreamEnded(session)
        onTerminated(session)
    }

    /// On this substrate focusing a row means showing it in the pane. There is no
    /// window to raise: the terminal is already inside the app's only window.
    ///
    /// An exited terminal is answered exactly as an absent one, which is what lets
    /// a stopped row be revived. `ProjectStore.activate` reopens whatever `focus`
    /// reports not found, so answering `found: true` for a corpse left the play
    /// button on a finished Claude row doing nothing at all: the row could not
    /// reopen, and `jobKnown` was false because the master was closed, so the store
    /// had nothing to act on either. The other two substrates answer not-found here
    /// because their session really is gone; this one has to say so itself, because
    /// the entry survives on purpose.
    package func probe(sessionId: String) async throws -> FocusResult {
        guard let terminal = terminals[sessionId], !terminal.exited else {
            // Not found, and nothing known about a job. `jobKnown: false` matters:
            // `ProjectStore.activate` types `claude` into a Claude row whose agent
            // it believes is idle, so an absence read as "no job" submits that
            // text into a live agent as a prompt.
            return FocusResult(found: false, jobName: nil, jobKnown: false)
        }
        let job = terminal.pty.foregroundJobName()
        return FocusResult(found: true, jobName: job, jobKnown: job != nil)
    }

    /// Input goes to the pty master. Keystrokes in a pane arrive the same way, through the pane's bridge and the hub's writer, so both orders
    /// are the pty's and there is one path to get wrong instead of two.
    ///
    /// Main actor isolated and yet safe to call with a megabyte of pasted text,
    /// because `RawPTY.write` hands the bytes to that pty's own serial queue rather
    /// than performing the write here. A master write blocks once the child stops
    /// reading, so doing it here froze the UI until the foreground program read its
    /// stdin, which it need never do.
    ///
    /// An exited terminal throws rather than accepting the write. Its master is
    /// closed, so the bytes went nowhere and nothing said so: an MCP `send_input`
    /// and a remote keystroke both looked like they had been delivered.
    package func send(sessionId: String, text: String) async throws {
        guard let terminal = terminals[sessionId] else {
            throw TerminalError.failed("No terminal named \(sessionId).")
        }
        guard !terminal.exited else {
            throw TerminalError.failed("Terminal \(sessionId) has exited.")
        }
        terminal.pty.write(Array(text.utf8))
    }

    package func close(sessionId: String) async throws {
        tearDown(sessionId)
    }

    /// Stops the child but keeps the row: `reap` terminates the pty and marks the
    /// entry exited while leaving its model and last screen in place, the same
    /// path a command that exits on its own takes, so the row dims and can be
    /// reopened rather than disappearing the way `close` makes it.
    ///
    /// Stopping an already-exited entry is a legitimate no-op (`reap` guards it), but
    /// stopping one the service has never heard of means a store row is pointing at a
    /// session this side has already torn down: a desync worth a log rather than a
    /// silent return, since every throwing API treats an unknown id as an error.
    package func stop(sessionId: String) async {
        if terminals[sessionId] == nil {
            Self.log.error("stop: no terminal named \(sessionId, privacy: .public)")
            return
        }
        reap(sessionId)
    }

    /// Frees what a terminal whose id `focus` has just reported gone is still
    /// holding, so the replacement the caller is about to open does not leave the
    /// old model behind.
    ///
    /// This is the other half of keeping a dead terminal's last screen readable.
    /// The entry and its model survive the child on purpose, and nothing but closing
    /// the row used to remove them, so once `focus` started answering not-found for
    /// an exited terminal the reopen would have leaked a model (megabytes of
    /// scrollback) per revival for the life of the process. Called from the
    /// reopen path rather than from `focus`, because `focus` is also the MCP select
    /// and a query must not destroy the screen it was asked about: the moment of
    /// revival is the one moment the screen is genuinely finished with.
    ///
    /// A no-op for a live terminal, and that guard is load bearing rather than
    /// defensive: a caller that reached here with a running terminal would turn a
    /// click on a live row into a silent close.
    package func discard(sessionId: String) async {
        guard terminals[sessionId]?.exited == true else { return }
        tearDown(sessionId)
    }

    /// Retires a terminal for good: the relay, the pty and the screen model all go,
    /// and its viewers are told (a pane showing it among them, which then shows it
    /// ended until it is hidden).
    private func tearDown(_ sessionId: String) {
        guard let terminal = terminals.removeValue(forKey: sessionId) else { return }
        // Both are idempotent, which is what makes closing a row whose child was
        // already reaped safe: `stop` returns at once and `terminate` signals
        // nothing twice.
        terminal.relay.stop()
        terminal.pty.terminate()
        shared.note(live: liveSessions)
        // The model goes now. `reap` deliberately keeps it. Gone,
        // not left behind: a full scrollback is megabytes, and an attach to this
        // id is answered `ended` by the census from here on.
        shared.removeModel(for: sessionId)
        shared.removeWriter(for: sessionId)
        shared.removeResizer(for: sessionId)
        // Told even when the child was reaped earlier, because a viewer can attach
        // between the two: the census answers an attach on a reaped terminal
        // `ended`, but a viewer that attached while it was alive is still here.
        // Ending a second time reaches nobody, since the first ended them all.
        onStreamEnded(sessionId)
        // Nothing is asked to be shown in its place, also when it was the one on
        // screen. The row leaves the state, or gets another session, and every
        // client's pane follows its own selected row from there.
    }

    /// A terminal's screen model, from wherever it is asked for.
    ///
    /// `nonisolated`, because the readers this exists for are not all on the main
    /// actor: the hub paints from its own delivery queue. Nil for a session this
    /// service does not hold.
    package nonisolated func screenModel(for sessionId: String) -> (any TerminalScreenModel)? {
        shared.model(for: sessionId)
    }

    /// What a terminal has printed, as plain text: the last `maxLines` lines, most
    /// recent last, a wrapped line joined into one and the blank rows below the
    /// last line left off.
    ///
    /// Answered by the terminal's own screen model, so it does not matter whether
    /// the terminal is the one on screen, or whether a window exists at all. It
    /// used to be read off the surface, which only answers while it is displayed,
    /// so a read of any other terminal, which is nearly every read an agent
    /// makes, fell back to one recorded viewport however many lines were asked
    /// for. The model holds the scrollback and reaches as far into it as the
    /// caller asks.
    ///
    /// An exited terminal still answers, because it keeps its model until its row
    /// is closed or reopened: the last screen a command left is exactly what is
    /// wanted when something died.
    package func readOutput(sessionId: String, maxLines: Int) async throws -> String {
        guard terminals[sessionId] != nil else {
            throw TerminalError.failed("No terminal named \(sessionId).")
        }
        return shared.model(for: sessionId)?.text(maxLines: maxLines) ?? ""
    }

    /// The frontend has put a different terminal on screen.
    ///
    /// All that is left of what `select` did is remembering it. This used to
    /// record the outgoing and the incoming terminal's screen, because a surface
    /// can only be read while it is displayed. A terminal's screen is held by its
    /// model now, so what can be read no longer depends on what is on screen and
    /// there is nothing to capture on the way past.
    package func displayedSessionChanged(from previous: String?, to current: String?) {
        displayedSession = current
    }

    /// One event per live terminal whose foreground job is known.
    ///
    /// A terminal whose `tcgetpgrp` failed contributes nothing rather than an
    /// event with an empty name. `ProjectStore.runState` treats a job it has never
    /// been told as unknown, which is the correct reading of a failed query, and
    /// the same rule `FocusResult.jobKnown` encodes.
    /// An exited terminal is skipped rather than queried. Its master is closed, so
    /// the query would fail and contribute nothing anyway, but skipping it says
    /// why.
    package func jobEvents() -> [MonitorEvent] {
        terminals.compactMap { session, terminal in
            guard !terminal.exited else { return nil }
            return terminal.pty.foregroundJobName().map { .job(sessionId: session, jobName: $0) }
        }
    }

    /// Tears every terminal down. Called on app teardown (after every pane has been
    /// closed, `TerminalQuitTeardown`) and by tests, so a leaked pty does not outlive
    /// the app.
    package func closeAll() {
        for (session, terminal) in terminals {
            terminal.relay.stop()
            terminal.pty.terminate()
            shared.removeModel(for: session)
            shared.removeWriter(for: session)
            shared.removeResizer(for: session)
            // Told here too, and it is not only for tidiness at exit: this is also
            // the teardown a test performs while a viewer is attached.
            onStreamEnded(session)
        }
        terminals = [:]
        shared.note(live: [])
    }
}
