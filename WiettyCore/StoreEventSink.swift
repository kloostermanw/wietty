import Foundation

/// Something the store did that the frontend has to react to.
///
/// Four things, which were four optional closures on `ProjectStore` until this type
/// existed. One channel rather than four properties, for a reason that outlives the
/// tidiness: a closure cannot cross a process boundary and a value can. Phase 5 puts
/// the store in a server the frontend talks to over a socket (issue #84), and these
/// are exactly the events that have to travel. They do now: `ControlEventHub` hands
/// each to every session of the control channel as an `event` message, naming the
/// row by its id, and the frontend reads those, through its stores, and nothing here.
package enum StoreEvent {
    /// A bell arrived on a tracked row, and only when it turned the row's attention
    /// flag on rather than on every bell. A program ringing in a loop is then one
    /// event, and visiting the row re-arms it.
    case bell(project: Project, ref: TerminalRef)

    /// A process asked for a desktop notification on a tracked row, including the
    /// second one on a row that is already flagged.
    ///
    /// Deliberately not the once-per-flag rule `bell` uses. That rule exists because
    /// a shell rings the bell for ambiguous tab completion, so a bell is ambiguous by
    /// nature and a run of them says nothing new. An `OSC 9` is a program choosing to
    /// send words, and an agent that says "waiting for input" and then "build failed"
    /// has said two things; suppressing the second because the row had not been
    /// visited would lose the one that matters.
    case notification(project: Project, ref: TerminalRef, title: String, body: String)

    /// A row's program status started waiting on the user, finished, or failed, under
    /// `.programStatus` only, with the record the row now shows.
    case programStatus(project: Project, ref: TerminalRef, record: ProgramStatusRecord)

    /// The rows whose attention flag has just been cleared, so a notification about a
    /// bell that has been dealt with can be taken back.
    case attentionCleared(Set<UUID>)

    /// A terminal should be put on screen: an agent called `select_process`, or the
    /// store opened, restarted or activated a row and was asked to show it. No client
    /// of the control channel raises it, so it moves no pane but for MCP's asking.
    /// Raised once the row holds the session, never before, so whoever turns the
    /// session into its row finds one. The control channel sends it as
    /// `show_terminal` to sessions of the local socket only, after the state that
    /// holds the row.
    ///
    /// A request rather than an instruction. The window honours it when it reads the
    /// event from its local store. With no frontend listening nothing happens and the
    /// terminal still opens, runs and streams, which is what phase 5 needs.
    case showTerminal(sessionId: String)
}

/// Delivers `StoreEvent`s to everyone listening, synchronously.
///
/// The listeners are in the core: the control channel's sessions, through
/// `ControlEventHub`. The frontend is not one of them. It reads the channel's events,
/// for this Mac as for another (`ControlEventRouter` in the app), so it decides
/// whether to post a banner when it reads one, a main actor turn or more after the
/// event, of the window as it is then. Decision D2 of phase 4 step 2 accepted that:
/// one path for every section was worth more than deciding at the instant.
///
/// Synchronous delivery is still what the channel needs. The sessions are handed each
/// event in the call that raised it, and that is what lets a session write an event
/// right behind the state it follows: the state's encoding was already marked stale
/// before the mutation that raised the event.
@MainActor
package final class StoreEventSink {
    /// Ordered, not a dictionary: `emit` promises subscription order and a
    /// dictionary's values have none.
    private var handlers: [(id: UUID, call: (StoreEvent) -> Void)] = []

    package init() {}

    /// How many handlers are registered. For tests and logs.
    package var handlerCount: Int { handlers.count }

    /// Registers a handler and answers the id that cancels it.
    @discardableResult
    package func subscribe(_ handler: @escaping (StoreEvent) -> Void) -> UUID {
        let id = UUID()
        handlers.append((id: id, call: handler))
        return id
    }

    package func cancel(_ id: UUID) {
        handlers.removeAll { $0.id == id }
    }

    /// Calls every handler before returning, in subscription order.
    ///
    /// The snapshot is deliberate: a handler that subscribes or cancels while being
    /// called changes who hears the next event, not this one.
    package func emit(_ event: StoreEvent) {
        for handler in handlers { handler.call(event) }
    }
}
