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
/// store's now, and `selectedGroupId` here only forwards to it.
///
/// In the app target rather than the core, because two of the three are what would
/// otherwise drag SwiftUI and AppKit across the boundary: `SidebarColors` holds
/// SwiftUI `Color`s and `BellSound` reaches `NSSound`.
///
/// It shares `ProjectStore`'s `SettingsWriter`, so both still write one file in one
/// order. See `SettingsKeys.fileOrder` for why that order is declared rather than
/// left to whichever source was registered first.
@MainActor
@Observable
final class UIPreferences: SettingsPairSource {
    private let writer: SettingsWriter
    /// The store the selected group lives in. Weak, because the store's writer holds
    /// this as one of its sources.
    private weak var store: ProjectStore?

    /// The sound every notification a terminal posts plays. Persisted, and applied
    /// to the next notification rather than needing a restart.
    var bellSound: BellSound {
        didSet {
            guard bellSound != oldValue else { return }
            writer.write()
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
            writer.write()
        }
    }

    /// The sidebar's own colours, each optional (nil leaves the default). Persisted as
    /// `color-*` scalar keys; the terminal's colours are separate and live in
    /// `ghostty.cfg` (`GhosttyColorSettings`) because only libghostty can apply them.
    var sidebarColors: SidebarColors {
        didSet {
            guard sidebarColors != oldValue else { return }
            writer.write()
        }
    }

    /// The group whose workspaces the sidebar is showing, or nil for "All".
    ///
    /// The store's `selectedGroupId`, read and written through, so the app menu and
    /// the sidebar filter keep working while they still reach for this object. The
    /// store resolves it against the groups that exist and writes `selected-group`;
    /// nothing here does.
    var selectedGroupId: UUID? {
        get { store?.selectedGroupId }
        set { store?.selectedGroupId = newValue }
    }

    init(launch: SettingsLaunch,
         writer: SettingsWriter,
         store: ProjectStore) {
        self.writer = writer
        self.store = store
        let cfg = launch.values
        self.bellSound = BellSound(stored: cfg[SettingsKeys.bellSound] ?? "")
        self.sidebarWidth = Self.width(cfg[SettingsKeys.sidebarWidth])
        self.sidebarColors = SidebarColors(from: cfg)
        writer.add(self)
        // The store seeded the file before this existed, so that seed carries none of
        // these lines. One write puts them in, which matters because the migration has
        // already removed the `UserDefaults` keys they came from.
        if launch.migrating { writer.write() }
    }

    private static func width(_ value: String?) -> Double {
        guard let value, let width = Double(value), width != 0 else { return SidebarWidth.default }
        return max(width, SidebarWidth.minimum)
    }

    var ownedKeys: Set<String> { UIPreferencesKeys.all }

    /// This source's lines. The selected group's is the store's now.
    var settingsPairs: [(key: String, value: String)] {
        var pairs: [(key: String, value: String)] = [
            (SettingsKeys.bellSound, bellSound.stored),
            (SettingsKeys.sidebarWidth, String(sidebarWidth)),
        ]
        pairs.append(contentsOf: sidebarColors.pairs)
        return pairs
    }
}
