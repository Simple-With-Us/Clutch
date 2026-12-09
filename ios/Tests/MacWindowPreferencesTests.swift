import XCTest
@testable import Clutch

/// Tests for the window's own preferences:  the rail's visibility, the tab
/// the window is left on, and the size a first run opens at.
final class MacWindowPreferencesTests: XCTestCase {
    /// A suite of the test's own, so a run never touches the owner's layout.
    private let suiteName = "codes.clutch.tests.mac-window-preferences"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testRailShowsOnFirstRun() {
        XCTAssertTrue(MacWindowPreferences.isRailVisible(defaults: defaults))
    }

    func testRailVisibilityIsRemembered() {
        MacWindowPreferences.saveRailVisible(false, defaults: defaults)
        XCTAssertFalse(MacWindowPreferences.isRailVisible(defaults: defaults))

        MacWindowPreferences.saveRailVisible(true, defaults: defaults)
        XCTAssertTrue(MacWindowPreferences.isRailVisible(defaults: defaults))
    }

    func testSelectedTabIsTheWorkspaceOnFirstRun() {
        XCTAssertEqual(MacWindowPreferences.selectedTab(defaults: defaults), HostTabs.workspace)
    }

    func testSelectedTabIsRemembered() {
        MacWindowPreferences.saveSelectedTab(3, defaults: defaults)
        XCTAssertEqual(MacWindowPreferences.selectedTab(defaults: defaults), 3)

        MacWindowPreferences.saveSelectedTab(1, defaults: defaults)
        XCTAssertEqual(MacWindowPreferences.selectedTab(defaults: defaults), 1)
    }

    func testResetForgetsTheSavedLayout() {
        MacWindowPreferences.saveRailVisible(false, defaults: defaults)
        MacWindowPreferences.saveSelectedTab(3, defaults: defaults)

        MacWindowPreferences.reset(defaults: defaults)

        XCTAssertTrue(MacWindowPreferences.isRailVisible(defaults: defaults))
        XCTAssertEqual(MacWindowPreferences.selectedTab(defaults: defaults), HostTabs.workspace)
    }

    func testDefaultSizeHoldsTheRailTranscriptAndInspector() {
        let size = MacWindowPreferences.defaultSize
        // The window's own minimum is 760 by 560, and the inspector asks for
        // 260 more points of width beside the transcript.
        XCTAssertGreaterThanOrEqual(size.width, 760 + 260)
        XCTAssertGreaterThanOrEqual(size.height, 560)
    }

    func testPreferencesLiveWhereTheHostsLive() {
        // The window's preferences must live in the same suite as the hosts,
        // or a UI test's own suite would not be the suite the window reads.
        let probe = "codes.clutch.tests.mac-window-preferences.probe"
        HostStore.resolveDefaults().set("probe", forKey: probe)
        defer { HostStore.resolveDefaults().removeObject(forKey: probe) }
        XCTAssertEqual(MacWindowPreferences.preferences.string(forKey: probe), "probe")
    }
}
