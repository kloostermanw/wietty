import Foundation
import Testing
import WiettyShared
@testable import Wietty

/// A control link a test holds the server's end of: what the store sent is kept, and
/// the test says what arrives.
final class FakeControlLink: ControlLink, @unchecked Sendable {
    let events: AsyncStream<ControlLinkEvent>
    private let continuation: AsyncStream<ControlLinkEvent>.Continuation
    private let lock = NSLock()
    private var sentMessages: [ControlMessage] = []
    private var closed = false

    init() {
        (events, continuation) = AsyncStream.makeStream(of: ControlLinkEvent.self, bufferingPolicy: .unbounded)
    }

    /// Everything the store sent on this link, in order.
    var sent: [ControlMessage] { lock.withLock { sentMessages } }

    func start() {}

    func send(_ message: ControlMessage) {
        lock.withLock { if !closed { sentMessages.append(message) } }
    }

    /// The store's own end, and the server's (`drop`): one `.closed`, once.
    func stop() {
        let first = lock.withLock { () -> Bool in
            defer { closed = true }
            return !closed
        }
        guard first else { return }
        continuation.yield(.closed)
        continuation.finish()
    }

    func arrive(_ message: ControlMessage) {
        continuation.yield(.message(message))
    }
}

/// One request a store sent.
struct SentRequest: Equatable {
    let id: Int
    let method: String
    let params: String
}

/// The package's real `WorkspaceStore` on `FakeControlLink`s, with the server's side
/// in the test's hands: the handshake, the states, and the answer to each request.
///
/// Every wait is for something the test has caused, bounded by `controlUntil`. The
/// store's retry after a drop is an hour away, so a dropped store stays dropped.
@MainActor
final class ServedStore {
    private final class Links {
        var all: [FakeControlLink] = []
    }

    let store: WorkspaceStore
    private let links = Links()

    init(connection: RemoteConnection? = nil) {
        let links = links
        store = WorkspaceStore(connection: connection,
                               makeLink: {
                                   let link = FakeControlLink()
                                   links.all.append(link)
                                   return link
                               },
                               requestTimeout: .seconds(3600), retryDelay: .seconds(3600))
    }

    private var link: FakeControlLink { links.all[links.all.count - 1] }

    /// Starts the store and serves it the handshake and a first state.
    func connect(_ workspaces: [Workspace] = [],
                 sourceLocation: SourceLocation = #_sourceLocation) async {
        store.start()
        link.arrive(.hello(protocolVersion: ControlProtocol.version))
        await send(workspaces, sourceLocation: sourceLocation)
        await controlUntil("the store connecting", sourceLocation: sourceLocation) { [store] in
            store.state == .connected
        }
    }

    /// Starts the store and says hello, with no state: the store stays connecting
    /// until a state is served (`send`) or the link drops (`drop`).
    func greet() {
        store.start()
        link.arrive(.hello(protocolVersion: ControlProtocol.version))
    }

    /// Serves a state, and returns when the store holds it.
    func send(_ workspaces: [Workspace], sourceLocation: SourceLocation = #_sourceLocation) async {
        link.arrive(.state(part: ControlPart.workspaces, value: try! ControlJSON.encode(workspaces)))
        await controlUntil("the state arriving", sourceLocation: sourceLocation) { [store] in
            store.workspaces == workspaces
        }
    }

    /// Serves a `groups` part, which is what makes the store offer management, and
    /// returns when the store holds it.
    func send(groups: GroupList, sourceLocation: SourceLocation = #_sourceLocation) async {
        link.arrive(.state(part: ControlPart.groups, value: try! ControlJSON.encode(groups)))
        await controlUntil("the groups arriving", sourceLocation: sourceLocation) { [store] in
            store.groups == groups
        }
    }

    /// Serves a `jobs` part, which is what makes the store offer jobs and their logs,
    /// and returns when the store holds it.
    func send(jobs: [JobWorkspace], sourceLocation: SourceLocation = #_sourceLocation) async {
        link.arrive(.state(part: ControlPart.jobs, value: try! ControlJSON.encode(jobs)))
        await controlUntil("the jobs arriving", sourceLocation: sourceLocation) { [store] in
            store.jobs == jobs
        }
    }

    /// Serves a `config` part, which is what makes the store offer config, and
    /// returns when the store holds it.
    func send(config: [WorkspaceConfigState], sourceLocation: SourceLocation = #_sourceLocation) async {
        link.arrive(.state(part: ControlPart.config, value: try! ControlJSON.encode(config)))
        await controlUntil("the config arriving", sourceLocation: sourceLocation) { [store] in
            store.config == config
        }
    }

    /// Serves a `settings` part, which only the local socket sends, and returns when the
    /// store holds it.
    func send(settings: ServerSettings, sourceLocation: SourceLocation = #_sourceLocation) async {
        link.arrive(.state(part: ControlPart.settings, value: try! ControlJSON.encode(settings)))
        await controlUntil("the settings arriving", sourceLocation: sourceLocation) { [store] in
            store.settings == settings
        }
    }

    /// Serves an `agents` part, and returns when the store holds it.
    func send(agents: [Agent], sourceLocation: SourceLocation = #_sourceLocation) async {
        link.arrive(.state(part: ControlPart.agents, value: try! ControlJSON.encode(agents)))
        await controlUntil("the agents arriving", sourceLocation: sourceLocation) { [store] in
            store.agents == agents
        }
    }

    /// Serves a `notices` part, which only the local socket sends, and returns when the
    /// store holds it.
    func send(notices: [ServerNotice], sourceLocation: SourceLocation = #_sourceLocation) async {
        link.arrive(.state(part: ControlPart.notices, value: try! ControlJSON.encode(notices)))
        await controlUntil("the notices arriving", sourceLocation: sourceLocation) { [store] in
            store.notices == notices
        }
    }

    /// This Mac's own section's store as the window has it: connected, with a
    /// `settings` part.
    static func local(_ settings: ServerSettings = .sample) async -> ServedStore {
        let served = ServedStore()
        await served.connect()
        await served.send(settings: settings)
        return served
    }

    /// The requests the store sent on its current link, in order.
    var requests: [SentRequest] {
        link.sent.compactMap { message in
            guard case let .request(id, method, params) = message else { return nil }
            return SentRequest(id: id, method: method, params: String(decoding: params, as: UTF8.self))
        }
    }

    /// Waits until the store has sent `count` requests, and answers the last of them.
    func request(_ count: Int = 1, sourceLocation: SourceLocation = #_sourceLocation) async -> SentRequest? {
        await controlUntil("request \(count)", sourceLocation: sourceLocation) { [self] in
            requests.count >= count
        }
        return requests.count >= count ? requests[count - 1] : nil
    }

    func answer(_ request: SentRequest?, _ json: String = "{}") {
        guard let request else { return }
        link.arrive(.response(id: request.id, outcome: .success(Data(json.utf8))))
    }

    func fail(_ request: SentRequest?, _ error: ControlError) {
        guard let request else { return }
        link.arrive(.response(id: request.id, outcome: .failure(error)))
    }

    /// The server tells of an event, as an `event` message on the current link.
    func event(_ event: ControlEvent) {
        link.arrive(try! event.message())
    }

    /// The server goes away: the link closes under the store.
    func drop() {
        link.stop()
    }
}

extension ServerSettings {
    /// A `settings` part as the local socket sends it: the defaults, remote access on and
    /// the MCP server running.
    static let sample = ServerSettings(
        scrollbackLines: 10_000,
        checkIntervals: CheckIntervalsValue(fast: 15, normal: 60, slow: 300),
        notificationSource: "osc-9-777",
        remote: RemoteAccessState(enabled: true, port: 7434),
        mcp: MCPState(port: 7433, status: MCPState.Status.running, statusPort: 7433))
}
