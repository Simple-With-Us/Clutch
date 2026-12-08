import XCTest
import UIKit
@testable import Clutch

/// The tool call tree.
///
/// A tool that runs other tools is the parent of them, and the clients show
/// the children hanging under it, the way the web canvas shows them.  These
/// tests pin the two halves of that: the relation the sidecar sends, and the
/// depth the client works out from it.
final class ToolCallTreeTests: XCTestCase {
    func testDecodesAToolCallWithItsParentAndInput() throws {
        let payload = """
        {"id":"call-2","name":"Read","status":"running",
         "parentId":"call-1","input":"{\\"path\\":\\"README.md\\"}"}
        """
        let event = ChatSessionClient.decode(event: "tool", payload: payload)
        guard case .tool(let call) = event else {
            return XCTFail("expected a tool event, got \(String(describing: event))")
        }
        XCTAssertEqual(call.id, "call-2")
        XCTAssertEqual(call.name, "Read")
        XCTAssertEqual(call.status, "running")
        XCTAssertEqual(call.parentId, "call-1")
        XCTAssertEqual(call.input, "{\"path\":\"README.md\"}")
    }

    func testDecodesAToolCallThatHasNoParent() throws {
        let payload = """
        {"id":"call-1","name":"Bash","status":"completed"}
        """
        let event = ChatSessionClient.decode(event: "tool", payload: payload)
        guard case .tool(let call) = event else {
            return XCTFail("expected a tool event, got \(String(describing: event))")
        }
        XCTAssertNil(call.parentId)
        XCTAssertNil(call.input)
    }

    func testACallWithNoParentSitsAtTheTop() {
        let parents = ["call-2": "call-1"]
        XCTAssertEqual(ToolCallDepth.depth(of: "call-1", parents: parents), 0)
        XCTAssertEqual(ToolCallDepth.depth(of: "call-2", parents: parents), 1)
    }

    func testACallUnderACallUnderACallSitsTwoDeep() {
        let parents = ["call-2": "call-1", "call-3": "call-2"]
        XCTAssertEqual(ToolCallDepth.depth(of: "call-3", parents: parents), 2)
    }

    func testACallWhoseParentWasNeverSeenStillShows() {
        // The parent is missing, so the call sits one down rather than
        // disappearing from the thread.
        XCTAssertEqual(ToolCallDepth.depth(of: "call-9", parents: ["call-9": "call-8"]), 1)
    }

    func testALoopInTheCallsDoesNotSpinForever() {
        let parents = ["call-1": "call-2", "call-2": "call-1"]
        let depth = ToolCallDepth.depth(of: "call-1", parents: parents)
        XCTAssertLessThanOrEqual(depth, ToolCallDepth.maximum)
    }

    func testACallWithNoIdSitsAtTheTop() {
        XCTAssertEqual(ToolCallDepth.depth(of: nil, parents: [:]), 0)
        XCTAssertEqual(ToolCallDepth.depth(of: "", parents: [:]), 0)
    }

    func testTheTurnBufferKeepsTheRelationAndTheInput() {
        var buffer = ChatTurnBuffer()
        buffer.updateTool(id: "call-2", name: "Read", status: "running", parentId: "call-1", input: "{}")
        XCTAssertEqual(buffer.tools.count, 1)
        XCTAssertEqual(buffer.tools[0].parentId, "call-1")
        XCTAssertEqual(buffer.tools[0].input, "{}")
    }

    func testTheTurnBufferKeepsTheRelationWhenTheCallIsUpdated() {
        var buffer = ChatTurnBuffer()
        buffer.updateTool(id: "call-2", name: "Read", status: "running", parentId: "call-1")
        buffer.updateTool(id: "call-2", name: "Read", status: "completed")
        XCTAssertEqual(buffer.tools.count, 1)
        XCTAssertEqual(buffer.tools[0].status, "completed")
        XCTAssertEqual(buffer.tools[0].parentId, "call-1")
    }

    @MainActor
    func testAReloadedThreadKeepsTheTree() {
        // A reloaded thread is built from the history, not from the live
        // events, so the relation and the input have to travel with the
        // history too.  Without them the cards come back flat.
        let history = [
            AcpHistoryEntry(sessionId: "s", kind: "tool_call", text: "Bash", toolCallId: "call-1", toolStatus: "completed"),
            AcpHistoryEntry(
                sessionId: "s",
                kind: "tool_call",
                text: "Read",
                toolCallId: "call-2",
                toolStatus: "completed",
                parentToolCallId: "call-1",
                toolInput: "{\"path\":\"README.md\"}"
            )
        ]
        let bubbles = SessionThreadModel.bubbles(from: history)
        XCTAssertEqual(bubbles.count, 2)
        XCTAssertEqual(bubbles[1].toolCallId, "call-2")
        XCTAssertEqual(bubbles[1].toolParentId, "call-1")
        XCTAssertEqual(bubbles[1].toolInput, "{\"path\":\"README.md\"}")

        var parents: [String: String] = [:]
        for bubble in bubbles {
            guard let id = bubble.toolCallId, let parent = bubble.toolParentId else { continue }
            parents[id] = parent
        }
        XCTAssertEqual(ToolCallDepth.depth(of: bubbles[1].toolCallId, parents: parents), 1)
    }

    @MainActor
    func testALongThreadDerivesEveryBubbleOnceInOrder() {
        // Two thousand entries is ten times the load cap the thread view
        // shows, so derivation cost or identity drift at this size would
        // already have shown up inside the cap.  The check is the shape:
        // every entry lands exactly once, in history order, with the
        // identity the metrics reconciliation keys on.
        var history: [AcpHistoryEntry] = []
        for index in 0..<1000 {
            history.append(AcpHistoryEntry(sessionId: "s", kind: "user_message_chunk", text: "Prompt \(index)"))
            history.append(AcpHistoryEntry(sessionId: "s", kind: "tool_call", text: "Bash", toolCallId: "call-\(index)", toolStatus: "completed"))
        }
        let bubbles = SessionThreadModel.bubbles(from: history)
        XCTAssertEqual(bubbles.count, 2000)
        XCTAssertEqual(Set(bubbles.map(\.id)).count, 2000)
        XCTAssertEqual(bubbles.first?.text, "Prompt 0")
        XCTAssertEqual(bubbles.last?.toolCallId, "call-999")
        XCTAssertEqual(bubbles[1000].text, "Prompt 500")
    }
}

/// Where a tool call's status word lands in the status vocabulary.
///
/// Pending and cancelled calls are parked, not running: they draw the
/// neutral mark and the honest label, never a live spinner.
final class ToolStatusMappingTests: XCTestCase {
    func testKnownStatusesMapToTheirVocabulary() {
        XCTAssertEqual(ClutchStatus(toolStatus: "completed"), .success)
        XCTAssertEqual(ClutchStatus(toolStatus: "failed"), .danger)
        XCTAssertEqual(ClutchStatus(toolStatus: "running"), .running)
        XCTAssertEqual(ClutchStatus(toolStatus: "pending"), .idle)
        XCTAssertEqual(ClutchStatus(toolStatus: "cancelled"), .idle)
        XCTAssertEqual(ClutchStatus(toolStatus: "canceled"), .idle)
    }

    func testLabelsMatchTheVocabulary() {
        XCTAssertEqual(ClutchStatus.success.toolStatusLabel, "Done")
        XCTAssertEqual(ClutchStatus.danger.toolStatusLabel, "Failed")
        XCTAssertEqual(ClutchStatus.running.toolStatusLabel, "Running")
        XCTAssertEqual(ClutchStatus.idle.toolStatusLabel, "Pending")
    }

    func testACancelledCallReadsCancelledNotPending() {
        // A withdrawn call keeps the neutral idle mark but reads its own
        // word, so the label rule lives in the vocabulary where it is
        // testable rather than in the card.
        XCTAssertEqual(ClutchStatus(toolStatus: "cancelled").symbol, ClutchStatus.idle.symbol)
        XCTAssertEqual(ClutchStatus.toolStatusLabel(forStatus: "cancelled"), "Cancelled")
        XCTAssertEqual(ClutchStatus.toolStatusLabel(forStatus: "canceled"), "Cancelled")
        XCTAssertEqual(ClutchStatus.toolStatusLabel(forStatus: "pending"), "Pending")
        XCTAssertEqual(ClutchStatus.toolStatusLabel(forStatus: "running"), "Running")
        XCTAssertEqual(ClutchStatus.toolStatusLabel(forStatus: "completed"), "Done")
    }

    func testAnUnknownStatusWordStaysRunning() {
        XCTAssertEqual(ClutchStatus(toolStatus: "something-new"), .running)
    }

    func testEveryStatusCarriesItsOwnMarkAndWord() {
        // I5: a status is never colour alone.  Every entry in the vocabulary
        // carries its own mark and its own word as well as its colour, so
        // the card still reads on a grayscale screen and VoiceOver still
        // says the word out loud.
        let statuses: [ClutchStatus] = [.success, .warning, .danger, .running, .idle]
        for status in statuses {
            XCTAssertFalse(status.symbol.isEmpty, "\(status) carries no symbol")
            XCTAssertFalse(status.label.isEmpty, "\(status) carries no label")
            XCTAssertFalse(status.toolStatusLabel.isEmpty, "\(status) carries no tool label")
            // A mark the system does not have draws nothing, which would
            // leave the colour as the only thing left to read.
            XCTAssertNotNil(
                UIImage(systemName: status.symbol),
                "\(status) asks for \(status.symbol), which is not a system symbol"
            )
        }
        // Two statuses that shared a mark would read as one in grayscale.
        XCTAssertEqual(Set(statuses.map(\.symbol)).count, statuses.count)
        XCTAssertEqual(Set(statuses.map(\.label)).count, statuses.count)
    }
}


final class TurnMetricsWireTests: XCTestCase {
    func testDecodesOptionalTurnMetricsWithoutInventingUsageOrRate() throws {
        let event = ChatSessionClient.decode(
            event: "turn_metrics",
            payload: #"{"elapsedMs":1500,"setupMs":220,"firstVisibleTextMs":310,"toolCount":2,"approvalCount":1,"usageProvenance":"unavailable"}"#
        )
        guard case .turnMetrics(let metrics) = event else {
            return XCTFail("Expected turn metrics")
        }
        XCTAssertEqual(metrics.elapsedMs, 1500)
        XCTAssertEqual(metrics.setupMs, 220)
        XCTAssertEqual(metrics.firstVisibleTextMs, 310)
        XCTAssertEqual(metrics.toolCount, 2)
        XCTAssertEqual(metrics.approvalCount, 1)
        XCTAssertNil(metrics.inputTokens)
        XCTAssertNil(metrics.outputTokensPerSecond)
        XCTAssertNil(metrics.approvalWaitMs)
    }
}

@MainActor
final class TurnMetricsReloadTests: XCTestCase {
    func testRemapsLiveReportToReloadedPromptAcrossReplyChunks() throws {
        let report = try makeReport()
        let live = [
            ThreadBubbleItem(id: "live-prompt", role: .user, text: "Review this file."),
            ThreadBubbleItem(id: "live-reply", role: .assistant, text: "No issues found.")
        ]
        let replay = SessionThreadModel.bubbles(from: [
            AcpHistoryEntry(sessionId: "s", kind: "user_message_chunk", text: "Review this file."),
            AcpHistoryEntry(sessionId: "s", kind: "agent_message_chunk", text: "No issues "),
            AcpHistoryEntry(sessionId: "s", kind: "agent_message_chunk", text: "found.")
        ])

        let reports = SessionThreadModel.metricsAfterReload(
            ["live-prompt": report], previous: live, replay: replay, historyMayBeTruncated: false
        )
        XCTAssertEqual(reports, [replay[0].id: report])
        XCTAssertEqual(
            SessionThreadModel.metricsAfterReload(
                reports, previous: replay, replay: replay, historyMayBeTruncated: false
            ),
            reports
        )
    }

    func testDoesNotRemapByTextWhenEitherTranscriptRepeatsThePrompt() throws {
        let report = try makeReport()
        let live = [
            ThreadBubbleItem(id: "live-prompt", role: .user, text: "Review this file."),
            ThreadBubbleItem(id: "live-reply", role: .assistant, text: "No issues found.")
        ]
        let retry = ThreadBubbleItem(id: "interrupted-prompt", role: .user, text: "Review this file.")
        let replay = SessionThreadModel.bubbles(from: [
            AcpHistoryEntry(sessionId: "s", kind: "user_message_chunk", text: "Review this file."),
            AcpHistoryEntry(sessionId: "s", kind: "agent_message_chunk", text: "No issues found.")
        ])

        XCTAssertTrue(SessionThreadModel.metricsAfterReload(
            ["live-prompt": report], previous: live + [retry], replay: replay, historyMayBeTruncated: false
        ).isEmpty)
        XCTAssertTrue(SessionThreadModel.metricsAfterReload(
            ["live-prompt": report], previous: live, replay: replay + [retry], historyMayBeTruncated: false
        ).isEmpty)
        XCTAssertTrue(SessionThreadModel.metricsAfterReload(
            ["live-prompt": report], previous: live, replay: replay, historyMayBeTruncated: true
        ).isEmpty)
    }

    func testStableToolIDIdentifiesTheCorrectPromptInTruncatedHistory() throws {
        let report = try makeReport()
        let live = [
            ThreadBubbleItem(id: "live-prompt", role: .user, text: "Run the tests."),
            ThreadBubbleItem(id: "live-tool", role: .tool, text: "Bash", toolCallId: "call-2")
        ]
        let replay = SessionThreadModel.bubbles(from: [
            AcpHistoryEntry(sessionId: "s", kind: "user_message_chunk", text: "Run the tests."),
            AcpHistoryEntry(sessionId: "s", kind: "tool_call", text: "Bash", toolCallId: "call-1"),
            AcpHistoryEntry(sessionId: "s", kind: "user_message_chunk", text: "Run the tests."),
            AcpHistoryEntry(sessionId: "s", kind: "tool_call", text: "Bash", toolCallId: "call-2")
        ])

        XCTAssertEqual(
            SessionThreadModel.metricsAfterReload(
                ["live-prompt": report], previous: live, replay: replay, historyMayBeTruncated: true
            ),
            [replay[2].id: report]
        )
    }

    private func makeReport() throws -> AcpTurnMetrics {
        let payload = #"{"elapsedMs":1500,"toolCount":0,"approvalCount":0,"usageProvenance":"unavailable"}"#
        return try JSONDecoder().decode(AcpTurnMetrics.self, from: Data(payload.utf8))
    }
}
