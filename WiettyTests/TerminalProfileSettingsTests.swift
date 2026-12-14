import Foundation
import Testing
import WiettyCore
import WiettyShared

/// A terminal profile as `terminal.set_profile` carries it, and back.
@Suite struct TerminalProfileSettingsTests {
    /// Every field off `ghosttyDefault`'s value, so a field that does not travel shows.
    static let unusual: TerminalProfile = {
        var palette = (0..<256).map { TerminalProfile.RGB(r: UInt8($0), g: UInt8(255 - $0), b: 7) }
        palette[3] = .init(r: 1, g: 2, b: 3)
        return TerminalProfile(
            primaryAttributes: [61, 9], secondaryAttributes: [41, 300, 2], xtversion: "wietty test",
            enquiry: [0x68, 0x00, 0xFF], colorScheme: .dark,
            foreground: .init(r: 10, g: 20, b: 30), background: .init(r: 200, g: 210, b: 220),
            cursor: .init(r: 5, g: 6, b: 7), palette: palette,
            cellPixels: .init(width: 17, height: 35), graphemeClustering: false,
            desktopNotifications: false)
    }()

    @Test func aProfileTravelsToTheWireAndBackUnchanged() throws {
        let back = try TerminalProfile(settings: Self.unusual.settings)
        #expect(back == Self.unusual)
    }

    /// Fails when `TerminalProfile` gains a stored property: the round trip above then
    /// needs a value for it that is off the default, and the wire a field.
    @Test func theProfileHasTheFieldsThisTestKnows() {
        let names = Mirror(reflecting: TerminalProfile.ghosttyDefault).children.compactMap(\.label)
        #expect(Set(names) == ["primaryAttributes", "secondaryAttributes", "xtversion", "enquiry",
                               "colorScheme", "foreground", "background", "cursor", "palette",
                               "cellPixels", "graphemeClustering", "desktopNotifications", "terminfoName"])
    }

    @Test func everyFieldOfTheUnusualProfileDiffersFromTheDefault() {
        let a = Self.unusual, d = TerminalProfile.ghosttyDefault
        #expect(a.primaryAttributes != d.primaryAttributes)
        #expect(a.secondaryAttributes != d.secondaryAttributes)
        #expect(a.xtversion != d.xtversion)
        #expect(a.enquiry != d.enquiry)
        #expect(a.colorScheme != d.colorScheme)
        #expect(a.foreground != d.foreground)
        #expect(a.background != d.background)
        #expect(a.cursor != d.cursor)
        #expect(a.palette != d.palette)
        #expect(a.cellPixels != d.cellPixels)
        #expect(a.graphemeClustering != d.graphemeClustering)
        #expect(a.desktopNotifications != d.desktopNotifications)
    }

    @Test func theWireHoldsLowerCaseColoursAndBase64() {
        let settings = Self.unusual.settings
        #expect(settings.foreground == "#0a141e")
        #expect(settings.background == "#c8d2dc")
        #expect(settings.cursor == "#050607")
        #expect(settings.palette[3] == "#010203")
        #expect(settings.palette.count == 256)
        #expect(settings.enquiry == Data([0x68, 0x00, 0xFF]).base64EncodedString())
        #expect(settings.colorScheme == "dark")
        #expect(settings.cellPixels == .init(width: 17, height: 35))
        #expect(TerminalProfile.ghosttyDefault.settings.cursor == nil)
        #expect(TerminalProfile.ghosttyDefault.settings.cellPixels == nil)
    }

    @Test func aColourIsAcceptedInEitherCase() throws {
        var settings = Self.unusual.settings
        settings.background = "#C8D2DC"
        #expect(try TerminalProfile(settings: settings).background == .init(r: 200, g: 210, b: 220))
    }

    @Test func theTerminfoNameIsTheServersOwn() throws {
        var profile = Self.unusual
        profile.terminfoName = "something-else"
        #expect(try TerminalProfile(settings: profile.settings).terminfoName == RawPTY.terminalType)
    }

    /// One change per value the server refuses, with the field the refusal names.
    static let refusals: [(String, @Sendable (inout TerminalProfileSettings) -> Void)] = [
        ("foreground", { $0.foreground = "red" }),
        ("background", { $0.background = "#12345" }),
        ("background", { $0.background = "#+12345" }),
        ("cursor", { $0.cursor = "#gggggg" }),
        ("palette", { $0.palette[4] = "#12" }),
        ("xtversion", { $0.xtversion = String(repeating: "x", count: 257) }),
        ("enquiry", { $0.enquiry = "not base64!" }),
        ("enquiry", { $0.enquiry = Data(repeating: 1, count: 257).base64EncodedString() }),
        ("primary_attributes", { $0.primaryAttributes = [70000] }),
        ("primary_attributes", { $0.primaryAttributes = Array(repeating: 1, count: 17) }),
        ("secondary_attributes", { $0.secondaryAttributes = [-1] }),
        ("color_scheme", { $0.colorScheme = "sepia" }),
        ("cell_pixels", { $0.cellPixels = .init(width: 0, height: 20) }),
        ("cell_pixels", { $0.cellPixels = .init(width: 20, height: Int(UInt32.max) + 1) }),
    ]

    @Test(arguments: refusals)
    func aValueTheServerRefuses(field: String, change: @Sendable (inout TerminalProfileSettings) -> Void) {
        var settings = Self.unusual.settings
        change(&settings)
        #expect(throws: TerminalProfileRefusal(field: field)) { try TerminalProfile(settings: settings) }
    }

    @Test func theLimitsThemselvesAreAccepted() throws {
        var settings = Self.unusual.settings
        settings.xtversion = String(repeating: "x", count: 256)
        settings.enquiry = Data(repeating: 1, count: 256).base64EncodedString()
        settings.primaryAttributes = Array(repeating: 65535, count: 16)
        settings.secondaryAttributes = [0]
        settings.cellPixels = .init(width: 1, height: Int(UInt32.max))
        let profile = try TerminalProfile(settings: settings)
        #expect(profile.primaryAttributes == Array(repeating: 65535, count: 16))
        #expect(profile.cellPixels == .init(width: 1, height: UInt32.max))
        #expect(profile.enquiry.count == 256)
    }

    // MARK: Boundaries

    @Test func anAttributeOf65535PassesAnd65536IsRefused() throws {
        var settings = Self.unusual.settings
        settings.secondaryAttributes = [65535]
        #expect(try TerminalProfile(settings: settings).secondaryAttributes == [65535])
        settings.secondaryAttributes = [65536]
        #expect(throws: TerminalProfileRefusal(field: "secondary_attributes")) { try TerminalProfile(settings: settings) }
        settings = Self.unusual.settings
        settings.primaryAttributes = [65536]
        #expect(throws: TerminalProfileRefusal(field: "primary_attributes")) { try TerminalProfile(settings: settings) }
    }

    @Test func sixteenSecondaryAttributesPassAndSeventeenAreRefused() throws {
        var settings = Self.unusual.settings
        settings.secondaryAttributes = Array(repeating: 1, count: TerminalProfile.maxAttributes)
        #expect(try TerminalProfile(settings: settings).secondaryAttributes.count == 16)
        settings.secondaryAttributes = Array(repeating: 1, count: 17)
        #expect(throws: TerminalProfileRefusal(field: "secondary_attributes")) { try TerminalProfile(settings: settings) }
    }

    @Test func anAbsentCursorAndCellReadBackAsNone() throws {
        let json = String(decoding: try ControlJSON.encode(Self.unusual.settings), as: UTF8.self)
        var object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        object["cursor"] = nil
        object["cell_pixels"] = nil
        let settings = try ControlJSON.decode(TerminalProfileSettings.self,
                                              from: try JSONSerialization.data(withJSONObject: object))
        let profile = try TerminalProfile(settings: settings)
        #expect(profile.cursor == nil)
        #expect(profile.cellPixels == nil)
    }

    /// The tail past 256 is cut before it is read, so a bad entry there refuses nothing.
    @Test func aBadPaletteEntryPastTheCutRefusesNothing() throws {
        var settings = Self.unusual.settings
        settings.palette += ["not a colour"]
        #expect(try TerminalProfile(settings: settings).palette == Self.unusual.palette)
    }

    // MARK: The cut on the way out

    /// The window sends what its configuration says, and the server refuses a text over its
    /// limit, so the wire form is cut to the limit: the server then accepts it.
    @Test func aLongEnquiryIsCutToTheFirst256Bytes() throws {
        var profile = Self.unusual
        profile.enquiry = (0..<300).map { UInt8($0 % 256) }
        let back = try TerminalProfile(settings: profile.settings)
        #expect(back.enquiry == Array(profile.enquiry.prefix(TerminalProfile.maxTextBytes)))
    }

    @Test func aLongXtversionIsCutTo256Bytes() throws {
        var profile = Self.unusual
        profile.xtversion = String(repeating: "v", count: 300)
        let back = try TerminalProfile(settings: profile.settings)
        #expect(back.xtversion == String(repeating: "v", count: 256))
    }

    /// The 256th byte falls inside a character of three bytes, which is left out whole.
    @Test func anXtversionIsNeverCutInsideACharacter() throws {
        var profile = Self.unusual
        profile.xtversion = String(repeating: "v", count: 254) + "\u{20AC}" + "tail"
        let back = try TerminalProfile(settings: profile.settings)
        #expect(back.xtversion == String(repeating: "v", count: 254))
        #expect(back.xtversion.utf8.count <= TerminalProfile.maxTextBytes)
    }

    @Test func aShortPaletteIsCompletedAndALongOneCut() throws {
        var settings = Self.unusual.settings
        settings.palette = Array(settings.palette.prefix(10))
        let short = try TerminalProfile(settings: settings)
        #expect(short.palette.count == 256)
        #expect(short.palette[9] == Self.unusual.palette[9])
        #expect(short.palette[10] == TerminalProfile.ghosttyDefault.palette[10])
        settings.palette = Self.unusual.settings.palette + ["#010101"]
        #expect(try TerminalProfile(settings: settings).palette.count == 256)
    }
}
