import XCTest
import Foundation
@testable import Clutch

/// A4: the host tab is a status screen.
///
/// The status is assembled from what the app knows, so it is read here as
/// data:  a reachable host, an unreachable one, a host that failed with a
/// reason, and a host this device has never heard from.  The disclosure
/// and the guidance wording are read from the sources themselves, so the
/// screen cannot drift away from them quietly.
final class DshHostStatusTests: XCTestCase {

    // MARK: - The rows

    func testAReachableHostReadsAsReachable() {
        let status = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .connected,
            sidecar: .healthy,
            engines: ["MiniMax Code", "DeepSeek"],
            lastContact: Self.contactDate,
            lastConfirmedOnline: Self.contactDate
        )

        XCTAssertEqual(value("Host", in: status), "Studio Mac")
        XCTAssertEqual(value("Address", in: status), "jay-macbook.example:3180")
        XCTAssertEqual(value("Host Status", in: status), "Reachable")
        XCTAssertEqual(value("Sidecar", in: status), "Reachable")
        XCTAssertEqual(value("Engines", in: status), "MiniMax Code, DeepSeek")
        XCTAssertNil(status.guidance, "a host that answers needs no guidance")
    }

    func testAnUnreachableHostCarriesTheRestartGuidance() {
        let status = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .failed("The host did not answer in time.")
        )

        XCTAssertEqual(value("Host Status", in: status), "Unreachable")
        let guidance = status.guidance ?? ""
        XCTAssertTrue(
            guidance.contains(DshHostStatus.unreachableGuidance),
            "the guidance does not carry the shared restart wording: \(guidance)"
        )
    }

    func testAFailedHostSaysWhyItFailed() {
        let reason = "The host did not answer in time."
        let status = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .failed(reason)
        )

        let guidance = status.guidance ?? ""
        XCTAssertTrue(
            guidance.contains(reason),
            "the guidance does not carry the reason the host gave: \(guidance)"
        )
        XCTAssertTrue(
            guidance.contains(DshHostStatus.unreachableGuidance),
            "the guidance does not carry the shared restart wording: \(guidance)"
        )
        XCTAssertTrue(
            guidance.contains("\u{00A0} "),
            "the guidance joins its sentences without the sentence gap: \(guidance)"
        )
    }

    func testAHostNeverHeardFromSaysSo() {
        let status = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .disconnected
        )

        XCTAssertEqual(value("Host Status", in: status), "Not Connected")
        XCTAssertEqual(value("Sidecar", in: status), "Not Checked")
        XCTAssertEqual(value("Last Contact", in: status), "Never Contacted")
        XCTAssertEqual(value("Last Confirmed Online", in: status), "No Online Check Recorded")
        XCTAssertEqual(value("Engines", in: status), "Unknown")
        XCTAssertNil(status.guidance, "a host that was never tried needs no guidance")
    }

    func testAHostThatOffersNoEngineSaysSo() {
        let status = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .connected,
            engines: []
        )

        XCTAssertEqual(
            value("Engines", in: status),
            "None Available",
            "a host that publishes an empty catalog is not a host that was never read"
        )
    }

    func testTheLastContactIsWrittenInTheHostsOwnWords() {
        let status = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .connected,
            lastContact: Self.contactDate,
            lastConfirmedOnline: Self.contactDate
        )

        let contact = value("Last Contact", in: status) ?? ""
        XCTAssertTrue(contact.contains("Jun 15, 2026"), "the last contact reads \(contact)")
        // The meridiem is set apart by a narrow no-break space, so the
        // clock is read in two parts rather than as one phrase.
        XCTAssertTrue(contact.contains("1:45"), "the last contact reads \(contact)")
        XCTAssertTrue(contact.contains("PM"), "the last contact reads \(contact)")
    }

    func testTheBusyFlagMeansACallOrAConnectionIsInFlight() {
        let idle = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .connected
        )
        let busy = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .connecting,
            isBusy: true
        )

        XCTAssertFalse(idle.isBusy)
        XCTAssertTrue(busy.isBusy)
    }

    // MARK: - The guidance

    func testAnUnreachableSidecarCarriesTheSameWords() {
        let status = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .connected,
            sidecar: .unreachable("The host did not answer.")
        )

        let guidance = status.guidance ?? ""
        XCTAssertTrue(
            guidance.contains(DshHostStatus.unreachableGuidance),
            "the sidecar guidance does not carry the shared restart wording: \(guidance)"
        )
        XCTAssertTrue(guidance.contains("The host did not answer."))
    }

    func testAnUnpairedDeviceGetsThePairingWording() {
        let status = DshHostStatus(
            name: "Studio Mac",
            address: "jay-macbook.example:3180",
            state: .connected,
            sidecar: .notPaired
        )

        let guidance = status.guidance ?? ""
        XCTAssertTrue(guidance.contains("needs a fresh pairing code."), "the guidance reads \(guidance)")
        XCTAssertTrue(guidance.contains(Copy.pairCommand), "the guidance reads \(guidance)")
    }

    // MARK: - The sources

    func testTheConsoleIsFoldedBehindADiagnosticsDisclosure() throws {
        let source = try self.source("App/Views/DshHostView.swift")

        XCTAssertTrue(source.contains("DisclosureGroup"), "the console is not behind a disclosure")
        XCTAssertTrue(source.contains("\"Diagnostics\""), "the disclosure carries no diagnostics label")

        let status = try XCTUnwrap(source.range(of: "Section(\"Status\")"), "the status section is gone")
        let disclosure = try XCTUnwrap(source.range(of: "DisclosureGroup"), "the disclosure is gone")
        let endpoint = try XCTUnwrap(source.range(of: "TextField(\"Endpoint\""), "the endpoint field is gone")
        let send = try XCTUnwrap(source.range(of: "Text(\"Send\")"), "the send button is gone")

        XCTAssertLessThan(status.lowerBound, disclosure.lowerBound, "the status section is not first")
        XCTAssertLessThan(disclosure.lowerBound, endpoint.lowerBound, "the endpoint field is outside the disclosure")
        XCTAssertLessThan(disclosure.lowerBound, send.lowerBound, "the send button is outside the disclosure")
    }

    func testTheControlsThatMustNotBeUsedDuringACallAreDisabled() throws {
        let source = try self.source("App/Views/DshHostView.swift")

        XCTAssertTrue(source.contains("status.isBusy"), "the screen does not read the busy state")
        XCTAssertFalse(
            source.contains("private var isBusy"),
            "the busy flag is computed from nothing again"
        )
    }

    func testTheGuidanceWordingIsTheOneTheRestOfTheAppUses() throws {
        let gate = try self.source("App/Views/HostGateView.swift")

        XCTAssertTrue(
            gate.contains(DshHostStatus.unreachableGuidance),
            "the unreachable card no longer carries the wording the status screen uses"
        )
    }

    func testTheScreenDrawsWithTheTokenLayer() throws {
        let source = try self.source("App/Views/DshHostView.swift")

        let forbidden = [
            "\\.system\\(\\s*size:\\s*[0-9]",
            "cornerRadius:\\s*[0-9]",
        ]
        for pattern in forbidden {
            let regex = try NSRegularExpression(pattern: pattern)
            XCTAssertEqual(
                regex.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source)),
                0,
                "the status screen draws with a literal of its own: \(pattern)"
            )
        }
    }

    func testTheScreenShowsNoVersionItHasNoSourceFor() throws {
        let model = try self.source("App/Models/DshHostStatus.swift")

        XCTAssertFalse(
            model.contains("Version"),
            "the status screen shows a version, and the app has no source for one"
        )
    }

    // MARK: - The helpers

    /// The value one row carries.
    private func value(_ label: String, in status: DshHostStatus) -> String? {
        status.rows.first { $0.label == label }?.value
    }

    /// The moment the app heard from the host.
    ///
    /// It is fixed in UTC and read in the zone the status screen writes in,
    /// so the test says the same thing on every machine.
    private static var contactDate: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(
            year: 2026,
            month: 6,
            day: 15,
            hour: 18,
            minute: 45
        ))!
    }

    /// A source file of the app, read from the checkout the tests were
    /// built from.
    ///
    /// The tree is found from the path this file was compiled from, and a
    /// tree that is not there fails the test rather than passing it quietly.
    private func source(_ relativePath: String) throws -> String {
        let testsFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = testsFolder
            .deletingLastPathComponent()
            .appendingPathComponent(relativePath)
        let data = try XCTUnwrap(
            FileManager.default.contents(atPath: file.path),
            "the source at \(relativePath) is not reachable from the test bundle"
        )
        return String(decoding: data, as: UTF8.self)
    }
}
