import XCTest
@testable import Clutch

/// The haptic table.
///
/// I6: one place says how an event feels, so a send, a stop, a permission
/// and a turn ending land the same way on every surface.  The table is
/// pure, so none of this needs a device or a sensor.
final class HapticsTests: XCTestCase {
    func testEveryEventMapsToExactlyOneKind() {
        for event in ClutchHapticEvent.allCases {
            let kind = ClutchHaptics.kind(for: event)
            XCTAssertNotNil(kind)
            XCTAssertTrue(ClutchHapticKind.allCases.contains(kind))
        }
    }

    func testASendIsAnImpact() {
        let kind = ClutchHaptics.kind(for: .messageSent)
        XCTAssertTrue(kind == .impactLight || kind == .impactMedium)
        XCTAssertEqual(kind, .impactLight)
    }

    func testAStopIsAFirmerImpactThanASend() {
        XCTAssertEqual(ClutchHaptics.kind(for: .turnStopped), .impactMedium)
    }

    func testAPermissionIsAWarning() {
        XCTAssertEqual(ClutchHaptics.kind(for: .permissionArrived), .warning)
    }

    func testAFinishedTurnIsASuccess() {
        XCTAssertEqual(ClutchHaptics.kind(for: .turnCompleted), .success)
    }

    func testAFailedSendIsAnError() {
        XCTAssertEqual(ClutchHaptics.kind(for: .sendFailed), .error)
    }

    func testPickingAThreadIsASelection() {
        XCTAssertEqual(ClutchHaptics.kind(for: .threadSelected), .selection)
    }

    func testTheSilentEventCarriesNoHaptic() {
        XCTAssertEqual(ClutchHaptics.kind(for: .none), .none)
    }

    func testTheTableIsStableUnderRepeatedReads() {
        for event in ClutchHapticEvent.allCases {
            let first = ClutchHaptics.kind(for: event)
            for _ in 0..<5 {
                XCTAssertEqual(ClutchHaptics.kind(for: event), first)
            }
        }
    }

    func testTheTableNamesTheKindForEveryEvent() {
        let expected: [ClutchHapticEvent: ClutchHapticKind] = [
            .messageSent: .impactLight,
            .turnStopped: .impactMedium,
            .permissionArrived: .warning,
            .turnCompleted: .success,
            .sendFailed: .error,
            .threadSelected: .selection,
            .none: .none
        ]
        let mapped = Dictionary(
            uniqueKeysWithValues: ClutchHapticEvent.allCases.map { ($0, ClutchHaptics.kind(for: $0)) }
        )
        XCTAssertEqual(mapped, expected)
    }

    func testEveryKindIsReachableFromAnEvent() {
        let kinds = Set(ClutchHapticEvent.allCases.map { ClutchHaptics.kind(for: $0) })
        XCTAssertEqual(kinds.count, ClutchHapticKind.allCases.count)
    }
}
