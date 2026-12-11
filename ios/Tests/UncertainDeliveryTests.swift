import XCTest
@testable import Clutch

/// The uncertain-delivery slice:  a turn that failed in a way that
/// leaves the outcome unknown cannot be sent again, because the
/// sidecar may have taken it and be running it now.
final class UncertainDeliveryTests: XCTestCase {
    @MainActor
    func testALostConnectionAfterHostOutputLeavesTheTurnUncertain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Run the long task"
        model.send()
        try await fixture.waitForRequests(1)

        // The sidecar took the turn and answered, then the connection
        // was lost:  what the host did with the prompt is unknown.
        fixture.requests[0].events.yield(.started(sessionId: "fixture-chat", engine: "mcode"))
        fixture.requests[0].events.yield(.message("Working on it"))
        fixture.requests[0].events.finish(throwing: URLError(.networkConnectionLost))
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.text, "Run the long task")
        XCTAssertEqual(failed.delivery, .uncertain)
        XCTAssertEqual(model.failedTurnDelivery(for: failed.bubbleId), .uncertain)
        XCTAssertNil(model.failedTurnDelivery(for: "another-bubble"))
        // The words that did arrive are still on screen.
        XCTAssertTrue(model.bubbles.contains { $0.text.contains("Working on it") })

        // The owner is sent to the thread instead of being handed a
        // second send, and the failure says why.
        XCTAssertFalse(model.canRetryFailedTurn)
        XCTAssertTrue(model.sendError?.contains("Check the thread") == true)
        XCTAssertTrue(model.sendError?.contains("uncertain") == true)

        // A retry must not send the prompt a second time, and it must
        // not hand the words back to the composer either.
        model.retryFailedTurn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertTrue(model.draft.isEmpty)
    }

    @MainActor
    func testAnExplicitHostRefusalIsCertainAndCanBeSentAgain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Try the model again"
        model.send()
        try await fixture.waitForRequests(1)

        // The host refused the turn outright, so it never took it.
        fixture.requests[0].events.yield(.started(sessionId: "fixture-chat", engine: "mcode"))
        fixture.requests[0].events.yield(.failed("The requested model is unavailable."))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .certain)
        XCTAssertTrue(model.canRetryFailedTurn)
        XCTAssertEqual(model.sendError, "The requested model is unavailable.")

        // A retry sends the same words again, and it goes out the way
        // the first attempt went out.
        model.retryFailedTurn()
        try await fixture.waitForRequests(2)
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertEqual(fixture.requests[1].prompt, "Try the model again")
        fixture.requests[1].events.yield(.done(
            stopReason: "end_turn",
            sessionId: "fixture-chat",
            remoteSessionId: "fixture-thread"
        ))
        fixture.requests[1].events.finish()
        try await fixture.waitUntil { !model.isSending }
    }

    @MainActor
    func testAFailureTheHostNamesAfterItProducedOutputIsUncertain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Run the long task"
        model.send()
        try await fixture.waitForRequests(1)

        // The host took the turn and produced output, and then it failed.
        // The failure names a reason, but the turn already ran, so a
        // retry would run the same prompt twice.
        fixture.requests[0].events.yield(.started(sessionId: "fixture-chat", engine: "mcode"))
        fixture.requests[0].events.yield(.message("Working on it"))
        fixture.requests[0].events.yield(.failed("The model gave up."))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .uncertain)
        XCTAssertFalse(model.canRetryFailedTurn)
        XCTAssertTrue(model.sendError?.contains("Check the thread") == true)
        // The reason the host gave stays on screen, with the guidance
        // added to it.
        XCTAssertTrue(model.sendError?.contains("The model gave up.") == true)
        // The output that did arrive is still on screen.
        XCTAssertTrue(model.bubbles.contains { $0.text.contains("Working on it") })

        // A retry must not send the prompt a second time.
        model.retryFailedTurn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requests.count, 1)
    }

    @MainActor
    func testAFailureBeforeDispatchIsCertainAndCanBeSentAgain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Reach the host"
        model.send()
        try await fixture.waitForRequests(1)

        // The request never left the device, so no host took the turn.
        fixture.requests[0].events.finish(throwing: ChatClientError.badHost)
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .certain)
        XCTAssertTrue(model.canRetryFailedTurn)
        XCTAssertEqual(model.sendError, ChatClientError.badHost.localizedDescription)
        XCTAssertFalse(model.bubbles.contains { $0.role == .assistant })

        // A retry sends the same words again.
        model.retryFailedTurn()
        try await fixture.waitForRequests(2)
        XCTAssertEqual(fixture.requests[1].prompt, "Reach the host")
        fixture.requests[1].events.yield(.done(
            stopReason: "end_turn",
            sessionId: "fixture-chat",
            remoteSessionId: "fixture-thread"
        ))
        fixture.requests[1].events.finish()
        try await fixture.waitUntil { !model.isSending }
    }

    func testTheClassifierReadsTheErrorTaxonomy() {
        // A failure that certainly never reached the sidecar.
        XCTAssertEqual(TurnFailureDelivery.delivery(for: ChatClientError.badHost), .certain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: ChatClientError.missingToken), .certain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: ChatClientError.http(409)), .certain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.cannotFindHost)), .certain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.cannotConnectToHost)), .certain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.notConnectedToInternet)), .certain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.secureConnectionFailed)), .certain)

        // A failure that leaves the outcome unknown.
        XCTAssertEqual(TurnFailureDelivery.delivery(for: ChatClientError.http(500)), .uncertain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: ChatClientError.http(503)), .uncertain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: ChatClientError.steerRejected("Not now.")), .uncertain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.timedOut)), .uncertain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.networkConnectionLost)), .uncertain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.cancelled)), .uncertain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.cannotParseResponse)), .uncertain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.cannotDecodeContentData)), .uncertain)
        // A URL failure that is not one of the codes that prove the request
        // never left the device may have happened after the sidecar took it.
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.badServerResponse)), .uncertain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.zeroByteResource)), .uncertain)
        XCTAssertEqual(TurnFailureDelivery.delivery(for: URLError(.httpTooManyRedirects)), .uncertain)
        // An error the client does not recognise says nothing about whether
        // the turn ran, so it is not a rejection before dispatch either.
        XCTAssertEqual(TurnFailureDelivery.delivery(for: UnknownFailure()), .uncertain)
    }
    @MainActor
    func testAStreamThatYieldsNoEventsAndEndsIsUncertain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Start the turn"
        model.send()
        try await fixture.waitForRequests(1)

        // The stream closed without the host saying anything:  no event
        // is not proof of no send, so the sidecar may have taken the
        // turn and be running it now.
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.text, "Start the turn")
        XCTAssertEqual(failed.delivery, .uncertain)
        XCTAssertFalse(model.canRetryFailedTurn)
        XCTAssertTrue(model.sendError?.contains("uncertain") == true)
        XCTAssertTrue(model.sendError?.contains("Check the thread") == true)
        XCTAssertEqual(
            model.bubbles.first(where: { $0.id == failed.bubbleId })?.text,
            "Start the turn"
        )

        // A retry must not send the prompt a second time, and the words
        // do not go back to the composer.
        model.retryFailedTurn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertTrue(model.draft.isEmpty)
    }

    @MainActor
    func testAStreamThatEndsWithNoTerminalEventIsUncertain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Start the turn"
        model.send()
        try await fixture.waitForRequests(1)

        // The host opened the chat and then the stream closed without
        // the host saying how the turn went.
        fixture.requests[0].events.yield(.started(sessionId: "fixture-chat", engine: "mcode"))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .uncertain)
        XCTAssertFalse(model.canRetryFailedTurn)
        XCTAssertTrue(model.sendError?.contains("uncertain") == true)

        // A retry must not send the prompt a second time.
        model.retryFailedTurn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requests.count, 1)
    }

    @MainActor
    func testATurnEndingOnAnErrorStopReasonIsUncertain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Ship the fix"
        model.send()
        try await fixture.waitForRequests(1)

        // The host took the turn and then stopped on an error, so it is
        // not a rejection before dispatch.
        fixture.requests[0].events.yield(.done(
            stopReason: "max_tokens",
            sessionId: "fixture-chat",
            remoteSessionId: "fixture-thread"
        ))
        fixture.requests[0].events.finish()
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .uncertain)
        XCTAssertFalse(model.canRetryFailedTurn)
        XCTAssertTrue(model.sendError?.contains("Check the thread") == true)
        // The words live in the transcript, not back in the composer.
        XCTAssertTrue(model.draft.isEmpty)
        XCTAssertEqual(
            model.bubbles.first(where: { $0.id == failed.bubbleId })?.text,
            "Ship the fix"
        )

        // A retry must not send the prompt a second time.
        model.retryFailedTurn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testTheCheckReadsWhatTheThreadFound() {
        // The host's history carries the words of the attempt.  Nothing
        // ties that prompt to this attempt, so the check says the host
        // has the words and stops there:  it never says the host took
        // the turn.
        XCTAssertEqual(
            ThreadCheck.outcome(
                hostHasTheWords: true,
                historyMayBeTruncated: false,
                historyLoaded: true
            ),
            .hostHasTheWordsButNotThisTurn
        )
        // The history arrived and carries no prompt of this attempt:
        // nothing says the host refused the turn, so it may still be
        // running and the turn stays uncertain.
        XCTAssertEqual(
            ThreadCheck.outcome(
                hostHasTheWords: false,
                historyMayBeTruncated: false,
                historyLoaded: true
            ),
            .hostHasNotShownTheTurn
        )
        // A history too short to hold every turn cannot say anything.
        XCTAssertEqual(
            ThreadCheck.outcome(
                hostHasTheWords: false,
                historyMayBeTruncated: true,
                historyLoaded: true
            ),
            .historyTooShortToTell
        )
        // A history too short to hold every turn that carries the words
        // still says the host has them:  the slice is a tail, so the
        // newest prompts are the ones it holds.
        XCTAssertEqual(
            ThreadCheck.outcome(
                hostHasTheWords: true,
                historyMayBeTruncated: true,
                historyLoaded: true
            ),
            .hostHasTheWordsButNotThisTurn
        )
    }

    /// The host's history carries no prompt id, so the words of an
    /// attempt cannot be told from the words of another turn that
    /// carried the same text.  The check reads the words and stops
    /// there.
    func testTheHostHasTheWords() {
        XCTAssertTrue(
            ThreadCheck.hasTheWords(in: ["Run the tests", "Ship the fix"], text: "Run the tests")
        )
        // The same words sent twice are still the words.
        XCTAssertTrue(
            ThreadCheck.hasTheWords(in: ["Run the tests", "Run the tests"], text: "Run the tests")
        )
        // The words are compared the way the transcript compares them.
        XCTAssertTrue(
            ThreadCheck.hasTheWords(in: ["  Run the tests  "], text: "Run the tests")
        )
        XCTAssertFalse(
            ThreadCheck.hasTheWords(in: ["Ship the fix"], text: "Run the tests")
        )
    }

    /// A check that never got the history has nothing to read.  The
    /// transcript still on screen holds the failed turn's own words, so
    /// it cannot be read as the host's truth in either direction.
    func testTheCheckSaysNothingWhenTheHistoryNeverArrived() {
        // The history never loaded, so the check has nothing to read.
        XCTAssertEqual(
            ThreadCheck.outcome(
                hostHasTheWords: false,
                historyMayBeTruncated: false,
                historyLoaded: false
            ),
            .historyUnavailable
        )
        // The transcript still holds the failed turn's own bubble, so it
        // carries the words of the attempt.  Read as the host's history
        // it would claim the host took the turn, so a history that never
        // arrived says nothing at all.
        XCTAssertEqual(
            ThreadCheck.outcome(
                hostHasTheWords: true,
                historyMayBeTruncated: false,
                historyLoaded: false
            ),
            .historyUnavailable
        )
        // A history that never arrived is not a history too short to
        // tell:  that one says the host may have taken the turn, and this
        // one says nothing at all.
        XCTAssertEqual(
            ThreadCheck.outcome(
                hostHasTheWords: false,
                historyMayBeTruncated: true,
                historyLoaded: false
            ),
            .historyUnavailable
        )
    }

    /// The check must not read the transcript that is already on screen as
    /// the host's truth when the reload never arrived.  That transcript
    /// still holds the failed turn's own words, so reading it would claim
    /// the host took the turn and drop the words on the floor.
    @MainActor
    func testACheckWithoutTheHistoryKeepsTheTurnUncertain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Ship the fix"
        model.send()
        try await fixture.waitForRequests(1)

        fixture.requests[0].events.finish(throwing: ChatClientError.http(500))
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .uncertain)

        // A reload that is already running leaves the transcript exactly
        // as it is, so no fresh history ever arrives.
        model.phase = .loading
        await model.checkFailedTurnAgainstThread()

        // The turn is still uncertain:  the host never said it took the
        // words, so the check may not say so either.
        XCTAssertEqual(model.failedTurn?.delivery, .uncertain)
        XCTAssertFalse(model.canRetryFailedTurn)
        // The words are still in the transcript.
        XCTAssertTrue(model.bubbles.contains { $0.text == "Ship the fix" })
        // And the owner is told the check could not be made.
        XCTAssertTrue(model.sendError?.contains("not available") == true)
    }

    /// The host's history carries no prompt id, so a prompt with the
    /// turn's words proves nothing:  the same words may have been sent
    /// before.  A check that finds only the older prompt has not seen
    /// this attempt, so the turn stays uncertain:  no resend, and no
    /// claim that the host took it.
    @MainActor
    func testACheckThatFindsOnlyAnOlderIdenticalPromptKeepsTheTurnUncertain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        // The thread already carries the same words from an earlier turn,
        // and the host still shows only that one after the attempt.
        fixture.snapshots = [
            fixture.snapshot(prompts: ["Run the tests"]),
            fixture.snapshot(prompts: ["Run the tests"])
        ]
        await model.reload()
        XCTAssertEqual(model.bubbles.filter { $0.role == .user }.count, 1)

        model.draft = "Run the tests"
        model.send()
        try await fixture.waitForRequests(1)
        fixture.requests[0].events.finish(throwing: URLError(.networkConnectionLost))
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .uncertain)

        await model.checkFailedTurnAgainstThread()

        // The turn is still uncertain:  the host has not shown this
        // attempt, and it may still be running it.
        XCTAssertEqual(model.failedTurn?.delivery, .uncertain)
        XCTAssertFalse(model.canRetryFailedTurn)
        // The check does not claim the host took the turn.
        XCTAssertFalse(model.sendError?.contains("took this turn") == true)
        // The words are still in the transcript.
        XCTAssertTrue(model.bubbles.contains { $0.text == "Run the tests" })
        // And nothing was sent a second time.
        model.retryFailedTurn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requests.count, 1)
    }

    /// A check that finds no prompt of this attempt cannot say the host
    /// refused it:  the host may have taken the turn and not shown it
    /// yet.  So the turn stays uncertain and the retry that would send
    /// the words a second time is not offered.
    @MainActor
    func testACheckWithNoMatchDoesNotOfferASafeRetry() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        // The host's history holds another turn and nothing of this one.
        fixture.snapshots = [
            fixture.snapshot(prompts: ["Ship the fix"]),
            fixture.snapshot(prompts: ["Ship the fix"])
        ]
        await model.reload()

        model.draft = "Run the tests"
        model.send()
        try await fixture.waitForRequests(1)
        fixture.requests[0].events.finish(throwing: URLError(.networkConnectionLost))
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .uncertain)

        await model.checkFailedTurnAgainstThread()

        // The turn is still uncertain:  the host has not shown it, and
        // nothing says it refused it.
        XCTAssertEqual(model.failedTurn?.delivery, .uncertain)
        XCTAssertFalse(model.canRetryFailedTurn)
        // The words are still in the transcript.
        XCTAssertTrue(model.bubbles.contains { $0.text == "Run the tests" })
        // And the retry that would run the prompt twice is not taken.
        model.retryFailedTurn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requests.count, 1)
    }

    /// The host's history carries no id for a prompt, so a check may
    /// never say the host took the turn:  a prompt with the attempt's
    /// words may be another client's.  The turn stays uncertain, and
    /// the failed bubble is not added a second time on top of the
    /// host's own copy of the words.
    @MainActor
    func testACheckNeverEndsTheFailure() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        // The host showed one prompt with these words before the attempt
        // and two after it.
        fixture.snapshots = [
            fixture.snapshot(prompts: ["Run the tests"]),
            fixture.snapshot(prompts: ["Run the tests", "Run the tests"])
        ]
        await model.reload()

        model.draft = "Run the tests"
        model.send()
        try await fixture.waitForRequests(1)
        fixture.requests[0].events.finish(throwing: URLError(.networkConnectionLost))
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .uncertain)

        await model.checkFailedTurnAgainstThread()

        // The turn is still uncertain:  the host's history carries the
        // words, but nothing ties them to this attempt.
        XCTAssertNotNil(model.failedTurn)
        XCTAssertFalse(model.canRetryFailedTurn)
        XCTAssertFalse(model.sendError?.contains("took this turn") == true)
        // The host's own copy of the words is the one in the transcript:
        // the failed bubble is not added on top of it.
        XCTAssertEqual(model.bubbles.filter { $0.role == .user }.count, 2)
        // And nothing was sent a second time.
        model.retryFailedTurn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requests.count, 1)
    }

    /// A prompt with the attempt's words that another client sent while
    /// the check was running is not this attempt.  The host's history
    /// carries no id for a prompt, so a check that counted the words
    /// would read that prompt as the attempt and would clear a turn that
    /// may still be running.  The turn stays uncertain instead.
    @MainActor
    func testACheckThatFindsAnIdenticalPromptFromAnotherClientKeepsTheTurnUncertain() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        // The thread carried no prompt with these words before the
        // attempt, and the host shows one after it:  another client sent
        // the same words.
        fixture.snapshots = [
            fixture.snapshot(prompts: ["Ship the fix"]),
            fixture.snapshot(prompts: ["Ship the fix", "Run the tests"])
        ]
        await model.reload()

        model.draft = "Run the tests"
        model.send()
        try await fixture.waitForRequests(1)
        fixture.requests[0].events.finish(throwing: URLError(.networkConnectionLost))
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .uncertain)

        await model.checkFailedTurnAgainstThread()

        // The turn is still uncertain:  the words in the host's history
        // are not tied to this attempt, so the host may still be running
        // it and it cannot be sent again from here.
        XCTAssertNotNil(model.failedTurn)
        XCTAssertFalse(model.canRetryFailedTurn)
        XCTAssertFalse(model.sendError?.contains("took this turn") == true)
        // The words are still in the transcript, as the host's copy.
        XCTAssertTrue(model.bubbles.contains { $0.text == "Run the tests" })
        // And nothing was sent a second time.
        model.retryFailedTurn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requests.count, 1)
    }

    @MainActor
    func testAnUncertainFailureKeepsTheHostWordsAndAddsTheGuidance() async throws {
        let fixture = DeliveryFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Reach the host"
        model.send()
        try await fixture.waitForRequests(1)

        // The host answered with a status, and the status says nothing
        // about what the sidecar did with the turn.
        fixture.requests[0].events.finish(throwing: ChatClientError.http(500))
        try await fixture.waitUntil { !model.isSending }

        let failed = try XCTUnwrap(model.failedTurn)
        XCTAssertEqual(failed.delivery, .uncertain)
        // The status the host answered with stays on screen.
        XCTAssertTrue(model.sendError?.contains("500") == true)
        // And the guidance for an uncertain delivery is added to it.
        XCTAssertTrue(model.sendError?.contains("Check the thread") == true)
    }

    func testTheClassifierReadsTheTurnOutcomes() {
        // A refusal the host named:  the turn never ran.
        XCTAssertEqual(
            TurnFailureDelivery.delivery(for: TurnFailureOutcome.refused("The model is unavailable.")),
            .certain
        )
        // The host took the turn and stopped on an error, or the stream
        // ended before it said anything:  the outcome is unknown.
        XCTAssertEqual(
            TurnFailureDelivery.delivery(for: TurnFailureOutcome.endedEarly("max_tokens")),
            .uncertain
        )
        XCTAssertEqual(
            TurnFailureDelivery.delivery(for: TurnFailureOutcome.silent),
            .uncertain
        )
    }
}

/// An error the client does not know, so it comes from the code that
/// built the request rather than from the sidecar.
private struct UnknownFailure: Error {}

/// Drives SessionThreadModel through an injected stream, so the tests
/// never touch a network or a real host.
@MainActor
private final class DeliveryFixture {
    struct Request {
        let client: ChatSessionClient
        let prompt: String
        let events: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    }

    private let drafts = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private(set) var requests: [Request] = []
    /// The history the stub serves, one snapshot per load:  the first
    /// load is the thread as the host had it, and the later ones are
    /// what the host shows after the attempt.
    var snapshots: [SessionsClient.LoadedSession] = []
    private var loads = 0
    lazy var model: SessionThreadModel = {
        let model = SessionThreadModel(
            host: ClutchHost(name: "Fixture", origin: URL(string: "https://fixture.example")!),
            session: AcpSessionInfo(sessionId: "fixture-thread"),
            draftDirectory: drafts
        ) { [weak self] client, prompt in
            let (stream, events) = AsyncThrowingStream<ChatStreamEvent, Error>.makeStream()
            self?.requests.append(Request(client: client, prompt: prompt, events: events))
            return stream
        } loadHistory: { [weak self] _, _, _, _ in
            guard let self else { throw DeliveryFixture.NoHistory() }
            defer { self.loads += 1 }
            guard !self.snapshots.isEmpty else { return DeliveryFixture.emptySnapshot }
            return self.snapshots[min(self.loads, self.snapshots.count - 1)]
        }
        model.phase = .ready
        return model
    }()

    /// A history the stub serves:  one prompt per entry, in order.
    func snapshot(prompts: [String]) -> SessionsClient.LoadedSession {
        SessionsClient.LoadedSession(
            chatId: "fixture-chat",
            remoteSessionId: "fixture-thread",
            cwd: nil,
            history: prompts.map { text in
                AcpHistoryEntry(sessionId: "fixture-thread", kind: "user", text: text)
            }
        )
    }

    static let emptySnapshot = SessionsClient.LoadedSession(
        chatId: "fixture-chat", remoteSessionId: "fixture-thread", cwd: nil, history: []
    )

    struct NoHistory: Error {}

    func waitForRequests(_ count: Int) async throws {
        try await waitUntil { requests.count >= count }
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if !condition() { throw Timeout() }
    }

    func cleanUp() {
        model.stop()
        model.flushDraft()
        for request in requests { request.events.finish() }
        // The fixture's directory only exists once a draft has been
        // written into it, so the removal is guarded:  a directory that
        // is not there is the expected case, not an error.
        if FileManager.default.fileExists(atPath: drafts.path) {
            try? FileManager.default.removeItem(at: drafts)
        }
    }

    private struct Timeout: Error {}
}
