import XCTest
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
@testable import Clutch

final class SteerFailureTests: XCTestCase {
    func testMissingTokenAndBadHostNeverReachedTheSidecar() {
        XCTAssertTrue(SteerFailure.failedBeforeSend(ChatClientError.missingToken))
        XCTAssertTrue(SteerFailure.failedBeforeSend(ChatClientError.badHost))
    }

    func testRefusedSteerNeverInjectedTheText() {
        XCTAssertTrue(SteerFailure.failedBeforeSend(ChatClientError.steerRejected("Muse has no active turn to steer.")))
    }

    func testAnswerThatIsNotHTTPLeavesTheOutcomeUnknown() {
        XCTAssertFalse(SteerFailure.failedBeforeSend(ChatClientError.http(-1)))
    }

    func testTimeoutAndLostConnectionLeaveTheOutcomeUnknown() {
        XCTAssertFalse(SteerFailure.failedBeforeSend(URLError(.timedOut)))
        XCTAssertFalse(SteerFailure.failedBeforeSend(URLError(.networkConnectionLost)))
        XCTAssertFalse(SteerFailure.failedBeforeSend(URLError(.cancelled)))
    }

    func testUnreadableAnswerLeavesTheOutcomeUnknown() {
        XCTAssertFalse(SteerFailure.failedBeforeSend(URLError(.cannotParseResponse)))
    }

    func testFailuresBeforeTheRequestLeftPutTheTextBack() {
        XCTAssertTrue(SteerFailure.failedBeforeSend(URLError(.cannotFindHost)))
        XCTAssertTrue(SteerFailure.failedBeforeSend(URLError(.cannotConnectToHost)))
        XCTAssertTrue(SteerFailure.failedBeforeSend(URLError(.notConnectedToInternet)))
        XCTAssertTrue(SteerFailure.failedBeforeSend(URLError(.secureConnectionFailed)))
    }

    func testUnknownErrorIsTreatedAsOneThatNeverLeft() {
        struct Boom: Error {}
        XCTAssertTrue(SteerFailure.failedBeforeSend(Boom()))
    }
}

/// The composer key promises.
///
/// E2: a footer has to name the keys that do what it says.  SwiftUI sends
/// on Return and starts a new line on Option+Return, so a footer that
/// names Shift+Return as the newline key promises a key that does not do
/// it.
final class ComposerKeyPromiseTests: XCTestCase {
    func testTheMacFooterNamesTheKeyThatAddsALine() {
        XCTAssertTrue(Copy.macComposerKeys.contains("Return sends"))
        XCTAssertTrue(Copy.macComposerKeys.contains("Option+Return adds a line"))
    }

    func testTheMacFooterDoesNotPromiseShiftReturn() {
        // The old footer said Shift+Return adds a line.  It does not: the
        // new line key is Option+Return, and Shift+Return sends like
        // Return does.
        XCTAssertFalse(Copy.macComposerKeys.contains("Shift+Return"))
    }
}

/// The actions a transcript row carries.
///
/// E8: every message can be copied, and the turn that failed can be sent
/// again through the same path as any other turn, so a retry is reported
/// and can fail exactly like the first attempt.
@MainActor
final class MessageActionTests: XCTestCase {
    func testTheFailedTurnIsOfferedForRetry() async throws {
        let fixture = MessageActionFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model

        model.draft = "Ship the fix"
        model.send()
        try await fixture.waitUntil { fixture.requests.count == 1 }
        fixture.requests[0].events.yield(.failed("The host refused the turn."))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.text, "Ship the fix")
        XCTAssertEqual(
            model.bubbles.first(where: { $0.id == failed.bubbleId })?.text,
            "Ship the fix"
        )
        XCTAssertNotNil(model.sendError)
    }

    func testRetrySendsTheFailedTurnAgainThroughTheSamePath() async throws {
        let fixture = MessageActionFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model

        model.draft = "Ship the fix"
        model.send()
        try await fixture.waitUntil { fixture.requests.count == 1 }
        fixture.requests[0].events.yield(.failed("The host refused the turn."))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        // The owner has started typing something else, and a retry must
        // not eat it.
        model.draft = "half-written note"
        model.retryFailedTurn()
        try await fixture.waitUntil { fixture.requests.count == 2 }
        XCTAssertEqual(fixture.requests[1].prompt, "Ship the fix")
        XCTAssertEqual(model.draft, "half-written note")
    }

    func testASuccessfulRetryClearsTheFailedTurn() async throws {
        let fixture = MessageActionFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model

        model.draft = "Ship the fix"
        model.send()
        try await fixture.waitUntil { fixture.requests.count == 1 }
        fixture.requests[0].events.yield(.failed("The host refused the turn."))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        model.retryFailedTurn()
        try await fixture.waitUntil { fixture.requests.count == 2 }
        fixture.requests[1].events.yield(.done(
            stopReason: "end_turn",
            sessionId: "fixture-chat",
            remoteSessionId: "fixture-thread"
        ))
        fixture.requests[1].events.finish()
        try await fixture.waitUntil { !model.isSending }

        XCTAssertNil(model.failedTurn)
        XCTAssertNil(model.sendError)
    }

    func testAQueuedFailureStillCarriesARetryRow() async throws {
        let fixture = MessageActionFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model

        model.draft = "First turn"
        model.send()
        try await fixture.waitUntil { fixture.requests.count == 1 }
        model.draft = "Queued follow-up"
        model.queueDraft()
        XCTAssertEqual(model.queuedTurns.count, 1)
        fixture.requests[0].events.yield(.done(
            stopReason: "end_turn",
            sessionId: "fixture-chat",
            remoteSessionId: "fixture-thread"
        ))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { fixture.requests.count == 2 }

        fixture.requests[1].events.yield(.failed("The host refused the turn."))
        fixture.requests[1].events.finish()
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.text, "Queued follow-up")
        XCTAssertEqual(
            model.bubbles.first(where: { $0.id == failed.bubbleId })?.text,
            "Queued follow-up"
        )
        // The words live in one place: the failed bubble carrying the
        // retry, not a still-queued item as well.
        XCTAssertTrue(model.queuedTurns.isEmpty)
    }

    func testATurnEndingOnAFailedStopReasonIsNotOfferedForRetry() async throws {
        let fixture = MessageActionFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model

        model.draft = "Ship the fix"
        model.send()
        try await fixture.waitUntil { fixture.requests.count == 1 }
        fixture.requests[0].events.yield(.done(
            stopReason: "max_tokens",
            sessionId: "fixture-chat",
            remoteSessionId: "fixture-thread"
        ))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.text, "Ship the fix")
        XCTAssertEqual(
            model.bubbles.first(where: { $0.id == failed.bubbleId })?.text,
            "Ship the fix"
        )
        // The host took the turn and then stopped on an error, so it is
        // not a rejection before dispatch:  the owner is sent to the
        // thread instead of being handed a second send.
        XCTAssertEqual(failed.delivery, .uncertain)
        XCTAssertFalse(model.canRetryFailedTurn)
    }

    func testACancelledTurnCarriesNoRetry() async throws {
        let fixture = MessageActionFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model

        model.draft = "Ship the fix"
        model.send()
        try await fixture.waitUntil { fixture.requests.count == 1 }
        fixture.requests[0].events.yield(.done(
            stopReason: "cancelled",
            sessionId: "fixture-chat",
            remoteSessionId: "fixture-thread"
        ))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        XCTAssertNil(model.failedTurn)
    }

    func testAQueuedTransportFailureStillWarnsAboutTheUnconfirmedSubmission() async throws {
        let fixture = MessageActionFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model

        model.draft = "First turn"
        model.send()
        try await fixture.waitUntil { fixture.requests.count == 1 }
        model.draft = "Queued follow-up"
        model.queueDraft()
        fixture.requests[0].events.yield(.done(
            stopReason: "end_turn",
            sessionId: "fixture-chat",
            remoteSessionId: "fixture-thread"
        ))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { fixture.requests.count == 2 }

        // A timeout leaves the outcome unknown: the queued message may
        // have been applied remotely, so the warning that guards against
        // sending it twice must survive the queue item dropping out.
        fixture.requests[1].events.finish(throwing: URLError(.timedOut))
        try await fixture.waitUntil { !model.isSending }

        XCTAssertEqual(model.failedTurn?.text, "Queued follow-up")
        XCTAssertTrue(model.queuedTurns.isEmpty)
        XCTAssertTrue(
            model.sendError?.contains("Check the thread before sending this queued message again.") ?? false
        )
    }

    func testARetryTheHostWillNotTakeKeepsItsWords() async throws {
        // A retry the host will not take must not lose the words:  here
        // an image on a model that does not take images, so the retry is
        // refused before it reaches the sidecar.  The words go back to
        // the composer, so the owner can shrink the message and send it
        // again.
        let fixture = MessageActionFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model

        model.modelId = "fixture-model"
        model.attachments = [ChatAttachment(mimeType: "image/png", data: "aGVsbG8=", name: "shot.png")]
        model.draft = "Ship the fix"
        model.send()
        try await fixture.waitUntil { fixture.requests.count == 1 }
        fixture.requests[0].events.yield(.failed("The host refused the turn."))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.images.count, 1, "the failed turn carries its image")

        // The catalog now says the model does not take images, so the
        // retry is refused before it leaves the phone.
        model.catalog = EngineCatalog(engines: [
            EngineDescriptor(
                id: model.engine,
                label: "Fixture",
                available: true,
                models: [
                    EngineModel(
                        id: "fixture-model",
                        label: "Fixture",
                        value: "fixture-model",
                        images: false
                    )
                ],
                effortLevels: [],
                effortConfigId: "effort",
                modelConfigId: "model"
            )
        ])

        model.retryFailedTurn()

        XCTAssertEqual(fixture.requests.count, 1, "the refused retry never reached the sidecar")
        XCTAssertEqual(model.pendingRestore, "Ship the fix", "the retry's words went back to the composer")
    }

    func testCopyPutsTheMessageOnThePasteboard() {
        MessageClipboard.copy("Copied message")
        #if os(iOS)
        XCTAssertEqual(UIPasteboard.general.string, "Copied message")
        #else
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Copied message")
        #endif
    }
}

/// A thread model whose host answers with the events the test hands it.
@MainActor
private final class MessageActionFixture {
    struct Request {
        let prompt: String
        let events: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    }

    private let drafts = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
    private(set) var requests: [Request] = []
    lazy var model: SessionThreadModel = {
        let model = SessionThreadModel(
            host: ClutchHost(name: "Fixture", origin: URL(string: "https://fixture.example")!),
            session: AcpSessionInfo(sessionId: "fixture-thread"),
            draftDirectory: drafts
        ) { [weak self] _, prompt in
            let (stream, events) = AsyncThrowingStream<ChatStreamEvent, Error>.makeStream()
            self?.requests.append(Request(prompt: prompt, events: events))
            return stream
        }
        model.phase = .ready
        return model
    }()

    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if !condition() { throw MessageActionTimeout() }
    }

    func cleanUp() {
        model.stop()
        model.flushDraft()
        for request in requests { request.events.finish() }
        try? FileManager.default.removeItem(at: drafts)
    }

    private struct MessageActionTimeout: Error {}
}
