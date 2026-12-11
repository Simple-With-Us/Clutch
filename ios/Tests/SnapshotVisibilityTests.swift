import CoreGraphics
import XCTest
@testable import Clutch

/// The model behind the capture helper's answer about a row.
///
/// The helper asks what a surface showed and gets one of three answers.
/// The geometry that decides between them is pure, so it is tested here
/// rather than in a simulator run.
final class SnapshotVisibilityTests: XCTestCase {
    func testACoverHoldsAllOfTheRowItCovers() {
        let row = CGRect(x: 10, y: 20, width: 100, height: 50)
        let cover = CGRect(x: 5, y: 15, width: 110, height: 60)
        XCTAssertTrue(isCovered(elementFrame: row, by: cover))
    }

    func testTheSameFrameHoldsTheRowAndIsLeftToIdentity() {
        // The same frame holds the row on every side, so the geometry
        // says it covers it.  Whether it is the row seen twice is a
        // question of identity, and a function that works on frames
        // alone cannot answer it:  the caller excludes the element
        // itself, the views drawn inside it and the containers that hold
        // it.
        let row = CGRect(x: 10, y: 20, width: 100, height: 50)
        XCTAssertTrue(isCovered(elementFrame: row, by: row))
    }

    func testAFullWidthCoverOverAFullWidthRowIsACover() {
        // A banner, a sheet or an alert that spans the width of the row
        // shares the row's left and right edges, and it still hides every
        // pixel of the row.
        let row = CGRect(x: 0, y: 200, width: 390, height: 60)
        let banner = CGRect(x: 0, y: 180, width: 390, height: 100)
        XCTAssertTrue(isCovered(elementFrame: row, by: banner))
        // The same row under a cover that shares its left and right edges
        // and reaches past it above and below.
        let narrow = CGRect(x: 10, y: 20, width: 100, height: 50)
        XCTAssertTrue(isCovered(elementFrame: narrow, by: CGRect(x: 10, y: 10, width: 100, height: 70)))
    }

    func testAPartialOverlapIsNotACover() {
        let row = CGRect(x: 10, y: 20, width: 100, height: 50)
        // Over the top of the row and no further.
        XCTAssertFalse(isCovered(elementFrame: row, by: CGRect(x: 10, y: 20, width: 100, height: 30)))
        // Beside the row and no further.
        XCTAssertFalse(isCovered(elementFrame: row, by: CGRect(x: 0, y: 0, width: 20, height: 20)))
        // The whole row but a hair short of one side.
        XCTAssertFalse(isCovered(elementFrame: row, by: CGRect(x: 9, y: 20, width: 100, height: 50)))
        // The row's left edge and past its right edge, but only half of
        // its height:  a cover that shares an edge and stops short of
        // the whole row is not a cover.
        XCTAssertFalse(isCovered(elementFrame: row, by: CGRect(x: 10, y: 20, width: 140, height: 30)))
    }

    func testAnEmptyFrameCoversNothing() {
        let row = CGRect(x: 10, y: 20, width: 100, height: 50)
        XCTAssertFalse(isCovered(elementFrame: row, by: .zero))
        XCTAssertFalse(isCovered(elementFrame: .zero, by: CGRect(x: 0, y: 0, width: 100, height: 50)))
    }

    func testEveryAnswerSaysWhyInOneLineOfItsOwn() {
        let reasons = [
            SnapshotVisibility.visible.reason,
            SnapshotVisibility.absent.reason,
            SnapshotVisibility.occluded.reason,
        ]
        for reason in reasons {
            XCTAssertFalse(reason.isEmpty, "an answer says nothing about itself")
            XCTAssertFalse(reason.contains("\n"), "the reason is more than one line")
        }
        // Each answer says something the others do not.
        XCTAssertEqual(Set(reasons).count, reasons.count)
    }

    func testTheAnswersAreTheThreeTheHelperKnows() {
        XCTAssertEqual(SnapshotVisibility.visible, .visible)
        XCTAssertNotEqual(SnapshotVisibility.visible, .absent)
        XCTAssertNotEqual(SnapshotVisibility.absent, .occluded)
    }
}
