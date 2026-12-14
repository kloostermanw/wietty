import Foundation
import WiettyCore
@testable import Wietty

/// A store and the window's `UIPreferences`, each on its own file.
///
/// The store writes `config`; the preferences write `frontend`, a file of their own in
/// a unique temporary directory (`frontend`), and move their lines from the store's
/// `config` when that file does not exist yet, as at launch. A test of a relaunch hands
/// the second fixture the first one's `frontend`. A test that wants either
/// usually wants both wired the same way, and wiring it by hand in thirty places is
/// thirty chances to wire it differently.
@MainActor
struct SettingsFixture {
    let store: ProjectStore
    let preferences: UIPreferences
    /// The preferences' own file.
    let frontend: URL

    init(defaults: UserDefaults = UserDefaults(suiteName: "test.\(UUID().uuidString)")!,
         config: WiettyConfigFile? = nil,
         service: TerminalService = FakeTerminalService(),
         frontend: URL? = nil) {
        let store = ProjectStore(defaults: defaults, config: config, service: service)
        self.store = store
        let frontend = frontend ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("frontend-\(UUID().uuidString)")
            .appendingPathComponent("frontend")
        self.frontend = frontend
        self.preferences = UIPreferences(
            file: FrontendSettingsFile(url: frontend, config: config ?? store.configFile))
    }
}
