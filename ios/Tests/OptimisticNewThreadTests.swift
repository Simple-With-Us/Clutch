import XCTest
@testable import Clutch

/// The optimistic new thread:  the thread exists as soon as the sidecar
/// says so, the sheet goes while the first turn runs, and a message typed
/// during that turn goes out as soon as it ends.
@MainActor
final class OptimisticNewThreadTests: XCTestCase {
    private let host = ClutchHost(name: "Test", origin: URL(string: "https://example.test")!)

    // MARK: - The running thread in the scene

    func testARunningThreadSurvivesTheSceneValue() {
        let hostId = UUID()
        let value = HomeSelection.sceneValue(hostId: hostId, selection: .live("chat-1", engine: "mcode"))
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: value, hostId: hostId),
            .live("chat-1", engine: "mcode")
        )
    }

    func testARunningThreadIsNotAThread() {
        // The running thread is named by its chat, so the two selections
        // must not read as the same thing.
        let hostId = UUID()
        let live = HomeSelection.sceneValue(hostId: hostId, selection: .live("chat-1", engine: "mcode"))
        let thread = HomeSelection.sceneValue(hostId: hostId, selection: .thread("chat-1", engine: "mcode"))
        XCTAssertNotEqual(live, thread)
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: live, hostId: hostId),
            .live("chat-1", engine: "mcode")
        )
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: thread, hostId: hostId),
            .thread("chat-1", engine: "mcode")
        )
    }

    func testARunningThreadOfAnotherHostIsNotOpened() {
        // The chat ids belong to the host that issued them, so one carried
        // over to another host is a different conversation.
        let hostId = UUID()
        let value = HomeSelection.sceneValue(hostId: hostId, selection: .live("chat-1", engine: "mcode"))
        XCTAssertEqual(HomeSelection.selection(sceneValue: value, hostId: UUID()), .none)
    }

    // MARK: - The handover

    func testTheThreadExistsAsSoonAsTheSidecarSaysSo() async {
        let model = NewThreadModel(host: host, engine: "mcode", streamTurn: { _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(.started(sessionId: "chat-1", engine: "mcode"))
                continuation.finish()
            }
        })
        let started = expectation(description: "the sidecar acknowledged the turn")
        var chatId: String?
        model.onStarted = { id in
            chatId = id
            started.fulfill()
        }
        model.draft = "hello"
        model.send()
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(chatId, "chat-1")
        // The thread was handed over, so the sheet's teardown must leave the
        // running turn alone.
        XCTAssertTrue(model.handedOff)
        XCTAssertEqual(model.chatId, "chat-1")
    }

    func testARefusedTurnGivesTheWordsBack() async {
        let model = NewThreadModel(host: host, engine: "mcode", streamTurn: { _, _ in
            AsyncThrowingStream { continuation in
                continuation.finish(throwing: URLError(.notConnectedToInternet))
            }
        })
        model.draft = "keep this"
        model.send()
        await waitFor { model.errorText != nil }
        // A refused thread must not eat the message it refused.
        XCTAssertEqual(model.draft, "keep this")
        XCTAssertTrue(model.turns.isEmpty)
    }

    func testATurnThatNeverReportsASessionIDKeepsItsWordsAndSaysSo() async {
        // The sidecar starts the thread and then ends the turn without
        // minting a session id, so there is no thread to adopt.  The words
        // must still be on screen and the owner must be told why.
        let model = NewThreadModel(host: host, engine: "mcode", streamTurn: { _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(.started(sessionId: "chat-1", engine: "mcode"))
                continuation.finish()
            }
        })
        model.draft = "keep this"
        model.send()
        await waitFor { model.errorText != nil }
        XCTAssertTrue(model.errorText?.contains("session ID") == true)
        // The prompt is still on the live transcript, not lost with the
        // thread that was never created.
        XCTAssertEqual(model.turns.first?.prompt, "keep this")
        XCTAssertNil(model.remoteSessionId)
    }

    func testAMessageTypedWhileTheTurnRunsGoesOutAfterIt() async {
        let gate = Gate()
        var prompts: [String] = []
        let model = NewThreadModel(host: host, engine: "mcode", streamTurn: { _, prompt in
            prompts.append(prompt)
            return AsyncThrowingStream { continuation in
                gate.continuation = continuation
            }
        })
        model.draft = "first"
        model.send()
        await waitFor { gate.continuation != nil }
        gate.continuation?.yield(.started(sessionId: "chat-1", engine: "mcode"))
        await waitFor { model.chatId == "chat-1" }
        // The owner types while the turn is still running.
        model.queue("second")
        gate.continuation?.finish()
        await waitFor { prompts.count == 2 }
        XCTAssertEqual(prompts, ["first", "second"])
        XCTAssertNil(model.queuedPrompt)
    }

    /// A stream the test holds open, so a turn can be held where the test
    /// wants it.
    final class Gate {
        var continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation?
    }

    /// Waits for the model to settle, so a test can look at what a turn
    /// left behind.
    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
