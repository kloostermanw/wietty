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

    @Test func aRunOfTheSuiteResolvesToTheSandbox() {
        #expect(SettingsDirectory.url == TestHost.sandbox)
        #expect(WiettyConfigFile.defaultURL == TestHost.sandbox.appendingPathComponent("config"))
    }
}
