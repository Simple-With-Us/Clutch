import Foundation
import XCTest
@testable import Clutch

/// H4: the conversation goes to the phone.
///
/// The payload names a thread the way the app already names one, and the
/// host it travels through is named the way two devices can agree on:  the
/// origin, because a host id is minted by the device that paired it.
final class PhoneHandoffTests: XCTestCase {

    // MARK: - The payload

    func testThePayloadNamesTheHostByItsOrigin() throws {
        let host = ClutchHost(name: "Mac", origin: try XCTUnwrap(URL(string: "https://host.example:3180")))
        let payload = PhoneHandoffPayload(hostOrigin: host.origin.absoluteString, engine: "mcode", sessionId: "s-1")
        XCTAssertEqual(payload.hostOrigin, "https://host.example:3180")
        XCTAssertEqual(payload.origin, host.origin)
    }

    func testThePayloadCarriesTheEngineWithTheSession() {
        let payload = PhoneHandoffPayload(hostOrigin: "https://host.example:3180", engine: "muse", sessionId: "s-2")
        XCTAssertEqual(payload.engine, "muse")
        XCTAssertEqual(payload.sessionId, "s-2")
    }

    func testThePayloadSurvivesTheWire() throws {
        let payload = PhoneHandoffPayload(
            hostOrigin: "https://host.example:3180",
            engine: "mcode",
            sessionId: "s-3",
            title: "Refactor the parser",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .phoneHandoff
        let read = try decoder.decode(PhoneHandoffPayload.self, from: data)
        XCTAssertEqual(read, payload)
    }

    // MARK: - The deep link

    func testTheDeepLinkIsTheOneTheAppAlreadyReads() throws {
        let payload = PhoneHandoffPayload(hostOrigin: "https://host.example:3180", engine: "mcode", sessionId: "s-4")
        let hostID = UUID()
        let url = try XCTUnwrap(payload.threadURL(hostID: hostID))
        let link = try XCTUnwrap(ThreadLink.parse(url))
        XCTAssertEqual(link.sessionId, "s-4")
        XCTAssertEqual(link.engine, "mcode")
        XCTAssertEqual(link.hostId, hostID)
    }

    func testTheDeepLinkCanNameTheThreadWithoutAHost() throws {
        let payload = PhoneHandoffPayload(hostOrigin: "https://host.example:3180", engine: "mcode", sessionId: "s-5")
        let url = try XCTUnwrap(payload.threadURL(hostID: nil))
        let link = try XCTUnwrap(ThreadLink.parse(url))
        XCTAssertEqual(link.sessionId, "s-5")
        XCTAssertNil(link.hostId)
    }

    // MARK: - The host the two devices agree on

    func testTheOriginIsTheOneBothDevicesAgreeOn() throws {
        let mac = ClutchHost(name: "Mac", origin: try XCTUnwrap(URL(string: "https://host.example:3180")))
        let phone = ClutchHost(name: "Mac", origin: try XCTUnwrap(URL(string: "https://host.example:3180")))
        // The host id is minted by the device that paired the host, so the
        // two devices do not agree on it, and the origin is what they do.
        XCTAssertNotEqual(mac.id, phone.id)
        let payload = PhoneHandoffPayload(hostOrigin: mac.origin.absoluteString, engine: "mcode", sessionId: "s-6")
        XCTAssertTrue(phone.isSameOrigin(try XCTUnwrap(payload.origin)))
    }

    func testAnotherPortIsAnotherHost() throws {
        let mac = ClutchHost(name: "Mac", origin: try XCTUnwrap(URL(string: "https://host.example:3180")))
        let other = ClutchHost(name: "Mac", origin: try XCTUnwrap(URL(string: "https://host.example:3181")))
        let payload = PhoneHandoffPayload(hostOrigin: mac.origin.absoluteString, engine: "mcode", sessionId: "s-7")
        XCTAssertFalse(other.isSameOrigin(try XCTUnwrap(payload.origin)))
    }

    // MARK: - The host's answer

    func testTheHostsAnswerSaysWhetherThePhoneWasHeardFrom() throws {
        let data = Data(#"{"id":"handoff-1","phoneSeenAt":1700000000000,"phoneReachable":true}"#.utf8)
        let delivery = try PhoneHandoffClient.decodeDelivery(data)
        XCTAssertEqual(delivery.id, "handoff-1")
        XCTAssertTrue(delivery.phoneReachable)
        XCTAssertEqual(delivery.phoneSeenAt, Date(timeIntervalSince1970: 1_700_000_000))
    }

    func testAHostThatHasNotHeardFromThePhoneSaysSo() throws {
        let data = Data(#"{"id":"handoff-2","phoneSeenAt":null,"phoneReachable":false}"#.utf8)
        let delivery = try PhoneHandoffClient.decodeDelivery(data)
        XCTAssertFalse(delivery.phoneReachable)
        XCTAssertNil(delivery.phoneSeenAt)
    }

    func testTheInboxCarriesTheConversationTheHostIsHolding() throws {
        let json = """
        {"payload":{"hostOrigin":"https://host.example:3180","engine":"muse","sessionId":"s-8","title":"Refactor","createdAt":"2023-11-14T22:13:20Z"},"pendingId":"handoff-8"}
        """
        let inbox = try XCTUnwrap(try PhoneHandoffClient.decodeInbox(Data(json.utf8)))
        XCTAssertEqual(inbox.payload.sessionId, "s-8")
        XCTAssertEqual(inbox.payload.engine, "muse")
        XCTAssertEqual(inbox.payload.title, "Refactor")
        XCTAssertEqual(inbox.payload.createdAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(inbox.pendingId, "handoff-8")
    }

    func testAnEmptyInboxIsNoConversation() throws {
        XCTAssertNil(try PhoneHandoffClient.decodeInbox(Data(#"{"payload":null}"#.utf8)))
    }

    func testTheHandoffTimeIsReadWithOrWithoutAFraction() throws {
        let json = #"{"payload":{"hostOrigin":"https://host.example:3180","engine":"muse","sessionId":"s-9","createdAt":"2023-11-14T22:13:20.250Z"}}"#
        let inbox = try XCTUnwrap(try PhoneHandoffClient.decodeInbox(Data(json.utf8)))
        XCTAssertEqual(inbox.payload.createdAt.timeIntervalSince1970, 1_700_000_000.25, accuracy: 0.001)
    }

    // MARK: - The failure the owner sees

    func testAFailedHandoffSaysWhatWentWrong() {
        XCTAssertEqual(
            PhoneHandoffClient.failureMessage(ChatClientError.missingToken),
            "This host is not paired on this device."
        )
        XCTAssertEqual(
            PhoneHandoffClient.failureMessage(ChatClientError.badHost),
            "This host has no usable address."
        )
        XCTAssertEqual(PhoneHandoffClient.failureMessage(ChatClientError.http(503)), "The host answered 503.")
    }

    func testTheFailureNamesTheKindAndNotTheAddress() {
        XCTAssertEqual(PhoneHandoffClient.failureReason(ChatClientError.http(404)), "status=404")
        XCTAssertEqual(PhoneHandoffClient.failureReason(ChatClientError.missingToken), "no credential")
    }

    // MARK: - The surfaces

    func testBothAppsOfferTheHandoffAndDrawTheSharedBanner() throws {
        for surface in ["App/Views/SessionThreadView.swift", "Mac/ChatViewMac.swift"] {
            let text = try source(of: surface)
            XCTAssertTrue(
                text.contains("PhoneHandoffClient.send"),
                "\(surface) does not hand the conversation to the phone"
            )
            XCTAssertTrue(
                text.contains("ClutchErrorBanner"),
                "\(surface) does not draw the shared banner"
            )
        }
    }

    func testThePhoneTakesTheHandoffOffTheHost() throws {
        let controller = try source(of: "App/Services/ClutchActivityController.swift")
        XCTAssertTrue(controller.contains("PhoneHandoffClient.pending"))
        XCTAssertTrue(controller.contains("ThreadLinkRouter.shared.request"))
        XCTAssertTrue(controller.contains("PhoneHandoffClient.acknowledge"))
    }

    // MARK: - The source itself

    /// The source of one file in the app tree.
    ///
    /// The tree is found from the path this file was compiled from, so the
    /// test reads the file it checks, and a tree that is not there fails
    /// the test rather than passing it quietly.
    private func source(of relativePath: String) throws -> String {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(relativePath)
        let data = try XCTUnwrap(
            FileManager.default.contents(atPath: file.path),
            "\(relativePath) is not reachable from the test bundle"
        )
        return String(decoding: data, as: UTF8.self)
    }
}
