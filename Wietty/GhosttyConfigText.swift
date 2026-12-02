import Foundation
import WiettyCore

/// One `key = value` line of a Ghostty configuration file, as `GhosttyPadding` and
/// `GhosttyConfigText` both read it: surrounding whitespace trimmed, a `#` comment line
/// and a line with no `=` skipped, a value in double quotes unquoted.
struct GhosttyConfigLine: Equatable {
    var key: String
    var value: String

    static func parse(_ line: String) -> GhosttyConfigLine? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return nil }
        let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
        var value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return GhosttyConfigLine(key: key, value: value)
    }
}

/// The two keys the model answers with that libghostty will not give back, read from
/// the configuration's files as `GhosttyPadding` reads the padding.
///
/// `ghostty_config_get` answers false and writes nothing for `cursor-color` and for
/// `enquiry-response` (measured on the pinned 1.3.2, against a file that set both),
/// so a profile read through it alone would answer `OSC 12` with nothing and `ENQ`
/// with nothing whatever the user configured. Everything else in the profile comes
/// from libghostty.
///
/// A `theme` is resolved as libghostty does at `ghostty_config_finalize`: the theme's
/// own keys first, then the user's own lines over them. The theme is the last `theme`
/// line of the files, a bare name looked up in the user's themes directory
/// (`$XDG_CONFIG_HOME/ghostty/themes`, else `~/.config/ghostty/themes`), or an
/// absolute path. `light:X,dark:Y` takes the light one, which is what the config
/// resolves to before a surface is told the system appearance and what the profile's
/// `colorScheme` (`.light`) already assumes. This app ships no themes directory (it
/// does not set libghostty's resources directory), so a theme only a Ghostty.app
/// install carries is not found.
///
/// Not understood, so the key is left unset (an `OSC 12` query is then answered with
/// nothing, where the surface would answer): an X11 colour name for `cursor-color`
/// (`red`), `cell-foreground` and `cell-background`, a theme that cannot be found, and
/// `config-file` includes (the host does not load them either). `cursor-color` is read
/// as `#rrggbb`, `rrggbb` or `#rgb`; `enquiry-response` as plain text.
struct GhosttyConfigText: Equatable {
    var cursorColor: TerminalProfile.RGB?
    var enquiryResponse = ""

    /// What a configuration made of `files`, loaded in this order, says. A file that
    /// does not exist sets nothing.
    static func resolve(files: [URL], themesDirectory: URL = defaultThemesDirectory()) -> GhosttyConfigText {
        let lines = files.flatMap { file -> [GhosttyConfigLine] in
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
            return text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .compactMap { GhosttyConfigLine.parse(String($0)) }
        }
        var values = GhosttyConfigText()
        if let name = lines.last(where: { $0.key == "theme" })?.value,
           let theme = themeFile(named: name, in: themesDirectory),
           let text = try? String(contentsOf: theme, encoding: .utf8) {
            for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                if let parsed = GhosttyConfigLine.parse(String(line)) { values.apply(parsed) }
            }
        }
        for line in lines { values.apply(line) }
        return values
    }

    /// The files the host's own configuration loads: Ghostty's default ones, then
    /// Wietty's overlay (`GhosttySurfaceHost.buildConfig`).
    static func resolveHostConfiguration() -> GhosttyConfigText {
        resolve(files: GhosttyPadding.defaultFiles() + [GhosttyOverrideFile.defaultURL])
    }

    static func defaultThemesDirectory(environment: [String: String] = ProcessInfo.processInfo.environment,
                                       home: URL = URL(fileURLWithPath: NSHomeDirectory())) -> URL {
        let xdg = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".config")
        return xdg.appendingPathComponent("ghostty/themes")
    }

    /// The file a `theme` value names: an absolute path as it is, a name in `directory`.
    /// The pair form takes its light half.
    static func themeFile(named value: String, in directory: URL) -> URL? {
        var name = value
        if name.hasPrefix("light:") || name.hasPrefix("dark:") {
            let halves = name.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let light = halves.first(where: { $0.hasPrefix("light:") }) else { return nil }
            name = String(light.dropFirst("light:".count))
        }
        guard !name.isEmpty else { return nil }
        let url = name.hasPrefix("/") ? URL(fileURLWithPath: name) : directory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    mutating func apply(line: String) {
        if let parsed = GhosttyConfigLine.parse(line) { apply(parsed) }
    }

    private mutating func apply(_ line: GhosttyConfigLine) {
        switch line.key {
        case "cursor-color": cursorColor = Self.color(line.value)
        case "enquiry-response": enquiryResponse = line.value
        default: break
        }
    }

    private static func color(_ text: String) -> TerminalProfile.RGB? {
        var digits = Substring(text)
        if digits.hasPrefix("#") { digits = digits.dropFirst() }
        if digits.count == 3 { digits = Substring(digits.flatMap { [$0, $0] }.map(String.init).joined()) }
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        return .init(r: UInt8(value >> 16), g: UInt8((value >> 8) & 0xFF), b: UInt8(value & 0xFF))
    }
}
