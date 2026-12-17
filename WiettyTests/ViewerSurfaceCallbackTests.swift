import Foundation
import Testing
@testable import Wietty

/// What `GhosttySurfaceHost` passes on of each callback of a surface, for a surface made
/// with the clipboard closed (a pane of a terminal on another Mac) against one with it
/// open (this Mac's own). The decision is the host's own (`passesOn(_:clipboard:)`), so
/// it is checked here without a surface.
@Suite struct ViewerSurfaceCallbackTests {
    typealias Callback = GhosttySurfaceHost.SurfaceCallback

    /// What every surface passes on, whatever its clipboard: what draws and sizes it,
    /// the user's own actions, and the title. A typed key and a close request are
    /// reported for every surface, and the pane's owner (`TerminalPanes`) decides
    /// what each means.
    @Test(arguments: [Callback.render, .cellSize, .background, .grid, .metrics, .userAction,
                      .title, .closeRequest, .input])
    func everySurfaceReportsTypedKeysAndCloseRequests(_ callback: Callback) {
        #expect(GhosttySurfaceHost.passesOn(callback, clipboard: false))
        #expect(GhosttySurfaceHost.passesOn(callback, clipboard: true))
    }

    /// The one decision left: a program's `OSC 52` read is put to the user only on a
    /// surface whose clipboard is open. The user's own paste is asked about on both.
    @Test func onlyAClosedClipboardRefusesAProgramsRead() {
        for request: GhosttySurfaceHost.ClipboardRequest? in [.osc52Read, .osc52Write, nil] {
            #expect(!GhosttySurfaceHost.passesOn(.confirmClipboard(request), clipboard: false))
        }
        for request in [GhosttySurfaceHost.ClipboardRequest.paste, .osc52Read, .osc52Write] {
            #expect(GhosttySurfaceHost.passesOn(.confirmClipboard(request), clipboard: true))
        }
    }

    /// The "Paste into the terminal?" question: asked for the user's own paste on any
    /// surface, and never for a program's `OSC 52` request on a surface whose clipboard
    /// is closed, which is dropped (left uncompleted) with no alert.
    @Test func aViewerAsksOnlyAboutTheUsersOwnPaste() {
        #expect(GhosttySurfaceHost.passesOn(.confirmClipboard(.paste), clipboard: false))
        #expect(!GhosttySurfaceHost.passesOn(.confirmClipboard(.osc52Read), clipboard: false))
        #expect(!GhosttySurfaceHost.passesOn(.confirmClipboard(.osc52Write), clipboard: false))
        #expect(!GhosttySurfaceHost.passesOn(.confirmClipboard(nil), clipboard: false))
        for request in [GhosttySurfaceHost.ClipboardRequest.paste, .osc52Read, .osc52Write] {
            #expect(GhosttySurfaceHost.passesOn(.confirmClipboard(request), clipboard: true))
        }
    }

    /// libghostty's request kinds, by their raw values in `ghostty.h`
    /// (`ghostty_clipboard_request_e`), and nil for one this build does not know.
    @Test func theRequestKindsAreReadFromLibghosttysValues() {
        #expect(GhosttySurfaceHost.ClipboardRequest(kind: 0) == .paste)
        #expect(GhosttySurfaceHost.ClipboardRequest(kind: 1) == .osc52Read)
        #expect(GhosttySurfaceHost.ClipboardRequest(kind: 2) == .osc52Write)
        #expect(GhosttySurfaceHost.ClipboardRequest(kind: 3) == nil)
    }

    /// The settings a viewer surface's configuration adds over the app's, which make
    /// libghostty itself refuse a program's `OSC 52` read and write on it. Read back through libghostty from a configuration made of the overlay alone,
    /// so nothing here reads the Ghostty config of whoever runs the suite.
    @MainActor
    @Test func aViewersConfigurationDeniesTheProgramsClipboard() throws {
        let url = TestScratch.root.appendingPathComponent("wietty-viewer-\(UUID().uuidString).cfg")
        try GhosttySurfaceHost.viewerOverlay.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let access = GhosttySurfaceHost.clipboardAccess(loading: url)
        #expect(access.read == "deny")
        #expect(access.write == "deny")
    }

    /// Every action the host takes from libghostty, mapped to its callback and passed
    /// on, whatever the surface's clipboard: what `apply` decides.
    @Test func everyActionIsMappedAndDecidedAsExpected() {
        typealias Event = GhosttySurfaceHost.SurfaceEvent
        let table: [(Event, Callback)] = [
            (.render, .render),
            (.cellSize, .cellSize),
            (.background(r: 1, g: 2, b: 3), .background),
            (.title("t"), .title),
        ]
        for (event, callback) in table {
            #expect(GhosttySurfaceHost.callback(for: event) == callback)
            #expect(GhosttySurfaceHost.passesOn(GhosttySurfaceHost.callback(for: event), clipboard: false))
            #expect(GhosttySurfaceHost.passesOn(GhosttySurfaceHost.callback(for: event), clipboard: true))
        }
    }

    /// Only a configuration that resolves both keys to `deny` counts as closed.
    @Test func onlyDenyOnBothKeysIsClosed() {
        #expect(GhosttySurfaceHost.isClosed(read: "deny", write: "deny"))
        for (read, write) in [("ask", "deny"), ("deny", "allow"), ("allow", "allow"),
                              (nil, "deny"), ("deny", nil), (nil, nil)] as [(String?, String?)] {
            #expect(!GhosttySurfaceHost.isClosed(read: read, write: write))
        }
    }

    /// A path libghostty cannot read sets nothing, which is not closed: why the host
    /// checks the configuration it built rather than the file it wrote.
    @MainActor
    @Test func aConfigurationWhoseFileWasNotReadIsNotClosed() {
        let missing = TestScratch.root.appendingPathComponent("wietty-viewer-missing-\(UUID().uuidString).cfg")
        let access = GhosttySurfaceHost.clipboardAccess(loading: missing)
        #expect(!GhosttySurfaceHost.isClosed(read: access.read, write: access.write))
    }
}
