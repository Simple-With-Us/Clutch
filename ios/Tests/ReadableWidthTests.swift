import XCTest
@testable import Clutch

/// D12: a readable width on a wide screen.
///
/// A line of prose that runs the full width of an iPad is too long to
/// take in comfortably, so the transcript keeps its column at a book's
/// measure and centres it in what the pane has left.  A phone is
/// narrower than the measure, so its column fills the pane and nothing
/// moves.
final class ReadableWidthTests: XCTestCase {
    /// The measure is the shared token, so no surface invents its own.
    func testTheMeasureIsTheSharedToken() {
        XCTAssertEqual(ClutchReadingColumn.maximumWidth, ClutchMetric.readableWidth)
        XCTAssertEqual(ClutchReadingColumn.maximumWidth, 720)
    }

    /// A wide pane stops the column at the measure.
    func testAWidePaneStopsTheColumnAtTheMeasure() {
        XCTAssertEqual(ClutchReadingColumn.width(in: 1_024), 720)
        XCTAssertEqual(ClutchReadingColumn.width(in: 2_048), 720)
        XCTAssertEqual(ClutchReadingColumn.width(in: 720), 720)
    }

    /// A pane narrower than the measure keeps its whole width, so the
    /// layout on a phone does not move.
    func testAPaneNarrowerThanTheMeasureKeepsItsWidth() {
        XCTAssertEqual(ClutchReadingColumn.width(in: 719), 719)
        XCTAssertEqual(ClutchReadingColumn.width(in: 390), 390)
    }

    /// A wide pane centres the column: the space it leaves is the same
    /// on both sides, and the column never grows past the measure.
    func testAWidePaneCentresTheColumn() {
        let available: CGFloat = 1_024
        let width = ClutchReadingColumn.width(in: available)
        let inset = ClutchReadingColumn.inset(in: available)
        XCTAssertEqual(inset, 152)
        XCTAssertEqual(inset * 2 + width, available)
        XCTAssertLessThanOrEqual(width, ClutchReadingColumn.maximumWidth)
    }

    /// A phone is narrower than the measure, so there is nothing to
    /// centre and the column keeps every point it has.
    func testAPhoneHasNothingToCentre() {
        let available: CGFloat = 390
        XCTAssertEqual(ClutchReadingColumn.width(in: available), available)
        XCTAssertEqual(ClutchReadingColumn.inset(in: available), 0)
    }

    /// A pane exactly the measure wide is the cap with nothing left over.
    func testAPaneExactlyTheMeasureWideLeavesNothingOver() {
        XCTAssertEqual(ClutchReadingColumn.width(in: 720), 720)
        XCTAssertEqual(ClutchReadingColumn.inset(in: 720), 0)
    }
}
