import Foundation
import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// `terminal.set_profile` through `handle`: a local only method, which hands a valid profile
/// to whoever owns the terminals and refuses one the server would not answer with.
@MainActor
@Suite struct ControlDispatcherProfileTests {
    private final class Received {
        var calls: [(TerminalProfile, TerminalProfileSettings)] = []
    }

    @MainActor private struct Rig {
        let store: ProjectStore
        let dispatcher: ControlDispatcher
        let received = Received()

        init() {
            store = SettingsFixture(config: .temporary()).store
            dispatcher = ControlDispatcher(store: store, primaryAddress: { nil })
            let received = received
            dispatcher.onTerminalProfile = { received.calls.append(($0, $1)) }
        }

        func ask(_ settings: TerminalProfileSettings, local: Bool = true) async throws -> Result<Data, ControlError> {
            await dispatcher.handle(method: ControlMethod.terminalSetProfile,
                                    params: try ControlJSON.encode(settings), local: local)
        }

        func askRaw(_ json: String, local: Bool = true) async -> Result<Data, ControlError> {
            await dispatcher.handle(method: ControlMethod.terminalSetProfile, params: Data(json.utf8), local: local)
        }
    }

    private func failure(_ result: Result<Data, ControlError>) -> ControlError? {
        if case let .failure(error) = result { return error }
        return nil
    }

    @Test func aLocalSessionsProfileIsHandedOnAndAnsweredWithAnEmptyObject() async throws {
        let rig = Rig()
        let settings = TerminalProfileSettingsTests.unusual.settings
        let answer = try await rig.ask(settings)
        #expect(try answer.get() == ControlJSON.emptyObject)
        #expect(rig.received.calls.count == 1)
        #expect(rig.received.calls.first?.0 == TerminalProfileSettingsTests.unusual)
        #expect(rig.received.calls.first?.1 == settings)
    }

    @Test func aSessionThatIsNotLocalIsAnsweredAsForAMethodThatDoesNotExist() async throws {
        let rig = Rig()
        let answer = try await rig.ask(TerminalProfileSettingsTests.unusual.settings, local: false)
        let expected = await rig.dispatcher.handle(method: "no.such.method", params: Data("{}".utf8), local: false)
        #expect(failure(answer)?.code == "unknown-method")
        #expect(failure(answer) == failure(expected))
        #expect(rig.received.calls.isEmpty)
    }

    @Test func theMethodIsLocalOnly() {
        #expect(ControlDispatcher.localOnlyMethods.contains(ControlMethod.terminalSetProfile))
    }

    /// The code is the dispatcher's own for a request it will not carry out as asked
    /// (`invalid`), and the message names the field in the wire's words.
    @Test func aRefusedValueIsAnsweredInvalidAndHandsNothingOn() async throws {
        let rig = Rig()
        var settings = TerminalProfileSettingsTests.unusual.settings
        settings.foreground = "red"
        let answer = try await rig.ask(settings)
        #expect(failure(answer)?.code == ControlErrorCode.invalid)
        #expect(failure(answer)?.message == "Invalid foreground.")
        #expect(rig.received.calls.isEmpty)

        settings = TerminalProfileSettingsTests.unusual.settings
        settings.colorScheme = "sepia"
        #expect(failure(try await rig.ask(settings))?.message == "Invalid color_scheme.")
        #expect(rig.received.calls.isEmpty)
    }

    /// As for any method whose params cannot be decoded.
    @Test(arguments: ["[]", "this is not json", #"{"xtversion":"x"}"#])
    func paramsThatAreNotAProfileAreAnsweredAsMalformed(json: String) async {
        let rig = Rig()
        let answer = await rig.askRaw(json)
        let other = await rig.dispatcher.handle(method: ControlMethod.noticeDismiss, params: Data(json.utf8), local: true)
        #expect(failure(answer)?.code == ControlErrorCode.invalid)
        #expect(failure(answer) == failure(other))
        #expect(rig.received.calls.isEmpty)
    }
}
