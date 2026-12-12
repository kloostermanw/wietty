import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// `notice.dismiss` through `handle`: a local only method, like the seven of the settings and
/// the agents.
@MainActor
@Suite struct ControlDispatcherNoticeTests {
    @MainActor private struct Rig {
        let store: ProjectStore
        let dispatcher: ControlDispatcher

        init() {
            store = SettingsFixture(config: .temporary()).store
            dispatcher = ControlDispatcher(store: store, primaryAddress: { nil })
        }

        func dismiss(_ notice: UUID, local: Bool = true) async throws -> Result<Data, ControlError> {
            await dispatcher.handle(method: ControlMethod.noticeDismiss,
                                    params: try ControlJSON.encode(NoticeParams(notice: notice)), local: local)
        }

        func askRaw(_ json: String, local: Bool = true) async -> Result<Data, ControlError> {
            await dispatcher.handle(method: ControlMethod.noticeDismiss, params: Data(json.utf8), local: local)
        }
    }

    private func isEmptyObject(_ result: Result<Data, ControlError>,
                               sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
        if case let .success(data) = result { return data == ControlJSON.emptyObject }
        Issue.record("not an empty success: \(result)", sourceLocation: sourceLocation)
        return false
    }

    private func failure(_ result: Result<Data, ControlError>) -> ControlError? {
        if case let .failure(error) = result { return error }
        return nil
    }

    @Test func aLocalDismissalRemovesTheNoticeAndAnswersAnEmptyObjectTwice() async throws {
        let rig = Rig()
        let first = try #require(rig.store.notices.raise("first"))
        let second = try #require(rig.store.notices.raise("second"))

        #expect(isEmptyObject(try await rig.dismiss(first)))
        #expect(rig.store.notices.notices.map(\.id) == [second])
        // The notice is gone, which is what was asked.
        #expect(isEmptyObject(try await rig.dismiss(first)))
        #expect(rig.store.notices.notices.map(\.id) == [second])
    }

    @Test func anIdThatWasNeverOpenAnswersAnEmptyObjectAndChangesNothing() async throws {
        let rig = Rig()
        rig.store.notices.raise("stays")
        let open = rig.store.notices.notices

        #expect(isEmptyObject(try await rig.dismiss(UUID())))
        #expect(rig.store.notices.notices == open)
    }

    @Test(arguments: ["valid", "malformed"])
    func aSessionThatIsNotLocalIsAnsweredAsForAMethodThatDoesNotExist(kind: String) async throws {
        let rig = Rig()
        let id = try #require(rig.store.notices.raise("stays"))
        let open = rig.store.notices.notices
        let params = kind == "valid" ? #"{"notice":"\#(id.uuidString)"}"# : "this is not json"

        let answer = await rig.askRaw(params, local: false)
        let expected = await rig.dispatcher.handle(method: "no.such.method", params: Data(params.utf8), local: false)

        #expect(failure(answer) == ControlError(code: "unknown-method", message: "Unknown method."))
        #expect(failure(answer) == failure(expected))
        #expect(rig.store.notices.notices == open)
    }

    @Test func theDefaultIsASessionThatIsNotLocal() async throws {
        let rig = Rig()
        let id = try #require(rig.store.notices.raise("stays"))
        let answer = await rig.dispatcher.handle(method: ControlMethod.noticeDismiss,
                                                 params: try ControlJSON.encode(NoticeParams(notice: id)))
        #expect(failure(answer)?.code == "unknown-method")
        #expect(rig.store.notices.notices.map(\.id) == [id])
    }

    @Test(arguments: [#"{"notice":"not-a-uuid"}"#, "{}", "this is not json", #"{"notice":7}"#])
    func paramsThatDoNotDecodeAreInvalidAndChangeNothing(json: String) async throws {
        let rig = Rig()
        rig.store.notices.raise("stays")
        let open = rig.store.notices.notices

        let answer = await rig.askRaw(json)

        #expect(failure(answer) == ControlError(code: "invalid", message: "The parameters are missing or malformed."))
        #expect(rig.store.notices.notices == open)
    }

    @Test func noticeDismissIsALocalOnlyMethod() {
        #expect(ControlDispatcher.localOnlyMethods.contains(ControlMethod.noticeDismiss))
    }
}
