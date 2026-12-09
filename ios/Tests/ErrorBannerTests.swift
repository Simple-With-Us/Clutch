import XCTest
import Foundation
@testable import Clutch

/// G4: one banner for every failure surface.
///
/// The banner's state is data, so what it says and how it is measured are
/// read here rather than on a device.
final class ErrorBannerTests: XCTestCase {
    // MARK: - Severity

    func testEverySeverityCarriesASymbol() {
        for severity in ClutchErrorSeverity.allCases {
            XCTAssertFalse(severity.symbol.isEmpty, "\(severity.rawValue) carries no symbol")
        }
    }

    func testTheSeveritiesDoNotShareASymbolSoStatusIsNeverColourAlone() {
        let symbols = ClutchErrorSeverity.allCases.map(\.symbol)
        XCTAssertEqual(Set(symbols).count, symbols.count)
    }

    func testEverySeverityMapsToAColourToken() {
        XCTAssertEqual(ClutchErrorSeverity.error.color, ClutchColor.danger)
        XCTAssertEqual(ClutchErrorSeverity.warning.color, ClutchColor.warning)
        XCTAssertEqual(ClutchErrorSeverity.info.color, ClutchColor.info)
    }

    func testEverySeverityMapsToAWashToken() {
        XCTAssertEqual(ClutchErrorSeverity.error.wash, ClutchColor.dangerWash)
        XCTAssertEqual(ClutchErrorSeverity.warning.wash, ClutchColor.warningWash)
        XCTAssertEqual(ClutchErrorSeverity.info.wash, ClutchColor.infoWash)
    }

    func testTheSeverityMappingIsTotal() {
        // Every case is covered, and each one reads differently.
        XCTAssertEqual(ClutchErrorSeverity.allCases.count, 3)
        let names = ClutchErrorSeverity.allCases.map(\.spokenName)
        XCTAssertEqual(Set(names).count, names.count)
    }

    // MARK: - Message

    func testTheMessageReachesTheBannerUnchanged() {
        let message = "The host did not answer within 10 seconds."
        let state = ClutchErrorBannerState(severity: .error, message: message)
        XCTAssertEqual(state.message, message)
    }

    func testTheMessageKeepsItsWordsAndItsOrder() {
        let message = "No host is paired, so the message was not sent.\u{00A0} Pair your Mac and try again."
        let state = ClutchErrorBannerState(severity: .error, message: message)
        XCTAssertEqual(state.message, message)
        XCTAssertTrue(state.message.hasPrefix("No host is paired"))
    }

    func testTheBannerAddsNothingToTheMessage() {
        // The message is shown as it was handed over: no trailing period,
        // no leading space, and no punctuation of the banner's own.
        let message = "That does not look like a pairing link or an address"
        let state = ClutchErrorBannerState(severity: .error, message: message)
        XCTAssertEqual(state.message, message)
        XCTAssertFalse(state.message.hasSuffix("."))
        XCTAssertFalse(state.message.hasPrefix(" "))
        XCTAssertEqual(state.message.filter { $0 == "." }.count, 0)
    }

    // MARK: - Accessibility

    func testTheAccessibilityLabelNamesTheSeverityAndCarriesTheMessage() {
        let message = "The host did not answer within 10 seconds."
        let state = ClutchErrorBannerState(severity: .warning, message: message)
        XCTAssertTrue(state.accessibilityLabel.contains(ClutchErrorSeverity.warning.spokenName))
        XCTAssertTrue(state.accessibilityLabel.contains(message))
        XCTAssertTrue(state.accessibilityLabel.hasSuffix(message))
    }

    func testEverySeverityNamesItselfInTheAccessibilityLabel() {
        for severity in ClutchErrorSeverity.allCases {
            let state = ClutchErrorBannerState(severity: severity, message: "Something went wrong.")
            XCTAssertTrue(state.accessibilityLabel.contains(severity.spokenName))
        }
    }

    // MARK: - Layout

    func testTheBannerLayoutComesFromTheTokenLayer() {
        XCTAssertEqual(ClutchErrorBannerMetrics.horizontalPadding, ClutchSpacing.gutter)
        XCTAssertEqual(ClutchErrorBannerMetrics.verticalPadding, ClutchSpacing.snug)
        XCTAssertEqual(ClutchErrorBannerMetrics.contentSpacing, ClutchSpacing.snug)
        XCTAssertEqual(ClutchErrorBannerMetrics.cornerRadius, ClutchRadius.card)
    }

    // MARK: - The source itself

    func testTheBannerHoldsNoLayoutLiteralOfItsOwn() throws {
        let source = try bannerSource()
        let forbidden = [
            "\\.system\\(\\s*size:\\s*[0-9]",
            "cornerRadius:\\s*[0-9]",
            "padding\\(\\s*\\.(horizontal|vertical)\\s*,\\s*[0-9]",
            "spacing:\\s*[0-9]",
        ]
        for pattern in forbidden {
            let regex = try NSRegularExpression(pattern: pattern)
            XCTAssertEqual(
                regex.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source)),
                0,
                "the banner draws with a literal of its own: \(pattern)"
            )
        }
    }

    func testTheBannerTakesNoFocusWhenItAppears() throws {
        let source = try bannerSource()
        XCTAssertFalse(source.contains("AccessibilityFocusState"))
        XCTAssertFalse(source.contains("accessibilityFocused"))
    }

    /// The banner's own source, so the test can read the file it checks.
    ///
    /// The tree is found from the path this file was compiled from, the
    /// same way the focus-ring gate finds it, and a tree that is not there
    /// fails the test rather than passing it quietly.
    private func bannerSource() throws -> String {
        let testsFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = testsFolder
            .deletingLastPathComponent()
            .appendingPathComponent("App/Views/ClutchErrorBanner.swift")
        let data = try XCTUnwrap(
            FileManager.default.contents(atPath: file.path),
            "the banner source is not reachable from the test bundle"
        )
        return String(decoding: data, as: UTF8.self)
    }
}
