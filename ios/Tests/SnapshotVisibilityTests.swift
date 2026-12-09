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

    func testTheSameFrameIsNotACover() {
        // The same frame is the row seen twice, not a view drawn over it.
        let row = CGRect(x: 10, y: 20, width: 100, height: 50)
        XCTAssertFalse(isCovered(elementFrame: row, by: row))
    }

    func testAPartialOverlapIsNotACover() {
        let row = CGRect(x: 10, y: 20, width: 100, height: 50)
        // Over the top of the row and no further.
        XCTAssertFalse(isCovered(elementFrame: row, by: CGRect(x: 10, y: 20, width: 100, height: 30)))
        // Beside the row and no further.
        XCTAssertFalse(isCovered(elementFrame: row, by: CGRect(x: 0, y: 0, width: 20, height: 20)))
        // The whole row but a hair short of one side.
        XCTAssertFalse(isCovered(elementFrame: row, by: CGRect(x: 9, y: 20, width: 100, height: 50)))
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
