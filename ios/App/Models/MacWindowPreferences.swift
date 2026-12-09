import CoreGraphics
import Foundation

/// What the Mac window is like when it opens.
///
/// The window opens the way the owner left it:  the rail shows or hides as
/// it was left, and the tab that was open is the tab that opens.
///
/// The size and the place of the window are the system's business:  macOS
/// restores the frame of a window it has seen before, so a second copy of it
/// here would only fight the system.
public enum MacWindowPreferences {
    /// The preferences the window's own state is kept in.
    ///
    /// One instance for the whole app:  the window reads and writes the same
    /// preferences, and two copies of one suite can disagree about what was
    /// written a moment ago.
    public static let preferences: UserDefaults = HostStore.resolveDefaults()

    /// Where the rail's visibility is kept.
    public static let railVisibilityKey = "codes.clutch.mac-rail-visible"

    /// Where the tab the window was left on is kept.
    public static let selectedTabKey = "codes.clutch.mac-selected-tab"

    /// The size a Mac window opens at when the system has no frame to give back.
    ///
    /// The rail, the transcript and the inspector all have to fit:  the rail
    /// takes the width it was left at, the transcript wants the room it can
    /// get, and the inspector sits beside it.
    public static let defaultSize = CGSize(width: 1040, height: 760)

    /// Whether the thread rail is showing.
    ///
    /// The rail shows until the owner says otherwise.
    public static func isRailVisible(defaults: UserDefaults = MacWindowPreferences.preferences) -> Bool {
        guard defaults.object(forKey: railVisibilityKey) != nil else { return true }
        return defaults.bool(forKey: railVisibilityKey)
    }

    /// Keeps the rail's visibility for the next launch.
    public static func saveRailVisible(_ visible: Bool, defaults: UserDefaults = MacWindowPreferences.preferences) {
        defaults.set(visible, forKey: railVisibilityKey)
    }

    /// The tab the window was left on.
    ///
    /// The workspace is the tab the window opens on when nothing was chosen.
    public static func selectedTab(defaults: UserDefaults = MacWindowPreferences.preferences) -> Int {
        guard defaults.object(forKey: selectedTabKey) != nil else { return HostTabs.workspace }
        return defaults.integer(forKey: selectedTabKey)
    }

    /// Keeps the tab the window was left on.
    public static func saveSelectedTab(_ tab: Int, defaults: UserDefaults = MacWindowPreferences.preferences) {
        defaults.set(tab, forKey: selectedTabKey)
    }

    /// Forgets the saved layout, so the window opens the way a first run opens.
    ///
    /// A UI test asks for this:  the run asks for a fixed window, and the
    /// layout the owner left on this machine is not the layout under test.
    public static func reset(defaults: UserDefaults = MacWindowPreferences.preferences) {
        defaults.removeObject(forKey: railVisibilityKey)
        defaults.removeObject(forKey: selectedTabKey)
    }
}
