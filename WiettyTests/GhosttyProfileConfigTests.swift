import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// What a terminal's screen model answers with, read from the ghostty configuration
/// through libghostty itself.
///
/// `ghostty_config_get` exposes only some keys, and which ones is found by asking,
/// not by reading. These ask: files that set a key or leave it out. Each
/// configuration is built from that file alone, so nothing here reads the Ghostty
/// config of whoever runs the suite (or `~/.config`), and no surface host is
/// constructed.
@MainActor
@Suite struct GhosttyProfileConfigTests {
    private func config(_ contents: String) throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("wietty-grapheme-\(UUID().uuidString).cfg")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func legacyTurnsGraphemeClusteringOff() throws {
        let url = try config("grapheme-width-method = legacy\n")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(GhosttySurfaceHost.graphemeClustering(loading: url) == false)
    }

    @Test func unicodeKeepsGraphemeClusteringOn() throws {
        let url = try config("grapheme-width-method = unicode\n")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(GhosttySurfaceHost.graphemeClustering(loading: url) == true)
    }

    /// libghostty's default, which is also what a file that is not there resolves to.
    @Test func aConfigThatSaysNothingKeepsGraphemeClusteringOn() throws {
        let url = try config("font-size = 13\n")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(GhosttySurfaceHost.graphemeClustering(loading: url) == true)
        let absent = TestScratch.root
            .appendingPathComponent("wietty-grapheme-absent-\(UUID().uuidString).cfg")
        #expect(GhosttySurfaceHost.graphemeClustering(loading: absent) == true)
    }

    private func profile(_ contents: String) throws -> TerminalProfile {
        let url = try config(contents)
        defer { try? FileManager.default.removeItem(at: url) }
        return GhosttySurfaceHost.terminalProfile(loading: url)
    }

    /// The value `TerminalProfile.ghosttyDefault` is written from: when this fails after
    /// a new pin of libghostty, that value is what to update.
    @Test func anEmptyFileGivesTheDefaultProfile() throws {
        var expected = TerminalProfile.ghosttyDefault
        expected.xtversion = GhosttySurfaceHost.xtversion(forLibraryVersion: GhosttySurfaceHost.libraryVersionNumber())
        #expect(try profile("") == expected)
    }

    /// The version the model reports is the linked libghostty's own, not a literal.
    @Test func theXtversionIsBuiltFromLibghosttysVersion() throws {
        let version = GhosttySurfaceHost.libraryVersionNumber()
        #expect(!version.isEmpty)
        #expect(try profile("").xtversion == "ghostty " + version)
        #expect(GhosttySurfaceHost.xtversion(forLibraryVersion: "9.8.7") == "ghostty 9.8.7")
        #expect(GhosttySurfaceHost.xtversion(forLibraryVersion: "") == TerminalProfile.ghosttyDefault.xtversion)
    }

    /// The pinned version, which `ghosttyDefault`'s literal was read from.
    @Test func theFallbackIsTheLinkedVersion() {
        #expect(TerminalProfile.ghosttyDefault.xtversion
                == GhosttySurfaceHost.xtversion(forLibraryVersion: GhosttySurfaceHost.libraryVersionNumber()))
    }

    @Test func denyingClipboardWriteDropsFeature52() throws {
        #expect(try profile("clipboard-write = deny\n").primaryAttributes == [62, 22])
        #expect(try profile("clipboard-write = allow\n").primaryAttributes == [62, 22, 52])
    }

    @Test func colorsAreRead() throws {
        let p = try profile("""
            foreground = #405060
            background = #102030
            cursor-color = #aabbcc
            palette = 4=#ff0000
            """)
        #expect(p.foreground == .init(r: 0x40, g: 0x50, b: 0x60))
        #expect(p.background == .init(r: 0x10, g: 0x20, b: 0x30))
        #expect(p.cursor == .init(r: 0xAA, g: 0xBB, b: 0xCC))
        #expect(p.palette.count == 256)
        #expect(p.palette[4] == .init(r: 0xFF, g: 0, b: 0))
        #expect(p.palette[5] == TerminalProfile.ghosttyDefault.palette[5])
    }

    @Test func theEnquiryResponseIsRead() throws {
        #expect(try profile("enquiry-response = hi\n").enquiry == [0x68, 0x69])
    }

    @Test func theGateAndTheGraphemeMethodAreRead() throws {
        let p = try profile("desktop-notifications = false\ngrapheme-width-method = legacy\n")
        #expect(p.desktopNotifications == false)
        #expect(p.graphemeClustering == false)
    }

    /// A surface's cell size, in device pixels, is the profile's `cellPixels`.
    @Test func theCellSizeIsTheSurfacesInDevicePixels() {
        let metrics = SurfaceMetrics(cellWidth: 18, cellHeight: 36, paddingX: 4, paddingY: 4, scale: 2)
        #expect(GhosttySurfaceHost.cellPixels(of: metrics) == .init(width: 18, height: 36))
    }

    /// `ghostty_config_get` answers nothing for these two keys (measured), so they are
    /// read from the files, last line winning, an empty value putting the key back.
    @Test func cursorColorAndEnquiryResponseComeFromTheFileText() {
        var text = GhosttyConfigText()
        text.apply(line: "cursor-color = #abc")
        #expect(text.cursorColor == .init(r: 0xAA, g: 0xBB, b: 0xCC))
        text.apply(line: "cursor-color = 102030")
        #expect(text.cursorColor == .init(r: 0x10, g: 0x20, b: 0x30))
        text.apply(line: "cursor-color = cell-foreground")
        #expect(text.cursorColor == nil)
        text.apply(line: "enquiry-response = \"hi there\"")
        #expect(text.enquiryResponse == "hi there")
        text.apply(line: "# enquiry-response = no")
        text.apply(line: "enquiry-response =")
        #expect(text.enquiryResponse == "")
    }
}
