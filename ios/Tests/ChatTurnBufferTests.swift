import XCTest
@testable import Clutch

final class ChatTurnBufferTests: XCTestCase {
    func testKeepsPartialTextAndLatestToolStateWhenStreamEnds() {
        var turn = ChatTurnBuffer()
        turn.append("Already received. ")
        turn.append("Still visible.")
        turn.updateTool(id: "t", name: "Read File", status: "running")
        turn.updateTool(id: "t", name: "", status: "completed")
        let snapshot = turn.finish()
        XCTAssertEqual(snapshot?.text, "Already received. Still visible.")
        XCTAssertEqual(snapshot?.tools, [.init(id: "t", name: "Read File", status: "completed")])
        XCTAssertEqual(turn.text, "")
        XCTAssertTrue(turn.tools.isEmpty)
    }

    func testCancelRacingCompletionCommitsOnlyOnceAndIgnoresLateChunks() {
        var turn = ChatTurnBuffer()
        turn.append("Keep this partial reply")
        XCTAssertNotNil(turn.finish())
        turn.append("late text")
        turn.updateTool(id: "late", name: "Late Tool", status: "running")
        XCTAssertNil(turn.finish())
        XCTAssertEqual(turn.text, "")
        XCTAssertTrue(turn.tools.isEmpty)
    }

    func testNewTurnStartsWithAnIndependentBuffer() {
        var old = ChatTurnBuffer()
        old.append("Previous reply")
        _ = old.finish()
        var current = ChatTurnBuffer()
        current.append("New reply")
        XCTAssertEqual(current.finish()?.text, "New reply")
        XCTAssertNil(old.finish())
    }

    func testSteeringCanRetainEarlierTextWithoutEndingTheTurn() {
        var turn = ChatTurnBuffer()
        turn.append("Before steering")
        XCTAssertEqual(turn.drain().text, "Before steering")
        XCTAssertFalse(turn.finished)
        turn.append("After steering")
        XCTAssertEqual(turn.finish()?.text, "After steering")
    }

    func testUncorrelatedToolsRemainDistinctAndUseSafeFallbackNames() {
        var turn = ChatTurnBuffer()
        turn.updateTool(id: "", name: "Read File", status: "running")
        turn.updateTool(id: "", name: "Read File", status: "completed")
        turn.updateTool(id: "", name: "", status: "running")

        let tools = turn.finish()?.tools ?? []
        XCTAssertEqual(tools.count, 3)
        XCTAssertEqual(Set(tools.map(\.id)).count, 3)
        XCTAssertEqual(tools.map(\.name), ["Read File", "Read File", "Tool Call"])
    }

    func testTenThousandUncorrelatedToolsStayBoundedAndCountOverflow() {
        var turn = ChatTurnBuffer()
        for index in 0..<10_000 {
            turn.updateTool(id: "", name: index.isMultiple(of: 2) ? "Read File" : "", status: "status-\(index)")
        }

        XCTAssertEqual(turn.tools.count, 129)
        XCTAssertEqual(Set(turn.tools.prefix(128).map(\.id)).count, 128)
        XCTAssertEqual(turn.tools.prefix(128).map(\.name).filter { $0 == "Tool Call" }.count, 64)
        XCTAssertEqual(turn.tools.last?.name, "Additional Tool Updates (9872)")
        XCTAssertEqual(turn.tools.last?.status, "status-9999")

        _ = turn.drain()
        turn.updateTool(id: "", name: "After Drain", status: "running")
        XCTAssertEqual(turn.tools.count, 1)
        XCTAssertEqual(turn.tools[0].name, "After Drain")
    }

    func testToolUpdatesCannotMatchRowsFromEarlierTurns() {
        let priorTurn = [
            AcpHistoryEntry(sessionId: "s", kind: "tool_call", text: "Earlier call", toolCallId: "reused"),
            AcpHistoryEntry(sessionId: "s", kind: "agent_message_chunk", text: "Earlier reply"),
            AcpHistoryEntry(sessionId: "s", kind: "tool_call", text: "Current call", toolCallId: "current"),
        ]

        XCTAssertNil(ChatTurnBuffer.latestToolIndex(in: priorTurn, matching: "reused", from: 2))
        XCTAssertEqual(ChatTurnBuffer.latestToolIndex(in: priorTurn, matching: "current", from: 2), 2)
        XCTAssertNil(ChatTurnBuffer.latestToolIndex(in: priorTurn, matching: "other", from: 1))
        XCTAssertNil(ChatTurnBuffer.latestToolIndex(in: priorTurn, matching: "reused", from: priorTurn.count + 1))
    }

    @MainActor
    func testQueuedTurnsKeepTheirOwnRoutingAndImagesInOrder() async throws {
        let fixture = ThreadQueueFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Start the turn"
        model.send()
        try await fixture.waitForRequests(1)

        let image = ChatAttachment(mimeType: "image/png", data: "aW1hZ2U=", name: "diagram.png")
        model.draft = "First queued draft"
        model.modelId = "model-a"
        model.effort = "low"
        model.attachments = [image]
        model.queueDraft()
        XCTAssertTrue(model.draft.isEmpty)
        XCTAssertTrue(model.attachments.isEmpty)

        model.draft = "Second queued draft"
        model.modelId = "model-b"
        model.effort = "high"
        model.queueDraft()
        model.draft = "Keep editing this draft"

        fixture.requests[0].complete()
        try await fixture.waitForRequests(2)
        XCTAssertEqual(fixture.requests[1].prompt, "First queued draft")
        XCTAssertEqual(fixture.requests[1].client.model, "model-a")
        XCTAssertEqual(fixture.requests[1].client.effort, "low")
        XCTAssertEqual(fixture.requests[1].client.images, [image])
        XCTAssertEqual(model.queuedTurns.count, 2)

        fixture.requests[1].complete()
        try await fixture.waitForRequests(3)
        XCTAssertEqual(fixture.requests[2].prompt, "Second queued draft")
        XCTAssertEqual(fixture.requests[2].client.model, "model-b")
        XCTAssertEqual(fixture.requests[2].client.effort, "high")
        XCTAssertTrue(fixture.requests[2].client.images.isEmpty)
        fixture.requests[2].complete()
        try await fixture.waitUntil { !model.isSending }
        XCTAssertTrue(model.queuedTurns.isEmpty)
        XCTAssertEqual(model.draft, "Keep editing this draft")
    }

    @MainActor
    func testStoppedQueueRequiresExplicitSendAndKeepsAPreflightRejection() async throws {
        let fixture = ThreadQueueFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Start the turn"
        model.send()
        try await fixture.waitForRequests(1)
        let image = ChatAttachment(mimeType: "image/png", data: "aW1hZ2U=", name: "diagram.png")
        let oversized = ChatAttachment(mimeType: "image/png", data: String(repeating: "A", count: 1_000_000), name: "large.png")
        model.draft = "Shrink this image"
        model.attachments = [oversized]
        model.queueDraft()
        XCTAssertTrue(model.queuedTurns.isEmpty)
        XCTAssertEqual(model.draft, "Shrink this image")
        XCTAssertEqual(model.attachments, [oversized])

        model.draft = "Queued with an image"
        model.modelId = "model-a"
        model.effort = "low"
        model.attachments = [image]
        model.queueDraft()
        model.stop()
        XCTAssertTrue(model.queuePaused)

        model.draft = "Independent new turn"
        model.send()
        try await fixture.waitForRequests(2)
        fixture.requests[1].complete()
        try await fixture.waitUntil { !model.isSending }
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertTrue(model.queuePaused)

        model.sendNextQueuedTurn()
        try await fixture.waitForRequests(3)
        fixture.requests[2].events.finish(throwing: ChatClientError.http(409))
        try await fixture.waitUntil { !model.isSending }

        // A queued turn the host refuses outright leaves the queue.  Its
        // words land in the transcript as a failed turn, so they live in
        // one place only and the retry can offer them back.
        XCTAssertTrue(model.queuedTurns.isEmpty)
        XCTAssertFalse(model.queuePaused)
        XCTAssertTrue(model.bubbles.contains { $0.text == "Queued with an image" })
        XCTAssertEqual(model.failedTurn?.text, "Queued with an image")
        XCTAssertEqual(model.failedTurn?.modelId, "model-a")
        XCTAssertEqual(model.failedTurn?.effort, "low")
        XCTAssertEqual(model.failedTurn?.images, [image])
        // A refusal the host states outright is not an unconfirmed
        // submission, so the owner is not sent to check the thread.
        XCTAssertTrue(model.sendError?.contains("409") == true)
        XCTAssertFalse(model.sendError?.contains("Check the thread") == true)
    }

    @MainActor
    func testAQueuedTurnThatEndsEarlyWarnsAboutTheThreadAndKeepsItsWords() async throws {
        let fixture = ThreadQueueFixture()
        let model = fixture.model
        defer { fixture.cleanUp() }
        model.draft = "Start the turn"
        model.send()
        try await fixture.waitForRequests(1)

        model.draft = "Queued behind the turn"
        model.modelId = "model-b"
        model.effort = "high"
        model.queueDraft()
        XCTAssertEqual(model.queuedTurns.count, 1)

        model.draft = "Keep this newer draft"
        let newerImage = ChatAttachment(mimeType: "image/png", data: "bmV3ZXI=", name: "newer.png")
        model.attachments = [newerImage]

        model.stop()
        XCTAssertTrue(model.queuePaused)

        model.sendNextQueuedTurn()
        try await fixture.waitForRequests(2)
        fixture.requests[1].events.yield(.started(sessionId: "fixture-chat", engine: "mcode"))
        fixture.requests[1].events.yield(.failed("The requested model is unavailable."))
        fixture.requests[1].events.finish()
        try await fixture.waitUntil { !model.isSending }

        // The queued turn ended early, so its words are in the transcript
        // with a retry, and the sidecar may never have taken it.
        XCTAssertTrue(model.queuedTurns.isEmpty)
        XCTAssertFalse(model.queuePaused)
        XCTAssertTrue(model.bubbles.contains { $0.text == "Queued behind the turn" })
        XCTAssertEqual(model.failedTurn?.text, "Queued behind the turn")
        XCTAssertEqual(model.failedTurn?.modelId, "model-b")
        XCTAssertEqual(model.failedTurn?.effort, "high")
        XCTAssertTrue(model.sendError?.contains("Check the thread") == true)
        // The composer keeps the newer words the owner was working on.
        XCTAssertEqual(model.draft, "Keep this newer draft")
        XCTAssertEqual(model.attachments, [newerImage])
    }
}

@MainActor
private final class ThreadQueueFixture {
    struct Request {
        let client: ChatSessionClient
        let prompt: String
        let events: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation

        func complete() {
            events.yield(.started(sessionId: "fixture-chat", engine: "mcode"))
            events.yield(.done(stopReason: "end_turn", sessionId: "fixture-chat", remoteSessionId: "fixture-thread"))
            events.finish()
        }
    }

    private let drafts = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private(set) var requests: [Request] = []
    lazy var model: SessionThreadModel = {
        let model = SessionThreadModel(
            host: ClutchHost(name: "Fixture", origin: URL(string: "https://fixture.example")!),
            session: AcpSessionInfo(sessionId: "fixture-thread"),
            draftDirectory: drafts
        ) { [weak self] client, prompt in
            let (stream, events) = AsyncThrowingStream<ChatStreamEvent, Error>.makeStream()
            self?.requests.append(Request(client: client, prompt: prompt, events: events))
            return stream
        }
        model.phase = .ready
        return model
    }()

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
        // written into it, so the removal is guarded: a directory that
        // is not there is the expected case, not an error.
        if FileManager.default.fileExists(atPath: drafts.path) {
            try? FileManager.default.removeItem(at: drafts)
        }
    }

    private struct Timeout: Error {}
}
