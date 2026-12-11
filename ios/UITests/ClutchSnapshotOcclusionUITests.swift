import XCTest

/// A capture has to fail when the row it expects is covered.
///
/// The capture helper looks for the row in the surface's accessibility
/// tree, and that is not the same as seeing it:  a view drawn over the
/// row leaves the row in the tree and takes the pixels away from it.  A
/// run that only checked the tree would pass on a picture of nothing.
///
/// The fixture draws an opaque rectangle over a real row, and the run
/// asks the helper what it found.  The app is launched twice:  once
/// without the fixture, where the row is visible, and once with it,
/// where the same row is covered and the helper has to say so.
///
/// Both pictures are attached to the run, so a reviewer can look at what
/// the assessment was made against.
final class ClutchSnapshotOcclusionUITests: XCTestCase {
    private var app: XCUIApplication!
    private var stub: StubSidecar!

    override func setUpWithError() throws {
        continueAfterFailure = false
        stub = try StubSidecar()
        try stub.start()
        app = XCUIApplication()
        app.launchArguments = ["-ClutchResetHosts"]
    }

    override func tearDownWithError() throws {
        stub?.stop()
        app = nil
        stub = nil
    }

    func testACoveredRowIsReadAsCoveredAndNotAsVisible() throws {
        app.launch()
        XCTAssertTrue(app.staticTexts["Pair With Clutch"].waitForExistence(timeout: 30))
        try pairWithTheStub()

        let row = app.descendants(matching: .any)
            .matching(identifier: "quick-chat-row")
            .firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30))

        // Nothing is over the row yet, so the helper reads it as visible.
        XCTAssertEqual(
            snapshotVisibility(of: "quick-chat-row", in: app.windows.firstMatch),
            .visible
        )
        assertSnapshot(
            "ios-snapshot-row-visible",
            of: app.windows.firstMatch,
            expects: ["quick-chat-row"]
        )

        // The fixture covers the row with an opaque rectangle.  It is a
        // little larger than the row itself, so the cover holds all of it
        // however the two of them round their frames.
        let cover = row.frame.insetBy(dx: -8, dy: -8)
        app.terminate()
        app.launchArguments = [
            "-ClutchResetHosts",
            "-ClutchOverlayFixture",
            points(cover),
        ]
        app.launch()
        XCTAssertTrue(app.staticTexts["Pair With Clutch"].waitForExistence(timeout: 30))
        try pairWithTheStub()

        let covered = app.descendants(matching: .any)
            .matching(identifier: "quick-chat-row")
            .firstMatch
        // The row is still in the tree:  the fixture draws over it
        // instead of replacing it, which is what makes this a test of the
        // capture and not of the tree.
        XCTAssertTrue(covered.waitForExistence(timeout: 30))
        XCTAssertEqual(
            snapshotVisibility(of: "quick-chat-row", in: app.windows.firstMatch),
            .occluded
        )

        // The covered surface is captured with the fixture in it, so the
        // picture a reviewer looks at is the one the assessment was made
        // against.
        assertSnapshot(
            "ios-snapshot-row-covered",
            of: app.windows.firstMatch,
            expects: ["snapshot-overlay-fixture"]
        )
    }

    /// Pairs the app with the stub through the deep link.
    private func pairWithTheStub() throws {
        let link = try XCTUnwrap(URL(string:
            "clutch://pair?host=127.0.0.1&port=3180&chat=\(StubSidecar.chatToken)&chatPort=\(stub.port)"))
        app.open(link)
    }

    /// The rectangle as the launch argument wants it.
    ///
    /// The numbers are rounded to a tenth of a point, which is finer than
    /// a screen can show and coarse enough to read.
    private func points(_ rectangle: CGRect) -> String {
        [rectangle.minX, rectangle.minY, rectangle.width, rectangle.height]
            .map { String((($0 * 10).rounded() / 10)) }
            .joined(separator: ",")
    }
}
