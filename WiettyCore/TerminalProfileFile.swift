import Foundation
import WiettyShared

/// `terminal-profile.json` in the settings directory: the last profile the window sent
/// over `terminal.set_profile`, kept so the server's terminals start with it on the
/// next launch, before the window has connected and sent the current one.
///
/// The file holds the wire object as it arrived, in snake case. It is the server's own:
/// nobody is meant to edit it, and one that cannot be used is simply not used.
package struct TerminalProfileFile: Sendable {
    package static var defaultURL: URL {
        SettingsDirectory.url.appendingPathComponent("terminal-profile.json")
    }

    package let url: URL

    package init(url: URL = TerminalProfileFile.defaultURL) {
        self.url = url
    }

    /// The saved profile, or `ghosttyDefault` for a file that is missing, cannot be
    /// decoded or holds a value the server refuses. Raises nothing: the window sends
    /// the current profile as soon as it connects.
    package func read() -> TerminalProfile {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let data = try? Data(contentsOf: url),
              let settings = try? decoder.decode(TerminalProfileSettings.self, from: data),
              let profile = try? TerminalProfile(settings: settings) else { return .ghosttyDefault }
        return profile
    }

    /// Writes `settings` atomically, making the directory when it is missing.
    package func write(_ settings: TerminalProfileSettings) throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(settings)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
