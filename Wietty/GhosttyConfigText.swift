import Foundation
import WiettyCore

/// The two keys the model answers with that libghostty will not give back, read from
/// the configuration files as `GhosttyPadding` reads the padding.
///
/// `ghostty_config_get` answers false and writes nothing for `cursor-color` and for
/// `enquiry-response` (measured on the pinned 1.3.2, against a file that set both),
/// so a profile read through it alone would answer `OSC 12` with nothing and `ENQ`
/// with nothing whatever the user configured. Everything else in the profile comes
/// from libghostty.
///
/// Only what a Ghostty file can say plainly is understood: `cursor-color` as
/// `#rrggbb`, `rrggbb` or `#rgb` (a colour name, `cell-foreground` or
/// `cell-background` leaves it unset, which answers nothing), `enquiry-response` as
/// text, with or without quotes. The last line of the last file wins, and an empty
/// value puts the key back to unset, as in Ghostty. `config-file` includes are not
/// followed, because the host does not load them either.
struct GhosttyConfigText: Equatable {
    var cursorColor: TerminalProfile.RGB?
    var enquiryResponse = ""

    /// What a configuration made of `files`, loaded in this order, says. A file that
    /// does not exist sets nothing.
    static func resolve(files: [URL]) -> GhosttyConfigText {
        var values = GhosttyConfigText()
        for file in files {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                values.apply(line: String(line))
            }
        }
        return values
    }

    /// The files the host's own configuration loads: Ghostty's default ones, then
    /// Wietty's overlay (`GhosttySurfaceHost.buildConfig`).
    static func resolveHostConfiguration() -> GhosttyConfigText {
        resolve(files: GhosttyPadding.defaultFiles() + [GhosttyOverrideFile.defaultURL])
    }

    mutating func apply(line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return }
        let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
        var value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        switch key {
        case "cursor-color": cursorColor = Self.color(value)
        case "enquiry-response": enquiryResponse = value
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
