import Foundation

/// What a terminal answers a program that asks about it, and how it reports what a
/// program asked of it: the values the libghostty surface resolves from the ghostty
/// configuration, handed to the server's own model (`GhosttyVtTerminal`), which is
/// the one answerer of a terminal's queries.
///
/// Plain values, so the core needs no GhosttyKit type to hold them. The frontend
/// reads them from the configuration the surface loads and hands them in again when
/// Settings reloads it; `ghosttyDefault` is what that configuration resolves to when
/// the user configured nothing.
package struct TerminalProfile: Equatable, Sendable {
    package struct RGB: Equatable, Sendable {
        package var r, g, b: UInt8
        package init(r: UInt8, g: UInt8, b: UInt8) {
            self.r = r
            self.g = g
            self.b = b
        }
    }

    /// One cell, in device pixels.
    package struct CellPixels: Equatable, Sendable {
        package var width, height: UInt32
        package init(width: UInt32, height: UInt32) {
            self.width = width
            self.height = height
        }
    }

    /// What `CSI ? 996 n` answers.
    package enum ColorScheme: Equatable, Sendable { case light, dark }

    /// `CSI c`: the conformance level, then the features. `[62, 22, 52]` answers
    /// `CSI ? 62 ; 22 ; 52 c`. 52 (clipboard) is there while `clipboard-write` is
    /// not `deny`, as the surface has it.
    package var primaryAttributes: [UInt16]
    /// `CSI > c`: device type, firmware version, cartridge. Missing values are zero.
    package var secondaryAttributes: [UInt16]
    /// `CSI > q`: the text between `DCS > |` and `ST`. Empty answers the library's
    /// own `libghostty`.
    package var xtversion: String
    /// ENQ (0x05): `enquiry-response`. Empty answers nothing.
    package var enquiry: [UInt8]
    package var colorScheme: ColorScheme
    /// `OSC 10 ; ?`.
    package var foreground: RGB
    /// `OSC 11 ; ?`.
    package var background: RGB
    /// `OSC 12 ; ?`, nil when `cursor-color` is unset.
    package var cursor: RGB?
    /// `OSC 4 ; n ; ?`, exactly 256 entries. A shorter list is completed from
    /// `ghosttyDefault`'s and a longer one cut, when it is applied.
    package var palette: [RGB]
    /// The cell in device pixels, for `CSI 14 t`, `CSI 16 t` and the in band size
    /// report (mode 2048). Nil reports zero pixels.
    package var cellPixels: CellPixels?
    /// Whether mode 2027 starts on and comes back on after a full reset:
    /// `grapheme-width-method` is not `legacy`.
    package var graphemeClustering: Bool
    /// `desktop-notifications`: whether `OSC 9` and `OSC 777` are reported at all.
    package var desktopNotifications: Bool
    /// XTGETTCAP's `TN` (`DCS + q 544e ST`): the terminfo name the children run
    /// as, which is the `TERM` the pty hands them (`RawPTY.terminalType`). Empty
    /// answers nothing.
    package var terminfoName: String

    package init(primaryAttributes: [UInt16], secondaryAttributes: [UInt16], xtversion: String,
                 enquiry: [UInt8], colorScheme: ColorScheme, foreground: RGB, background: RGB,
                 cursor: RGB?, palette: [RGB], cellPixels: CellPixels?, graphemeClustering: Bool,
                 desktopNotifications: Bool, terminfoName: String = RawPTY.terminalType) {
        self.primaryAttributes = primaryAttributes
        self.secondaryAttributes = secondaryAttributes
        self.xtversion = xtversion
        self.enquiry = enquiry
        self.colorScheme = colorScheme
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.palette = palette
        self.cellPixels = cellPixels
        self.graphemeClustering = graphemeClustering
        self.desktopNotifications = desktopNotifications
        self.terminfoName = terminfoName
    }

    /// libghostty's defaults as Wietty's surface resolves them with no user
    /// configuration, read from the pinned libghostty (1.3.2-HEAD-+35e1a0160) with
    /// `ghostty_config_get` on a configuration that loaded no file, and from the
    /// answers that are literals in its binary. A new pin of libghostty can change
    /// any of these, and the frontend's profile test (an empty file gives this
    /// value) is what notices.
    package static let ghosttyDefault = TerminalProfile(
        primaryAttributes: [62, 22, 52],
        secondaryAttributes: [1, 10, 0],
        xtversion: "ghostty 1.3.2-HEAD-+35e1a0160",
        enquiry: [],
        colorScheme: .light,
        foreground: RGB(r: 0xFF, g: 0xFF, b: 0xFF),
        background: RGB(r: 0x28, g: 0x2C, b: 0x34),
        cursor: nil,
        palette: defaultPalette,
        cellPixels: nil,
        graphemeClustering: true,
        desktopNotifications: true)

    /// Ghostty's sixteen named colours, then the xterm colour cube and the grey
    /// ramp, which Ghostty keeps as xterm has them (`palette-generate` is off by
    /// default).
    private static let defaultPalette: [RGB] = {
        let named: [UInt32] = [
            0x1D1F21, 0xCC6666, 0xB5BD68, 0xF0C674, 0x81A2BE, 0xB294BB, 0x8ABEB7, 0xC5C8C6,
            0x666666, 0xD54E53, 0xB9CA4A, 0xE7C547, 0x7AA6DA, 0xC397D8, 0x70C0B1, 0xEAEAEA,
        ]
        var palette = named.map { RGB(r: UInt8($0 >> 16), g: UInt8(($0 >> 8) & 0xFF), b: UInt8($0 & 0xFF)) }
        func level(_ step: Int) -> UInt8 { step == 0 ? 0 : UInt8(step * 40 + 55) }
        for r in 0..<6 {
            for g in 0..<6 {
                for b in 0..<6 { palette.append(RGB(r: level(r), g: level(g), b: level(b))) }
            }
        }
        for step in 0..<24 {
            let grey = UInt8(step * 10 + 8)
            palette.append(RGB(r: grey, g: grey, b: grey))
        }
        return palette
    }()
}

/// What a terminal's model reports from the bytes a program wrote, in the shape
/// `GhosttyMonitor` turns into its events.
package enum TerminalModelEvent: Equatable, Sendable {
    /// `OSC 0` or `OSC 2`.
    case title(String)
    /// BEL, and a notification with no body.
    case bell
    /// `OSC 9` or `OSC 777`, while `desktopNotifications` is on. The title is empty
    /// when the sequence carried none.
    case notification(title: String, body: String)
}

/// Where a model's answers and reports go.
///
/// Both are called on the thread that wrote the bytes (the pty's read thread for a
/// terminal's output, the caller of `resize` for a size report), inside the model's
/// lock and, for output, the hub's session lock. A callback never waits, never
/// takes another lock than `SharedTerminalState`'s, never calls into the model or
/// the hub, and reaches the main actor only by `DispatchQueue.main.async`.
package struct TerminalModelEffects: Sendable {
    /// Bytes for the pty, an answer to a query, in the order the queries came.
    package var reply: @Sendable ([UInt8]) -> Void
    package var report: @Sendable (TerminalModelEvent) -> Void

    package init(reply: @escaping @Sendable ([UInt8]) -> Void,
                 report: @escaping @Sendable (TerminalModelEvent) -> Void) {
        self.reply = reply
        self.report = report
    }

    /// Answers nothing and reports nothing: a model kept for its screen alone, such
    /// as a test's or a viewer's copy.
    package static let silent = TerminalModelEffects(reply: { _ in }, report: { _ in })
}
