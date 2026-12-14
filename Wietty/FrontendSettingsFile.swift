import Foundation
import WiettyCore

/// The one reader and writer of `frontend`, the file of the settings that are this
/// Mac's window's and not the server's (`UIPreferences`): the bell's sound, the
/// sidebar's width and its colours. In `config`'s format, beside it.
///
/// Until phase 5 these lines were in `config`, written by the core's writer. A launch
/// that finds no `frontend` reads them from `config` once and writes them here. They
/// stay in `config`, unread: the core keeps a line no source of its writer owns
/// (`SettingsWriter.preservingUnowned`), and removing them at once could lose them
/// when this file cannot be written.
@MainActor
final class FrontendSettingsFile {
    static var defaultURL: URL { SettingsDirectory.url.appendingPathComponent("frontend") }

    private let file: WiettyConfigFile
    /// False after a launch that could not read the file, so an unreadable file is
    /// left for the user to fix rather than overwritten with defaults. False too when
    /// there was no file and `config` could not be read: the move waits for the launch
    /// that can read it, rather than a change now writing a file it would never make.
    private let persistable: Bool
    /// The window's values at launch, after the move from `config` when there was no file.
    let values: [String: String]
    /// "Could not read the window's settings." when the file was there and unreadable.
    let readFailure: String?

    init(url: URL = FrontendSettingsFile.defaultURL, config: WiettyConfigFile = WiettyConfigFile()) {
        let file = WiettyConfigFile(url: url)
        self.file = file
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                values = try file.read().filter { UIPreferencesKeys.all.contains($0.key) }
                readFailure = nil
                persistable = true
            } catch {
                values = [:]
                readFailure = "Could not read the window's settings."
                persistable = false
            }
            return
        }
        // No sentence when `config` cannot be read: the store reports that itself.
        guard let held = try? config.read() else {
            values = [:]
            readFailure = nil
            persistable = false
            return
        }
        let moved = held.filter { UIPreferencesKeys.all.contains($0.key) }
        values = moved
        readFailure = nil
        persistable = true
        if !moved.isEmpty {
            // Sorted so the first file has one order whatever the dictionary's was.
            try? file.write(moved.sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value) },
                            managedKeys: UIPreferencesKeys.all)
        }
    }

    /// Writes the pairs. Returns the failure's sentence, or nil. Writes nothing after a
    /// read failure, of this file or of the `config` it would have moved from. A key of the window's that the pairs leave out loses its line,
    /// which is how a setting back at its default leaves the file.
    func write(_ pairs: [(key: String, value: String)]) -> String? {
        guard persistable else { return nil }
        do {
            try file.write(pairs, managedKeys: UIPreferencesKeys.all)
            return nil
        } catch {
            return "Could not save the window's settings: \(error.localizedDescription)"
        }
    }
}
