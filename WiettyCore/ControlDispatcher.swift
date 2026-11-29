import Foundation
import WiettyShared

/// Maps a control channel method and its params onto `ProjectStore`, and answers a
/// result or an error. It knows no transport: a `ControlSession` hands it what a
/// client asked and writes back what it answers.
///
/// Three rules hold for every method.
///
/// A row is named by its id, never by a session id, because a row keeps its id
/// through a restart and a row that was never opened has no session to name.
///
/// Nothing here asks a frontend to show a terminal. The client that asked shows it
/// in its own pane, and the pane of the Mac that serves is not that client's to
/// move. So the store's open, activate and restart are called with `show: false`.
///
/// A failure goes back to the client that asked and nowhere else: this type never
/// writes `store.lastError`, which is the alert of the Mac that serves, and calls
/// only the store's throwing variants.
@MainActor
package final class ControlDispatcher {
    private let store: ProjectStore

    package init(store: ProjectStore) {
        self.store = store
    }

    /// A JSON object on success. Never throws: every failure is a `ControlError`.
    package func handle(method: String, params: Data) async -> Result<Data, ControlError> {
        do {
            switch method {
            case ControlMethod.terminalOpen:
                return .success(try await open(try decode(TerminalOpenParams.self, from: params)))
            case ControlMethod.terminalActivate:
                return .success(try await activate(try decode(TerminalParams.self, from: params)))
            case ControlMethod.terminalRestart:
                return .success(try await restart(try decode(TerminalParams.self, from: params)))
            case ControlMethod.terminalStop:
                return .success(try await stop(try decode(TerminalParams.self, from: params)))
            case ControlMethod.terminalClose:
                return .success(try await close(try decode(TerminalParams.self, from: params)))
            case ControlMethod.gitRefresh:
                // No params to read, so whatever came with it is not looked at.
                await store.refreshAllGitInfo()
                return .success(ControlJSON.emptyObject)
            default:
                // The method's name is not repeated: it is the client's own, and as
                // long as the client made it.
                return .failure(ControlError(code: Code.unknownMethod, message: "Unknown method."))
            }
        } catch let error as ControlError {
            return .failure(error)
        } catch {
            return .failure(Self.refusal(error))
        }
    }

    // MARK: - Methods

    private func open(_ params: TerminalOpenParams) async throws -> Data {
        // A kind this Mac cannot open is a malformed request, not a missing thing.
        guard let kind = TerminalKind(rawValue: params.kind) else {
            throw ControlError(code: Code.invalid, message: "kind must be 'terminal' or 'claude'.")
        }
        guard let project = store.projects.first(where: { $0.id == params.workspace }) else {
            throw Self.noWorkspace
        }
        let ref = try await store.openSessionThrowing(for: project, kind: kind, show: false)
        return try encode(TerminalOpenResult(terminal: ref.id, session: ref.sessionId))
    }

    private func activate(_ params: TerminalParams) async throws -> Data {
        let found = try row(params.terminal)
        try await store.activateThrowing(found.ref, in: found.project, show: false)
        return try encode(SessionResult(session: try sessionAfterStart(of: params.terminal)))
    }

    /// A row with a session is restarted by the store. A row with none has nothing
    /// to close, so it is started, which is what its restart can only mean. The
    /// store's own `restart(sessionId:)` cannot name such a row at all.
    private func restart(_ params: TerminalParams) async throws -> Data {
        let found = try row(params.terminal)
        guard !found.ref.sessionId.isEmpty else {
            try await store.activateThrowing(found.ref, in: found.project, show: false)
            return try encode(SessionResult(session: try sessionAfterStart(of: params.terminal)))
        }
        let ref = try await store.restart(sessionId: found.ref.sessionId, show: false)
        return try encode(SessionResult(session: ref.sessionId))
    }

    /// The row stays. A row that is not running answers success: one with no
    /// session, and one whose program has ended, for which the store and the service
    /// do nothing.
    private func stop(_ params: TerminalParams) async throws -> Data {
        let found = try row(params.terminal)
        await store.stopTerminal(found.ref, in: found.project)
        return ControlJSON.emptyObject
    }

    private func close(_ params: TerminalParams) async throws -> Data {
        let found = try row(params.terminal)
        try await store.closeTerminalThrowing(found.ref, in: found.project)
        return ControlJSON.emptyObject
    }

    // MARK: - Rows

    private func row(_ id: UUID) throws -> (project: Project, ref: TerminalRef) {
        guard let found = store.session(withRefId: id) else { throw Self.noRow }
        return found
    }

    /// The session of a row the store has just activated. Read again, because
    /// starting a row gives it a new session id, and that id is what the client
    /// waits for.
    private func sessionAfterStart(of id: UUID) throws -> String {
        // Removed while its shell was opening: by now it really is not there.
        let refreshed = try row(id)
        guard !refreshed.ref.sessionId.isEmpty else {
            throw ControlError(code: Code.failed, message: "The row was activated but has no session.")
        }
        return refreshed.ref.sessionId
    }

    // MARK: - Params, results and errors

    private func decode<T: Decodable>(_ type: T.Type, from params: Data) throws -> T {
        do {
            return try ControlJSON.decode(type, from: params)
        } catch {
            // Not the decoder's own text, which names Swift types and repeats what
            // the client sent.
            throw ControlError(code: Code.invalid, message: "The parameters are missing or malformed.")
        }
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try ControlJSON.encode(value)
        } catch {
            throw ControlError(code: Code.failed, message: "The result could not be encoded.")
        }
    }

    /// What a throw of the store becomes. Its own "not there" (a workspace or a row
    /// that went away while the work was awaited) is `not-found`. Anything else is a
    /// refusal, in the store's words, read the way `RemoteServer.activateOutcome`
    /// reads them.
    private static func refusal(_ error: Error) -> ControlError {
        let words = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        switch error as? StoreError {
        case .unknownProject: return noWorkspace
        case .unknownSession: return noRow
        case .terminal, nil: return ControlError(code: Code.failed, message: words)
        }
    }

    private static let noWorkspace = ControlError(code: Code.notFound, message: "No workspace has that id.")
    private static let noRow = ControlError(code: Code.notFound, message: "No terminal has that id.")

    /// The codes a server answers with, as `ControlError` documents them.
    private enum Code {
        static let notFound = "not-found"
        static let invalid = "invalid"
        static let failed = "failed"
        static let unknownMethod = "unknown-method"
    }
}
