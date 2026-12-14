import Foundation
import WiettyShared

/// A value of `terminal.set_profile` the server will not answer a program with. `field`
/// is the field's name on the wire (`color_scheme`, `cell_pixels`), for the refusal's
/// message.
package struct TerminalProfileRefusal: Error, Equatable {
    package let field: String

    package init(field: String) {
        self.field = field
    }
}

/// A profile as `terminal.set_profile` carries it, and back.
///
/// Colours travel as lower case `#rrggbb` and are read in either case; the answer to
/// ENQ as base64. `terminfoName` does not travel: it is the `TERM` the server's pty
/// hands its children, so the server fills in its own.
extension TerminalProfile {
    /// The most bytes `xtversion` (UTF-8) and the decoded `enquiry` may hold.
    private static let maxTextBytes = 256
    /// The most numbers an attribute list may hold.
    private static let maxAttributes = 16

    /// Throws `TerminalProfileRefusal` for a value the server refuses. A palette of
    /// another length than 256 is not refused: it is completed from `ghosttyDefault`'s
    /// and cut, as the model does when the profile is applied.
    package init(settings: TerminalProfileSettings) throws {
        let primary = try Self.attributes(settings.primaryAttributes, field: "primary_attributes")
        let secondary = try Self.attributes(settings.secondaryAttributes, field: "secondary_attributes")
        guard settings.xtversion.utf8.count <= Self.maxTextBytes else {
            throw TerminalProfileRefusal(field: "xtversion")
        }
        guard let enquiry = Data(base64Encoded: settings.enquiry), enquiry.count <= Self.maxTextBytes else {
            throw TerminalProfileRefusal(field: "enquiry")
        }
        let scheme: ColorScheme
        switch settings.colorScheme {
        case "light": scheme = .light
        case "dark": scheme = .dark
        default: throw TerminalProfileRefusal(field: "color_scheme")
        }
        let foreground = try Self.colour(settings.foreground, field: "foreground")
        let background = try Self.colour(settings.background, field: "background")
        let cursor = try settings.cursor.map { try Self.colour($0, field: "cursor") }
        var palette = try settings.palette.map { try Self.colour($0, field: "palette") }
        let full = Self.ghosttyDefault.palette
        if palette.count < full.count { palette += full[palette.count...] }
        palette = Array(palette.prefix(full.count))
        var cell: CellPixels?
        if let pixels = settings.cellPixels {
            let range = 1...Int(UInt32.max)
            guard range.contains(pixels.width), range.contains(pixels.height) else {
                throw TerminalProfileRefusal(field: "cell_pixels")
            }
            cell = CellPixels(width: UInt32(pixels.width), height: UInt32(pixels.height))
        }
        self.init(primaryAttributes: primary, secondaryAttributes: secondary, xtversion: settings.xtversion,
                  enquiry: Array(enquiry), colorScheme: scheme, foreground: foreground,
                  background: background, cursor: cursor, palette: palette, cellPixels: cell,
                  graphemeClustering: settings.graphemeClustering,
                  desktopNotifications: settings.desktopNotifications)
    }

    /// The profile as `terminal.set_profile` carries it.
    package var settings: TerminalProfileSettings {
        TerminalProfileSettings(
            primaryAttributes: primaryAttributes.map(Int.init),
            secondaryAttributes: secondaryAttributes.map(Int.init),
            xtversion: xtversion,
            enquiry: Data(enquiry).base64EncodedString(),
            colorScheme: colorScheme == .light ? "light" : "dark",
            foreground: Self.hex(foreground),
            background: Self.hex(background),
            cursor: cursor.map(Self.hex),
            palette: palette.map(Self.hex),
            cellPixels: cellPixels.map { .init(width: Int($0.width), height: Int($0.height)) },
            graphemeClustering: graphemeClustering,
            desktopNotifications: desktopNotifications)
    }

    private static func attributes(_ values: [Int], field: String) throws -> [UInt16] {
        guard values.count <= maxAttributes else { throw TerminalProfileRefusal(field: field) }
        return try values.map {
            guard let value = UInt16(exactly: $0) else { throw TerminalProfileRefusal(field: field) }
            return value
        }
    }

    /// `#rrggbb`, in either case: exactly seven characters, `#` then six hex digits.
    private static func colour(_ text: String, field: String) throws -> RGB {
        let digits = Array(text.utf8.dropFirst())
        guard text.utf8.count == 7, text.utf8.first == UInt8(ascii: "#"),
              digits.allSatisfy({ hexDigit($0) != nil }) else {
            throw TerminalProfileRefusal(field: field)
        }
        func byte(_ at: Int) -> UInt8 { hexDigit(digits[at])! << 4 | hexDigit(digits[at + 1])! }
        return RGB(r: byte(0), g: byte(2), b: byte(4))
    }

    private static func hexDigit(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    private static func hex(_ colour: RGB) -> String {
        "#" + [colour.r, colour.g, colour.b].map { String(format: "%02x", $0) }.joined()
    }
}
