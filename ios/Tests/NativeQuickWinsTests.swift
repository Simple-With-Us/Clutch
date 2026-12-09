import XCTest
@testable import Clutch

/// The first native quick-wins batch (C-155): bounded streams, honest
/// telemetry environments, and widget freshness.
final class NativeQuickWinsTests: XCTestCase {
    func testAStreamInboxIsBoundedAndCountsWhatItDropped() {
        let stream = DshHostStream(id: "s", endpoint: "session/follow")
        let appended = DshHostStream.maxInboxItems + 25
        for index in 0..<appended {
            stream.append(.number(Double(index)))
        }
        // Eviction drops to half the cap in one shift at the first frame
        // over it, so the accounting is dropped plus held equals sent.
        let half = DshHostStream.maxInboxItems / 2
        XCTAssertEqual(stream.items.count, half + 24)
        XCTAssertEqual(stream.droppedCount, appended - stream.items.count)
        XCTAssertLessThanOrEqual(stream.items.count, DshHostStream.maxInboxItems)
        // The oldest frames went first; the newest are still there.
        XCTAssertEqual(stream.items.first, .number(Double(stream.droppedCount)))
        XCTAssertEqual(stream.items.last, .number(Double(appended - 1)))
        // A reader that keeps up loses nothing more.
        XCTAssertEqual(stream.take().count, half + 24)
        XCTAssertTrue(stream.items.isEmpty)
    }

    func testApprovalSnapshotSpeaksItsCountsAndFreshness() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let fresh = ClutchApprovalSnapshot(waitingCount: 2, runningCount: 1, updatedAt: now)
        XCTAssertFalse(fresh.isStale(now: now))
        XCTAssertEqual(fresh.accessibilitySummary(now: now), "2 approvals waiting, 1 running")

        let quiet = ClutchApprovalSnapshot(waitingCount: 0, runningCount: 0, updatedAt: now)
        XCTAssertEqual(quiet.accessibilitySummary(now: now), "No approvals waiting")

        // Past the timeline backstop the count stops presenting as fact.
        let later = now.addingTimeInterval(ClutchApprovalSnapshot.staleAfter + 1)
        XCTAssertTrue(fresh.isStale(now: later))
        XCTAssertTrue(fresh.accessibilitySummary(now: later).hasSuffix("may be out of date"))
        XCTAssertTrue(ClutchApprovalSnapshot.empty.isStale(now: now))
    }

    func testScrollKeyTracksTailGrowthNotJustCount() {
        let tail = ThreadBubbleItem(id: "reply-1", role: .assistant, text: "Hello")
        let before = SessionThreadModel.scrollKey(bubbles: [tail], thoughtLine: nil)
        // The streaming tail rewrites in place: same id, same count, more
        // words.  The key must still move, or follow-latest stalls.
        var grown = tail
        grown.text = "Hello, world"
        let after = SessionThreadModel.scrollKey(bubbles: [grown], thoughtLine: nil)
        XCTAssertNotEqual(before, after)
        // A new bubble and a thought change each move it too, and an
        // unchanged transcript does not.
        XCTAssertNotEqual(after, SessionThreadModel.scrollKey(bubbles: [grown, tail], thoughtLine: nil))
        XCTAssertNotEqual(after, SessionThreadModel.scrollKey(bubbles: [grown], thoughtLine: "thinking"))
        XCTAssertEqual(after, SessionThreadModel.scrollKey(bubbles: [grown], thoughtLine: nil))
    }

    #if os(iOS)
    func testMetricKitSummaryCountsOnlyAndSkipsEmptyPayloads() {
        XCTAssertNil(MetricKitForwarder.summary(hangs: 0, diskWrites: 0, cpu: 0))
        XCTAssertEqual(
            MetricKitForwarder.summary(hangs: 2, diskWrites: 0, cpu: 3),
            "[metrickit-diagnostics] hangs=2 diskWrites=0 cpu=3"
        )
    }
    #endif

    /// C3: a refused tap says so.  A send on a thread that is not open and
    /// an answer for a permission that is gone used to vanish without a
    /// word, so the owner could not tell whether the tap had landed.
    @MainActor
    func testARefusedSendSaysSoInsteadOfVanishing() throws {
        let drafts = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = SessionThreadModel(
            host: ClutchHost(name: "Fixture", origin: URL(string: "https://fixture.example")!),
            session: AcpSessionInfo(sessionId: "fixture-thread"),
            draftDirectory: drafts
        )
        defer {
            model.flushDraft()
            try? FileManager.default.removeItem(at: drafts)
        }
        // The thread did not open, so the send has nowhere to go.
        model.phase = .failed("The host did not answer.")
        model.draft = "A message with nowhere to go"
        model.send()
        let error = try XCTUnwrap(model.sendError)
        XCTAssertTrue(error.contains("not sent"), error)
        // The words stay in the composer: a refused send loses nothing.
        XCTAssertEqual(model.draft, "A message with nowhere to go")
    }

    @MainActor
    func testARefusedPermissionAnswerSaysSoInsteadOfVanishing() throws {
        let drafts = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = SessionThreadModel(
            host: ClutchHost(name: "Fixture", origin: URL(string: "https://fixture.example")!),
            session: AcpSessionInfo(sessionId: "fixture-thread"),
            draftDirectory: drafts
        )
        defer {
            model.flushDraft()
            try? FileManager.default.removeItem(at: drafts)
        }
        model.phase = .ready
        // Nothing is waiting any more, so the answer has nowhere to go.
        model.answerPermission(AcpPermissionAnswer(requestId: "perm-1", optionId: "allow-once"))
        var error = try XCTUnwrap(model.sendError)
        XCTAssertTrue(error.contains("no longer waiting"), error)

        // A request on screen with no live turn yet is refused the same way:
        // the answer rides on the turn, and there is no turn to ride on.
        model.sendError = nil
        model.pendingPermissions.arrive(AcpPermissionRequest(
            requestId: "perm-1",
            title: "Run a command",
            toolName: "bash",
            options: [AcpPermissionOption(optionId: "allow-once", kind: "allow_once", name: "Allow once")]
        ))
        model.answerPermission(AcpPermissionAnswer(requestId: "perm-1", optionId: "allow-once"))
        error = try XCTUnwrap(model.sendError)
        XCTAssertTrue(error.contains("has not started"), error)
    }

    func testSentryEnvironmentSplitsBuildStreams() {
        XCTAssertEqual(
            SentryTelemetry.environmentName(isDebug: true, receiptLastPathComponent: "receipt"),
            "development"
        )
        XCTAssertEqual(
            SentryTelemetry.environmentName(isDebug: false, receiptLastPathComponent: "sandboxReceipt"),
            "testflight"
        )
        XCTAssertEqual(
            SentryTelemetry.environmentName(isDebug: false, receiptLastPathComponent: "receipt"),
            "production"
        )
        XCTAssertEqual(
            SentryTelemetry.environmentName(isDebug: false, receiptLastPathComponent: nil),
            "production"
        )
    }
}

/// The role a message bubble says out loud.
///
/// I4: a message read on its own says nothing about who sent it, so the
/// spoken half of a bubble names the role before the words.
final class BubbleRoleLabelTests: XCTestCase {
    func testEveryRoleSpeaksItsOwnWords() {
        let spoken = [MessageRole.user, .assistant, .system, .tool].map(\.spokenLabel)
        XCTAssertEqual(Set(spoken).count, 4)
        for label in spoken {
            XCTAssertFalse(label.isEmpty)
        }
    }

    func testTheRoleComesBeforeTheWords() {
        XCTAssertEqual(MessageRole.user.spokenSummary(of: "Ship it"), "Message from you, Ship it")
        XCTAssertEqual(MessageRole.assistant.spokenSummary(of: "Shipped"), "Message from the agent, Shipped")
    }

    func testTheOwnersMessageAndTheAgentsAnswerDoNotSayTheSameThing() {
        XCTAssertNotEqual(MessageRole.user.spokenLabel, MessageRole.assistant.spokenLabel)
    }

    func testThePhoneBubbleMapsItsRolesOntoTheSharedVocabulary() {
        XCTAssertEqual(ThreadBubbleItem.Role.user.messageRole, .user)
        XCTAssertEqual(ThreadBubbleItem.Role.assistant.messageRole, .assistant)
        XCTAssertEqual(ThreadBubbleItem.Role.tool.messageRole, .tool)
    }

    func testTheMacRowKnowsWhoIsSpeaking() {
        let mine = MacTranscriptModel.Row(id: "m1", kind: .message, text: "Ship it", fromAgent: false)
        let theirs = MacTranscriptModel.Row(id: "m2", kind: .message, text: "Shipped", fromAgent: true)
        XCTAssertEqual(mine.messageRole, .user)
        XCTAssertEqual(theirs.messageRole, .assistant)
    }

    func testTheSpokenWordsAreTheWordsOnTheScreen() {
        // The agent's answer is drawn as markdown, so the words read out
        // are the words on the screen, not the markup around them.
        XCTAssertEqual(ClutchMarkdownText.spokenText(for: "**Bold** and `code`"), "Bold and code")
        XCTAssertEqual(ClutchMarkdownText.spokenText(for: "Run:\n```sh\nls\n```"), "Run:\nls")
    }
}
