import Foundation
import Observation
import WiettyCore

/// The settings that are this Mac's view of the data rather than part of it.
///
/// Three of them, decided by one rule: the server's own behaviour does not depend on
/// any of these with no frontend attached (issue #84). Nothing inside `ProjectStore`
/// reads them. They are how wide the sidebar is, what colour it is, and which sound a
/// banner plays, and a terminal runs the same either way. Which group the sidebar is
/// filtering to was a fourth until the control channel could change it; it is the
/// server's now (`ProjectStore.selectedGroupId`), and a window reads and selects it
/// through its section's store, as a client of another Mac does.
///
/// In the app target rather than the core, because two of the three are what would
/// otherwise drag SwiftUI and AppKit across the boundary: `SidebarColors` holds
/// SwiftUI `Color`s and `BellSound` reaches `NSSound`.
///
/// Kept in a file of their own, `frontend`, read and written by `FrontendSettingsFile`
/// and by nothing of the core, so the window saves without the server and the server's
/// `config` is not touched by a change of these. A save that fails, or a file that could
/// not be read at launch, is `failure`, which the window shows in its alert.
@MainActor
@Observable
final class UIPreferences {
    private let file: FrontendSettingsFile

    /// The sentence the window's alert shows for these settings: the file could not be
    /// read at launch, or the last save failed. Nil after a save that succeeded.
    private(set) var failure: String?

    /// The sound every notification a terminal posts plays. Persisted, and applied
    /// to the next notification rather than needing a restart.
    var bellSound: BellSound {
        didSet {
            guard bellSound != oldValue else { return }
            save()
        }
    }

    /// How wide the sidebar is. Persisted, so the divider stays where the user put it
    /// across relaunches.
    ///
    /// Clamped to the sidebar's own floor on the way in and out, because nothing
    /// guarantees a stored value came from this build or from a window this size. The
    /// upper bound is not applied here: it depends on the window's current width, so
    /// `ContentView` applies `SidebarWidth.clamped(desired:totalWidth:)` at layout
    /// time.
    ///
    /// Written on drag end rather than during the drag. The live width lives in
    /// `ContentView`'s own state while the divider is moving, so one drag is one
    /// write here instead of one per frame.
    var sidebarWidth: Double {
        didSet {
            let floored = max(sidebarWidth, SidebarWidth.minimum)
            if floored != sidebarWidth { sidebarWidth = floored; return }
            guard sidebarWidth != oldValue else { return }
            save()
        }
    }

    /// The sidebar's own colours, each optional (nil leaves the default). Persisted as
    /// `color-*` scalar keys; the terminal's colours are separate and live in
    /// `ghostty.cfg` (`GhosttyColorSettings`) because only libghostty can apply them.
    var sidebarColors: SidebarColors {
        didSet {
            guard sidebarColors != oldValue else { return }
            save()
        }
    }

    init(file: FrontendSettingsFile) {
        self.file = file
        let cfg = file.values
        self.bellSound = BellSound(stored: cfg[SettingsKeys.bellSound] ?? "")
        self.sidebarWidth = Self.width(cfg[SettingsKeys.sidebarWidth])
        self.sidebarColors = SidebarColors(from: cfg)
        self.failure = file.readFailure
    }

    private func save() {
        let result = file.write(settingsPairs)
        // An unreadable file at launch keeps its sentence: nothing is written then.
        if file.readFailure == nil { failure = result }
    }

    private static func width(_ value: String?) -> Double {
        guard let value, let width = Double(value), width != 0 else { return SidebarWidth.default }
        return max(width, SidebarWidth.minimum)
    }

    /// The lines of `frontend`. A colour left at its default has none.
    private var settingsPairs: [(key: String, value: String)] {
        var pairs: [(key: String, value: String)] = [
            (SettingsKeys.bellSound, bellSound.stored),
            (SettingsKeys.sidebarWidth, String(sidebarWidth)),
        ]
        pairs.append(contentsOf: sidebarColors.pairs)
        return pairs
    }
}
