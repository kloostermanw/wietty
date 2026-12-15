import Foundation
import Testing
@testable import WiettyCore

@Suite struct SettingsDirectoryTests {
    private let sandbox = URL(fileURLWithPath: "/tmp/sandbox")

    @Test func theTestHostWinsOverTheEnvironment() {
        let url = SettingsDirectory.resolve(testHost: true, sandbox: sandbox,
                                            environment: ["WIETTY_CONFIG_DIR": "/elsewhere"], home: "/Users/x")
        #expect(url == sandbox)
    }

    @Test func theEnvironmentMovesTheDirectory() {
        let url = SettingsDirectory.resolve(testHost: false, sandbox: sandbox,
                                            environment: ["WIETTY_CONFIG_DIR": "/elsewhere"], home: "/Users/x")
        #expect(url.path == "/elsewhere")
    }

    @Test func anEmptyVariableIsNoVariable() {
        let url = SettingsDirectory.resolve(testHost: false, sandbox: sandbox,
                                            environment: ["WIETTY_CONFIG_DIR": ""], home: "/Users/x")
        #expect(url.path == "/Users/x/.config/wietty")
    }

    @Test func theDefaultIsTheHomeDirectorysConfig() {
        let url = SettingsDirectory.resolve(testHost: false, sandbox: sandbox, environment: [:], home: "/Users/x")
        #expect(url.path == "/Users/x/.config/wietty")
    }

    /// Making the sandbox empties it, so a process that is no test host must not make it:
    /// a server or an app launched beside a test run, with the same `TMPDIR`, would
    /// remove that run's settings, lock and sockets.
    @Test func aProcessThatIsNoTestHostNeverMakesTheSandbox() {
        var made = false
        _ = SettingsDirectory.resolve(testHost: false, sandbox: { made = true; return sandbox }(),
                                      environment: [:], home: "/Users/x")
        _ = SettingsDirectory.resolve(testHost: false, sandbox: { made = true; return sandbox }(),
                                      environment: ["WIETTY_CONFIG_DIR": "/elsewhere"], home: "/Users/x")
        #expect(!made)
    }

    @Test func theEnvironmentMeansTheDirectoryIsMoved() {
        #expect(SettingsDirectory.isMoved(testHost: false, environment: ["WIETTY_CONFIG_DIR": "/x"]))
    }

    @Test func anEmptyVariableOrNoneIsNotMoved() {
        #expect(!SettingsDirectory.isMoved(testHost: false, environment: ["WIETTY_CONFIG_DIR": ""]))
        #expect(!SettingsDirectory.isMoved(testHost: false, environment: [:]))
    }

    @Test func aTestHostIsNeverMoved() {
        #expect(!SettingsDirectory.isMoved(testHost: true, environment: ["WIETTY_CONFIG_DIR": "/x"]))
        #expect(!SettingsDirectory.isMoved)
    }

    @Test func aRunOfTheSuiteResolvesToTheSandbox() {
        #expect(SettingsDirectory.url == TestHost.sandbox)
        #expect(WiettyConfigFile.defaultURL == TestHost.sandbox.appendingPathComponent("config"))
    }
}
