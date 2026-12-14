import XCTest
@testable import Clutch

final class AcpSessionTests: XCTestCase {
    func testMuseLaunchPreferencesDefaultOnAndStayScopedToTheirHost() throws {
        XCTAssertEqual(MuseLaunchOptions.defaults, MuseLaunchOptions(yolo: true, contributorMode: true))

        let firstHost = MuseLaunchPreferences.setting(
            MuseLaunchOptions(yolo: false, contributorMode: true),
            hostKey: "host-a",
            preferencesJSON: nil
        )
        XCTAssertEqual(
            MuseLaunchPreferences.options(hostKey: "host-a", preferencesJSON: firstHost),
            MuseLaunchOptions(yolo: false, contributorMode: true)
        )
        XCTAssertEqual(MuseLaunchPreferences.options(hostKey: "host-b", preferencesJSON: firstHost), .defaults)

        let bothHosts = MuseLaunchPreferences.setting(
            MuseLaunchOptions(yolo: false, contributorMode: false),
            hostKey: "host-b",
            preferencesJSON: firstHost
        )
        XCTAssertEqual(
            MuseLaunchPreferences.options(hostKey: "host-a", preferencesJSON: bothHosts),
            MuseLaunchOptions(yolo: false, contributorMode: true)
        )
        XCTAssertEqual(
            MuseLaunchPreferences.options(hostKey: "host-b", preferencesJSON: bothHosts),
            MuseLaunchOptions(yolo: false, contributorMode: false)
        )
    }

    func testMuseOptionsAreSentOnlyForMuseRequests() throws {
        let host = ClutchHost(name: "Test Host", origin: try XCTUnwrap(URL(string: "https://example.test")))
        let options = MuseLaunchOptions(yolo: true, contributorMode: false)
        let museClient = ChatSessionClient(
            host: host,
            model: "",
            relayReceiverUid: "",
            engine: "muse",
            museOptions: options
        )
        let museBody = museClient.requestPayload(prompt: "hello")
        let museOptions = try XCTUnwrap(museBody["museOptions"] as? [String: Bool])
        XCTAssertEqual(museOptions, ["yolo": true, "contributorMode": false])
        XCTAssertEqual(museBody["model"] as? String, "muse-spark-1.3-contributor")
        var resumed = museClient
        resumed.sessionId = "existing-session"
        XCTAssertEqual(resumed.requestPayload(prompt: "hello")["model"] as? String, "")
        var selected = museClient
        selected.model = "muse-wonder-1.0-contributor"
        XCTAssertEqual(selected.requestPayload(prompt: "hello")["model"] as? String, selected.model)

        let otherClient = ChatSessionClient(
            host: host,
            model: "",
            relayReceiverUid: "",
            engine: "mcode",
            museOptions: options
        )
        XCTAssertNil(otherClient.requestPayload(prompt: "hello")["museOptions"])
    }

    func testSessionLoadFailurePreservesLoginAndConflictReasons() throws {
        for message in [
            "Log in to Muse before opening a session.",
            "This Muse thread is open in another process; choose another thread or wait until it is released."
        ] {
            let data = try JSONSerialization.data(withJSONObject: ["error": message])
            XCTAssertEqual(SessionsClient.loadFailure(status: 502, data: data).localizedDescription, message)
        }
        let invalid = SessionsClient.loadFailure(status: 502, data: Data("not JSON".utf8))
        XCTAssertEqual(invalid.localizedDescription, ChatClientError.http(502).localizedDescription)
        let unauthorized = try JSONSerialization.data(withJSONObject: ["error": "not logged in"])
        XCTAssertEqual(SessionsClient.loadFailure(status: 401, data: unauthorized).localizedDescription, ChatClientError.http(401).localizedDescription)
    }

    func testMuseAuthenticationOnlyAcceptsSafeBrowserURLs() throws {
        let valid = EngineAuthenticationAttempt(attemptId: "a", state: "waiting", url: "https://auth.meta.ai/device", message: "Enter the code", error: nil)
        XCTAssertEqual(valid.verificationURL?.host, "auth.meta.ai")
        for address in ["file:///etc/passwd", "javascript:alert(1)", "http://example.com", "https://user:password@example.com"] {
            var attempt = valid
            attempt.url = address
            XCTAssertNil(attempt.verificationURL)
        }
        let payload = Data(#"{"attemptId":"a","state":"complete"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(EngineAuthenticationAttempt.self, from: payload).state, "complete")
        XCTAssertTrue(EngineAuthenticationAttempt.isRequired("log in to Muse before opening a session"))
        XCTAssertTrue(EngineAuthenticationAttempt.isRequired(String(repeating: "x", count: 600) + " log in to Muse"))
        XCTAssertTrue(EngineAuthenticationAttempt.isRequired("LOG IN TO MUSE"))
        XCTAssertFalse(EngineAuthenticationAttempt.isRequired("Session already open"))
    }

    func testDecodesAPermissionRequestFromTheStream() throws {
        let payload = """
        {"requestId":"perm-7","title":"Run rm -rf build","toolName":"bash",
         "options":[{"optionId":"allow-once","kind":"allow_once","name":"Allow once"},
                    {"optionId":"reject-once","kind":"reject_once","name":"Reject"}]}
        """
        let event = ChatSessionClient.decode(event: "permission", payload: payload)
        guard case .permission(let request) = event else {
            return XCTFail("expected a permission event, got \(String(describing: event))")
        }
        XCTAssertEqual(request.requestId, "perm-7")
        XCTAssertEqual(request.headline, "Run rm -rf build")
        XCTAssertEqual(request.options.count, 2)
        XCTAssertTrue(request.options[0].allows)
        XCTAssertFalse(request.options[1].allows)
    }

    func testAnUnreadablePermissionFailsTheTurnInsteadOfVanishing() {
        // The engine blocks until the request is answered, so a request in
        // a form this app cannot read must end the turn out loud.
        for payload in [#"{}"#, "not json at all"] {
            let event = ChatSessionClient.decode(event: "permission", payload: payload)
            guard case .failed(let message) = event else {
                return XCTFail("expected a failed event for \(payload), got \(String(describing: event))")
            }
            XCTAssertFalse(message.isEmpty)
        }
        // An unreadable payload on any other event still drops quietly:
        // only a permission the engine is waiting on may fail the turn.
        XCTAssertNil(ChatSessionClient.decode(event: "thought", payload: "not json at all"))
    }

    func testDecodesTheEvidenceAPermissionCarries() throws {
        let payload = """
        {"requestId":"perm-8","title":"Run npm test","toolName":"bash",
         "evidence":{"command":"npm test","path":"/tmp/clutch","diff":"- old\\n+ new"},
         "options":[{"optionId":"allow-once","kind":"allow_once","name":"Allow once"}]}
        """
        let event = ChatSessionClient.decode(event: "permission", payload: payload)
        guard case .permission(let request) = event else {
            return XCTFail("expected a permission event, got \(String(describing: event))")
        }
        // The owner reads the command, the path and the diff before answering.
        XCTAssertEqual(request.evidence?.command, "npm test")
        XCTAssertEqual(request.evidence?.path, "/tmp/clutch")
        XCTAssertEqual(request.evidence?.diff, "- old\n+ new")
        XCTAssertEqual(request.evidence?.lines.map { $0.label }, ["Command", "Path", "Changes"])
    }

    func testAPermissionWithNoEvidenceShowsNoEvidence() throws {
        let payload = """
        {"requestId":"perm-9","title":"Run a command","toolName":"bash","options":[]}
        """
        let event = ChatSessionClient.decode(event: "permission", payload: payload)
        guard case .permission(let request) = event else {
            return XCTFail("expected a permission event, got \(String(describing: event))")
        }
        // A request the engine said nothing more about shows nothing more.
        XCTAssertNil(request.evidence)
        XCTAssertEqual(request.evidence?.lines.count ?? 0, 0)
    }

    func testTheEvidenceSkipsWhatIsEmpty() {
        let evidence = AcpPermissionEvidence(command: "  ", path: "/tmp/clutch", diff: "")
        XCTAssertEqual(evidence.lines.map { $0.label }, ["Path"])
        XCTAssertEqual(evidence.lines.first?.text, "/tmp/clutch")
    }

    func testThePhoneDoesNotOfferAnAllowThatOutlivesTheTurn() throws {
        let request = AcpPermissionRequest(
            requestId: "perm-10",
            title: "Run a command",
            toolName: "bash",
            options: [
                AcpPermissionOption(optionId: "allow-once", kind: "allow_once", name: "Allow once"),
                AcpPermissionOption(optionId: "allow-always", kind: "allow_always", name: "Always allow"),
                AcpPermissionOption(optionId: "reject-once", kind: "reject_once", name: "Reject"),
            ]
        )
        // The phone offers the allow that ends with the turn and the deny.
        XCTAssertEqual(request.phoneOptions.map { $0.optionId }, ["allow-once", "reject-once"])
        // The Mac keeps every option the engine offered.
        XCTAssertEqual(request.options.count, 3)
    }

    func testAPhoneRequestWithOnlyAnAlwaysAllowHasNothingToOfferButTheDeny() {
        let request = AcpPermissionRequest(
            requestId: "perm-11",
            title: "Run a command",
            toolName: "bash",
            options: [AcpPermissionOption(optionId: "allow-always", kind: "allow_always", name: "Always allow")]
        )
        // Nothing the phone can offer, so the card shows the deny alone.
        XCTAssertTrue(request.phoneOptions.isEmpty)
    }

    func testThePhoneNamesTheOptionItLeavesToTheMac() {
        let request = AcpPermissionRequest(
            requestId: "perm-12",
            title: "Run a command",
            toolName: "bash",
            options: [
                AcpPermissionOption(optionId: "allow-once", kind: "allow_once", name: "Allow once"),
                AcpPermissionOption(optionId: "allow-always", kind: "allow_always", name: "Always allow"),
                AcpPermissionOption(optionId: "reject-once", kind: "reject_once", name: "Reject"),
            ]
        )
        // The option the phone leaves is named, so the card can say where it
        // went instead of dropping it without a word.
        XCTAssertEqual(request.phoneWithheldOptions.map { $0.optionId }, ["allow-always"])
        XCTAssertFalse(request.phoneOptions.contains { $0.optionId == "allow-always" })
    }

    func testAKnownRefusalIsNeverGated() {
        let reject = AcpPermissionOption(optionId: "reject-once", kind: "reject_once", name: "Reject")
        let rejectAlways = AcpPermissionOption(optionId: "reject-always", kind: "reject_always", name: "Reject always")
        // The owner can always say no, so a refusal never asks for a face.
        XCTAssertTrue(reject.isReject)
        XCTAssertTrue(rejectAlways.isReject)
        XCTAssertFalse(reject.needsOwnerPresence)
        XCTAssertFalse(rejectAlways.needsOwnerPresence)
        XCTAssertFalse(reject.allows)
    }

    func testAKindThisBuildDoesNotKnowIsGatedRatherThanAllowed() {
        let unknown = AcpPermissionOption(optionId: "odd", kind: "allow_sometimes", name: "Maybe")
        // The gate is default-deny:  a kind this build has never seen is not
        // a refusal, and it is not an allow the build is willing to wave
        // through unchecked either.
        XCTAssertEqual(unknown.effect, .unknown)
        XCTAssertFalse(unknown.isReject)
        XCTAssertFalse(unknown.allows)
        XCTAssertTrue(unknown.needsOwnerPresence)
    }

    func testTheDroppedAnswerNoticeNamesTheRequestTheOwnerAnswered() {
        // The notice is about the request the owner tapped, not about the
        // request on screen now, and it says which one it is about.
        XCTAssertTrue(AcpPermissionAnswer.staleRequestMessage.hasPrefix("The request you answered"))
    }

    func testAnAnswerForARequestThatTurnedOverIsNotAccepted() {
        let request = AcpPermissionRequest(
            requestId: "perm-13",
            title: "Run a command",
            toolName: "bash",
            options: [AcpPermissionOption(optionId: "allow-once", kind: "allow_once", name: "Allow once")]
        )
        let mine = AcpPermissionAnswer(requestId: "perm-13", optionId: "allow-once")
        let theirs = AcpPermissionAnswer(requestId: "perm-14", optionId: "allow-once")
        // The answer names the request it was given for.
        XCTAssertTrue(request.accepts(mine))
        // An answer for a request that has turned over is not accepted, so
        // it cannot approve whatever replaced it.
        XCTAssertFalse(request.accepts(theirs))
    }

    func testDecodesThePlanFromTheStream() throws {
        let payload = """
        {"entries":[{"content":"Read the failing test","priority":"high","status":"in_progress"},
                    {"content":"Fix it","priority":"medium","status":"pending"}]}
        """
        let event = ChatSessionClient.decode(event: "plan", payload: payload)
        guard case .plan(let entries) = event else {
            return XCTFail("expected a plan event, got \(String(describing: event))")
        }
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].content, "Read the failing test")
        XCTAssertTrue(entries[0].isActive)
        XCTAssertFalse(entries[0].isDone)
        XCTAssertFalse(entries[1].isActive)
    }

    func testDecodesRuntimeSteeringCapabilityFromTheStream() {
        XCTAssertEqual(
            ChatSessionClient.decode(event: "capabilities", payload: #"{"supportsSteering":true}"#),
            .capabilities(supportsSteering: true)
        )
        XCTAssertEqual(
            ChatSessionClient.decode(event: "capabilities", payload: #"{"supportsSteering":false}"#),
            .capabilities(supportsSteering: false)
        )
        XCTAssertNil(ChatSessionClient.decode(event: "capabilities", payload: #"{}"#))
    }

    func testPermissionHeadlineFallsBackToTheToolName() {
        let request = AcpPermissionRequest(
            requestId: "perm-1",
            title: "  ",
            toolName: "write_file",
            options: []
        )
        XCTAssertEqual(request.headline, "write_file")
    }

    func testDecodesSidecarSessionPayload() throws {
        let json = """
        {"sessions":[{"sessionId":"s-1","cwd":"/Users/jay/lanes/foo","title":"Fix the flaky test","updatedAt":"2026-10-16T09:41:07.412Z"}]}
        """
        struct Payload: Decodable { var sessions: [AcpSessionInfo] }
        let payload = try JSONDecoder().decode(Payload.self, from: Data(json.utf8))
        XCTAssertEqual(payload.sessions.count, 1)
        let session = try XCTUnwrap(payload.sessions.first)
        XCTAssertEqual(session.sessionId, "s-1")
        XCTAssertEqual(session.cwd, "/Users/jay/lanes/foo")
        XCTAssertEqual(session.title, "Fix the flaky test")
        XCTAssertEqual(session.id, "s-1")
        XCTAssertNotNil(session.updated)
    }

    func testMuseDetailsResponseRequiresReadOnlyAndMatchingSessionIdentity() throws {
        let data = Data(#"{"readOnly":true,"sessionId":"muse-1","cwd":"/srv/work","title":"Thread","model":"muse-spark-1.3-contributor","provider":"meta","usage":{"model":"muse-spark-1.3-contributor","provider":"meta","inputTokens":10,"outputTokens":2,"totalTokens":12,"responseTokensPerSecond":12.5,"contextWindow":1000,"contextUsedTokens":400}}"#.utf8)
        let details = try SessionsClient.decodeDetailsResponse(data, expectedSessionId: "muse-1")

        XCTAssertEqual(details.sessionId, "muse-1")
        XCTAssertEqual(details.cwd, "/srv/work")
        XCTAssertEqual(details.model, "muse-spark-1.3-contributor")
        XCTAssertEqual(details.provider, "meta")
        XCTAssertEqual(details.usage?.responseTokensPerSecond, 12.5)

        let wrongIdentity = Data(#"{"readOnly":true,"sessionId":"other"}"#.utf8)
        XCTAssertThrowsError(try SessionsClient.decodeDetailsResponse(wrongIdentity, expectedSessionId: "muse-1"))

        let notReadOnly = Data(#"{"readOnly":false,"sessionId":"muse-1"}"#.utf8)
        XCTAssertThrowsError(try SessionsClient.decodeDetailsResponse(notReadOnly, expectedSessionId: "muse-1"))
    }

    func testMuseDetailsMergeUsesDetailsAndKeepsSummaryFallbacks() throws {
        let summary = AcpSessionInfo(
            sessionId: "muse-1",
            cwd: "/srv/summary",
            title: "Summary title",
            updatedAt: "2026-11-03T12:00:00Z",
            provider: "summary-provider",
            model: "summary-model",
            usage: AcpSessionUsage(inputTokens: 9, outputTokens: 2),
            projectId: "project-1",
            archived: false
        )
        let details = AcpSessionInfo(
            sessionId: "muse-1",
            title: "Detailed title",
            model: "detail-model"
        )

        let merged = try XCTUnwrap(SessionsClient.mergeDetails(details, into: summary))
        XCTAssertEqual(merged.title, "Detailed title")
        XCTAssertEqual(merged.cwd, "/srv/summary")
        XCTAssertEqual(merged.model, "detail-model")
        XCTAssertEqual(merged.provider, "summary-provider")
        XCTAssertEqual(merged.usage?.outputTokens, 2)
        XCTAssertEqual(merged.usage?.inputTokens, 9)
        XCTAssertEqual(merged.usage?.model, "detail-model")
        XCTAssertEqual(merged.projectId, "project-1")
        XCTAssertEqual(merged.archived, false)
        XCTAssertEqual(merged.updatedAt, summary.updatedAt)

        XCTAssertNil(SessionsClient.mergeDetails(AcpSessionInfo(sessionId: "other"), into: summary))
    }

    func testDisplayTitleFallsBackToWorkspaceThenUntitled() {
        let titled = AcpSessionInfo(sessionId: "a", cwd: "/tmp/x", title: "Named")
        XCTAssertEqual(titled.displayTitle, "Named")

        let blankTitle = AcpSessionInfo(sessionId: "b", cwd: "/Users/jay/lanes/foo", title: "   ")
        XCTAssertEqual(blankTitle.displayTitle, "foo")

        let bare = AcpSessionInfo(sessionId: "c")
        XCTAssertEqual(bare.displayTitle, "Untitled Session")
    }

    func testUpdatedDateToleratesBothISO8601Forms() {
        let fractional = AcpSessionInfo.updatedDate("2026-10-16T09:41:07.412Z")
        let plain = AcpSessionInfo.updatedDate("2026-10-16T09:41:07Z")
        let offset = AcpSessionInfo.updatedDate("2026-10-16T11:41:07.412+02:00")
        XCTAssertNotNil(fractional)
        XCTAssertNotNil(plain)
        XCTAssertNotNil(offset)
        // Both forms name the same wall-clock second, and the fractional one
        // simply carries the extra precision, so they land well inside a
        // second of each other rather than in different minutes or days.
        XCTAssertEqual(fractional?.timeIntervalSince1970 ?? 0, plain?.timeIntervalSince1970 ?? -1, accuracy: 1.0)
        XCTAssertEqual(fractional?.timeIntervalSince1970 ?? 0, offset?.timeIntervalSince1970 ?? -1, accuracy: 0.001)
        XCTAssertNil(AcpSessionInfo.updatedDate(nil))
        XCTAssertNil(AcpSessionInfo.updatedDate(""))
        XCTAssertNil(AcpSessionInfo.updatedDate("not a date"))
    }

    func testUpdatedDateCacheUsesCurrentTimestampAfterMutation() throws {
        var session = AcpSessionInfo(sessionId: "s", updatedAt: "2026-10-15T09:00:00Z")
        let first = try XCTUnwrap(session.updated)
        session.updatedAt = "2026-10-16T09:00:00Z"
        let second = try XCTUnwrap(session.updated)
        XCTAssertEqual(second.timeIntervalSince(first), 86_400, accuracy: 0.001)
    }

    func testHistoryVisibilityKeepsConversationAndDropsToolChatter() {
        func entry(_ kind: String) -> AcpHistoryEntry {
            AcpHistoryEntry(sessionId: "s", kind: kind, text: "t")
        }
        XCTAssertTrue(entry("user_message").isVisible)
        XCTAssertTrue(entry("assistant_message").isVisible)
        XCTAssertFalse(entry("tool_call").isVisible)
        XCTAssertFalse(entry("thought").isVisible)
        XCTAssertTrue(entry("user_message").isUser)
        XCTAssertFalse(entry("assistant_message").isUser)
    }

    /// The sidecar replays ACP chunk kinds; if those are filtered out the
    /// phone transcript renders blank even though the thread loaded.
    func testHistoryVisibilityAcceptsReplayedChunkKinds() {
        func entry(_ kind: String) -> AcpHistoryEntry {
            AcpHistoryEntry(sessionId: "s", kind: kind, text: "t")
        }
        XCTAssertTrue(entry("user_message_chunk").isVisible)
        XCTAssertTrue(entry("agent_message_chunk").isVisible)
        XCTAssertTrue(entry("user_message_chunk").isUser)
        XCTAssertFalse(entry("agent_message_chunk").isUser)
        XCTAssertFalse(entry("agent_thought_chunk").isVisible)
    }

    func testFilteredMatchesTitleCwdAndIdCaseInsensitively() {
        let a = AcpSessionInfo(sessionId: "s-1", cwd: "/srv/Clutch", title: "Fix Login")
        let b = AcpSessionInfo(sessionId: "s-2", cwd: "/srv/other", title: "Write Docs")
        XCTAssertEqual(AcpSessionInfo.filtered([a, b], query: "login").map(\.sessionId), ["s-1"])
        XCTAssertEqual(AcpSessionInfo.filtered([a, b], query: "CLUTCH").map(\.sessionId), ["s-1"])
        XCTAssertEqual(AcpSessionInfo.filtered([a, b], query: "s-2").map(\.sessionId), ["s-2"])
        XCTAssertEqual(AcpSessionInfo.filtered([a, b], query: "  ").count, 2)
        XCTAssertTrue(AcpSessionInfo.filtered([a, b], query: "nope").isEmpty)
    }

    func testFilteredAlsoMatchesModelProviderAndProject() {
        let a = AcpSessionInfo(
            sessionId: "s-1",
            title: "One",
            usage: AcpSessionUsage(provider: "minimax", model: "MiniMax-M3"),
            projectId: "proj-clutch"
        )
        let b = AcpSessionInfo(sessionId: "s-2", title: "Two")
        XCTAssertEqual(AcpSessionInfo.filtered([a, b], query: "m3").map(\.sessionId), ["s-1"])
        XCTAssertEqual(AcpSessionInfo.filtered([a, b], query: "MINIMAX").map(\.sessionId), ["s-1"])
        XCTAssertEqual(AcpSessionInfo.filtered([a, b], query: "proj-clutch").map(\.sessionId), ["s-1"])
    }

    func testToolHistoryEntriesAreMarkedForCards() {
        let entry = AcpHistoryEntry(sessionId: "s", kind: "tool_call", text: "Read file", toolCallId: "t1", toolStatus: "completed")
        XCTAssertTrue(entry.isTool)
        XCTAssertFalse(entry.isVisible)
        let plain = AcpHistoryEntry(sessionId: "s", kind: "agent_message_chunk", text: "hi")
        XCTAssertFalse(plain.isTool)
        XCTAssertNil(plain.toolCallId)
    }

    func testGroupedFloatsPinnedAboveDateBuckets() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let pinned = AcpSessionInfo(sessionId: "old-but-pinned", updatedAt: "2026-09-01T12:00:00Z")
        let today = AcpSessionInfo(sessionId: "today", updatedAt: "2026-10-16T08:00:00Z")
        let now = try XCTUnwrap(AcpSessionInfo.updatedDate("2026-10-16T12:00:00Z"))
        // The calendar is pinned, so the bucket this thread lands in does not
        // depend on the timezone of the machine running the test.
        let groups = AcpSessionInfo.grouped([pinned, today], pinned: ["old-but-pinned"], now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.title), ["Pinned", "Today"])
        XCTAssertEqual(groups.first?.sessions.map(\.sessionId), ["old-but-pinned"])
    }

    func testTranscriptExportRendersRolesAndTools() {
        let markdown = TranscriptExport.markdown(
            title: "Fix Login",
            cwd: "/srv/app",
            entries: [
                TranscriptExport.Entry(role: .user, text: "Fix it"),
                TranscriptExport.Entry(role: .tool, text: "Read file"),
                TranscriptExport.Entry(role: .assistant, text: "Done"),
            ],
            exportedAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(markdown.contains("# Fix Login"))
        XCTAssertTrue(markdown.contains("## You"))
        XCTAssertTrue(markdown.contains("**Tool:** Read file"))
        XCTAssertTrue(markdown.contains("## Assistant"))
    }

    func testGroupedBucketsByRecencyAndSinksUndated() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(AcpSessionInfo.updatedDate("2026-10-16T12:00:00Z"))
        func session(_ id: String, _ stamp: String?) -> AcpSessionInfo {
            AcpSessionInfo(sessionId: id, updatedAt: stamp)
        }
        let groups = AcpSessionInfo.grouped([
            session("older", "2026-09-01T12:00:00Z"),
            session("today", "2026-10-16T08:00:00Z"),
            session("undated", nil),
            session("week", "2026-10-12T12:00:00Z"),
            session("yesterday", "2026-10-15T12:00:00Z"),
        ], now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.title), ["Today", "Yesterday", "Previous 7 Days", "Older", "Undated"])
        XCTAssertEqual(groups.first?.sessions.map(\.sessionId), ["today"])
        XCTAssertEqual(groups.last?.sessions.map(\.sessionId), ["undated"])
    }

    func testEngineCatalogDecodesTheSidecarCatalog() throws {
        let json = """
        {"engines":[
          {"id":"muse","label":"Muse Code","available":true,
           "models":[{"id":"muse-wonder-1.0","label":"Muse Wonder 1.0","value":"muse-wonder-1.0","contextWindow":1007997}],
           "effortLevels":["none","high","max"],"effortConfigId":"reasoningEffort","modelConfigId":"model"},
          {"id":"mcode","label":"MiniMax Code","available":false,"models":[],"effortLevels":[],"effortConfigId":"thinkingEffort","modelConfigId":"model"}
        ]}
        """
        let catalog = try JSONDecoder().decode(EngineCatalog.self, from: Data(json.utf8))
        XCTAssertEqual(catalog.engines.count, 2)
        XCTAssertEqual(catalog.availableEngines.map(\.id), ["muse"])
        XCTAssertEqual(catalog.defaultEngineId, "muse")

        let muse = try XCTUnwrap(catalog.descriptor("muse"))
        XCTAssertTrue(muse.supportsThreads)
        let contributorIDs = [
            "muse-spark-1.3-contributor",
            "muse-wonder-1.0-contributor",
            "muse-wonder-full-1.0-contributor",
        ]
        XCTAssertEqual(muse.models.map(\.id), contributorIDs)
        XCTAssertEqual(muse.models.map(\.value), contributorIDs)
        XCTAssertEqual(muse.models.map(\.displayLabel), [
            "Muse Spark 1.3 Contributor",
            "Muse Wonder 1.0 Contributor",
            "Muse Wonder Full 1.0 Contributor",
        ])
        XCTAssertNil(catalog.model(engineId: "muse", modelId: "muse-wonder-1.0"))
        XCTAssertNotNil(catalog.model(engineId: "muse", modelId: "muse-wonder-1.0-contributor"))
        XCTAssertEqual(muse.effortLevels, ["minimal", "low", "medium", "high", "xhigh"])
        XCTAssertEqual(muse.effortConfigId, "reasoningEffort")

        let emptyCatalogJSON = #"{"engines":[{"id":"muse","label":"Muse Code","available":true,"models":[],"effortLevels":[],"effortConfigId":"reasoningEffort","modelConfigId":"model"}]}"#
        let emptyMuse = try XCTUnwrap(JSONDecoder().decode(EngineCatalog.self, from: Data(emptyCatalogJSON.utf8)).descriptor("muse"))
        // The model list still falls back to the documented contributor ids, but
        // a host that advertises no effort levels keeps the effort control
        // hidden, so the menu stays empty (see docs/muse-contributor-options.md).
        XCTAssertEqual(emptyMuse.models.map(\.id), contributorIDs)
        XCTAssertEqual(emptyMuse.effortLevels, [])

        let mcode = try XCTUnwrap(catalog.descriptor("mcode"))
        XCTAssertFalse(mcode.available)
        XCTAssertTrue(mcode.supportsThreads)
    }

    func testEngineCatalogPreservesMetadataForExactMuseContributorModels() throws {
        let json = """
        {"engines":[
          {"id":"muse","label":"Muse Code","available":true,
           "models":[
             {"id":"muse-spark-1.3-contributor","label":"Old label","value":"muse-model:[\\"meta\\",\\"tbh\\",\\"muse-spark-1.3-contributor\\"]","contextWindow":1007997,"images":true},
             {"id":"muse-wonder-1.0","label":"Muse Wonder 1.0","value":"muse-wonder-1.0","contextWindow":999999}
           ],
           "effortLevels":["max"],"effortConfigId":"reasoningEffort","modelConfigId":"model"}
        ]}
        """
        let catalog = try JSONDecoder().decode(EngineCatalog.self, from: Data(json.utf8))
        let muse = try XCTUnwrap(catalog.descriptor("muse"))
        let spark = try XCTUnwrap(muse.models.first { $0.id == "muse-spark-1.3-contributor" })
        XCTAssertEqual(spark.label, "Muse Spark 1.3 Contributor")
        XCTAssertEqual(spark.value, "muse-spark-1.3-contributor")
        XCTAssertEqual(spark.contextWindow, 1_007_997)
        XCTAssertEqual(spark.images, true)
        XCTAssertNil(muse.models.first { $0.id == "muse-wonder-1.0" })
        XCTAssertEqual(muse.models.map(\.id).count, 3)
        XCTAssertEqual(muse.effortLevels, ["minimal", "low", "medium", "high", "xhigh"])
    }

    func testEngineCatalogReadsThePublishedThreadCapability() throws {
        // The sidecar publishes which engines list their threads, so the app
        // never hardcodes it.
        let json = """
        {"engines":[
          {"id":"deepseek","label":"DeepSeek","available":true,"supportsThreads":true,
           "models":[],"effortLevels":["high"],"effortConfigId":"reasoning_effort","modelConfigId":"model"},
          {"id":"minimax","label":"MiniMax","available":true,"supportsThreads":false,
           "models":[],"effortLevels":[],"effortConfigId":"reasoning_effort","modelConfigId":"model"}
        ]}
        """
        let catalog = try JSONDecoder().decode(EngineCatalog.self, from: Data(json.utf8))
        let deepseek = try XCTUnwrap(catalog.descriptor("deepseek"))
        XCTAssertTrue(deepseek.supportsThreads)
        let minimax = try XCTUnwrap(catalog.descriptor("minimax"))
        XCTAssertFalse(minimax.supportsThreads)
    }

    func testEngineCatalogNormalizesEffortChoicesAndKeepsMaxForNonContributors() throws {
        let json = #"""
        {"engines":[
          {"id":"muse","label":"Muse Code","available":true,"models":[],"effortLevels":["none","ultra","max"],"effortConfigId":"reasoningEffort","modelConfigId":"model"},
          {"id":"deepseek","label":"DeepSeek","available":true,"models":[],"effortLevels":["none","low","ultra","max"],"effortConfigId":"reasoning_effort","modelConfigId":"model"},
          {"id":"minimax","label":"MiniMax","available":true,"models":[],"effortLevels":[],"effortConfigId":"reasoning_effort","modelConfigId":"model"}
        ]}
        """#
        let catalog = try JSONDecoder().decode(EngineCatalog.self, from: Data(json.utf8))

        XCTAssertEqual(catalog.descriptor("muse")?.effortLevels, ["minimal", "low", "medium", "high", "xhigh"])
        XCTAssertEqual(catalog.descriptor("deepseek")?.effortLevels, ["minimal", "low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(catalog.descriptor("minimax")?.effortLevels, [])
    }

    func testModelVisibilityDefaultsMuseToContributorModelsAndOtherEnginesToAll() {
        let models = [
            EngineModel(id: "muse-spark-1.3", label: "Spark", value: "wire-spark"),
            EngineModel(id: "muse-spark-1.3-contributor", label: "Spark Contributor", value: "wire-spark-contributor"),
            EngineModel(id: "muse-wonder-1.0-contributor", label: "Wonder Contributor", value: "wire-wonder-contributor"),
            EngineModel(id: "muse-wonder-full-1.0-contributor", label: "Wonder Full Contributor", value: "wire-wonder-full-contributor"),
            EngineModel(id: "provider/muse-spark-1.3-contributor", label: "Qualified", value: "wire-qualified"),
        ]

        XCTAssertEqual(
            ModelVisibilityPreferences.visibleModels(all: models, engineID: "muse", hostKey: "host-a", preferencesJSON: nil).map(\.id),
            ["muse-spark-1.3-contributor", "muse-wonder-1.0-contributor", "muse-wonder-full-1.0-contributor"]
        )
        XCTAssertEqual(
            ModelVisibilityPreferences.visibleModels(all: models, engineID: "minimax", hostKey: "host-a", preferencesJSON: nil),
            models
        )
        XCTAssertEqual(
            ModelVisibilityPreferences.visibleModels(all: models, engineID: "muse", hostKey: "host-a", preferencesJSON: nil).map(\.value),
            ["muse-spark-1.3-contributor", "muse-wonder-1.0-contributor", "muse-wonder-full-1.0-contributor"]
        )
        XCTAssertEqual(
            ModelVisibilityPreferences.visibleModels(all: [], engineID: "muse", hostKey: "empty-host", preferencesJSON: nil).map(\.id),
            ["muse-spark-1.3-contributor", "muse-wonder-1.0-contributor", "muse-wonder-full-1.0-contributor"]
        )
        let legacyPreferences = #"{"hosts":{"old-host":{"muse":["muse-wonder-1.0","provider/muse-spark-1.3-contributor"]}}}"#
        XCTAssertEqual(
            ModelVisibilityPreferences.visibleModels(all: [models[0]], engineID: "muse", hostKey: "old-host", preferencesJSON: legacyPreferences).map(\.id),
            ["muse-spark-1.3-contributor", "muse-wonder-1.0-contributor", "muse-wonder-full-1.0-contributor"]
        )
    }

    func testModelVisibilityPreferencesAreIsolatedAndCanPersistAnEmptySelection() {
        let models = [
            EngineModel(id: "muse-spark-1.3-contributor", label: "Spark Contributor", value: "wire-spark-contributor"),
            EngineModel(id: "muse-wonder-1.0-contributor", label: "Wonder Contributor", value: "wire-wonder-contributor"),
            EngineModel(id: "muse-wonder-full-1.0-contributor", label: "Wonder Full Contributor", value: "wire-wonder-full-contributor"),
        ]
        var preferences: String? = nil
        for model in models {
            preferences = ModelVisibilityPreferences.settingVisible(
                false,
                modelID: model.id,
                all: models,
                engineID: "muse",
                hostKey: "host-a",
                preferencesJSON: preferences
            )
        }

        XCTAssertEqual(ModelVisibilityPreferences.selectedModelIDs(engineID: "muse", hostKey: "host-a", preferencesJSON: preferences), Set<String>())
        XCTAssertEqual(ModelVisibilityPreferences.visibleModels(all: models, engineID: "muse", hostKey: "host-a", preferencesJSON: preferences), [])
        XCTAssertNil(ModelVisibilityPreferences.selectedModelIDs(engineID: "muse", hostKey: "host-b", preferencesJSON: preferences))
        XCTAssertNil(ModelVisibilityPreferences.selectedModelIDs(engineID: "minimax", hostKey: "host-a", preferencesJSON: preferences))
    }

    func testModelVisibilityMutationRetainsUnavailableModelIDs() {
        let currentModels = [
            EngineModel(id: "muse-spark-1.3-contributor", label: "Spark Contributor", value: "wire-spark-contributor"),
            EngineModel(id: "muse-wonder-1.0-contributor", label: "Wonder Contributor", value: "wire-wonder-contributor"),
            EngineModel(id: "muse-wonder-full-1.0-contributor", label: "Wonder Full Contributor", value: "wire-wonder-full-contributor"),
        ]
        var preferences = ModelVisibilityPreferences.settingVisible(
            true,
            modelID: "muse-future-contributor",
            all: currentModels,
            engineID: "muse",
            hostKey: "host-a",
            preferencesJSON: nil
        )
        preferences = ModelVisibilityPreferences.settingVisible(
            false,
            modelID: "muse-spark-1.3-contributor",
            all: currentModels,
            engineID: "muse",
            hostKey: "host-a",
            preferencesJSON: preferences
        )

        XCTAssertEqual(
            ModelVisibilityPreferences.selectedModelIDs(engineID: "muse", hostKey: "host-a", preferencesJSON: preferences),
            Set(["muse-wonder-1.0-contributor", "muse-wonder-full-1.0-contributor", "muse-future-contributor"])
        )
        XCTAssertEqual(
            ModelVisibilityPreferences.visibleModels(all: currentModels, engineID: "muse", hostKey: "host-a", preferencesJSON: preferences).map(\.id),
            ["muse-wonder-1.0-contributor", "muse-wonder-full-1.0-contributor"]
        )
    }

    func testModelVisibilityRestoreDefaultsRemovesOnlyTheRequestedScope() {
        let models = [
            EngineModel(id: "muse-spark-1.3-contributor", label: "Spark Contributor", value: "wire-spark-contributor"),
            EngineModel(id: "muse-wonder-1.0-contributor", label: "Wonder Contributor", value: "wire-wonder-contributor"),
            EngineModel(id: "muse-wonder-full-1.0-contributor", label: "Wonder Full Contributor", value: "wire-wonder-full-contributor"),
        ]
        var preferences: String? = nil
        preferences = ModelVisibilityPreferences.settingVisible(
            false,
            modelID: "muse-spark-1.3-contributor",
            all: models,
            engineID: "muse",
            hostKey: "host-a",
            preferencesJSON: preferences
        )
        preferences = ModelVisibilityPreferences.settingVisible(
            true,
            modelID: "muse-spark-1.3-contributor",
            all: models,
            engineID: "muse",
            hostKey: "host-b",
            preferencesJSON: preferences
        )
        preferences = ModelVisibilityPreferences.settingVisible(
            false,
            modelID: "muse-spark-1.3-contributor",
            all: models,
            engineID: "minimax",
            hostKey: "host-a",
            preferencesJSON: preferences
        )

        preferences = ModelVisibilityPreferences.restoringDefaultsJSON(
            engineID: "muse",
            hostKey: "host-a",
            preferencesJSON: preferences
        )

        XCTAssertNil(ModelVisibilityPreferences.selectedModelIDs(engineID: "muse", hostKey: "host-a", preferencesJSON: preferences))
        XCTAssertEqual(
            ModelVisibilityPreferences.selectedModelIDs(engineID: "muse", hostKey: "host-b", preferencesJSON: preferences),
            Set(["muse-spark-1.3-contributor", "muse-wonder-1.0-contributor", "muse-wonder-full-1.0-contributor"])
        )
        // The other engine's own scope on the same host is untouched by the
        // muse reset: it keeps every model the user did not hide there.
        XCTAssertEqual(
            ModelVisibilityPreferences.selectedModelIDs(engineID: "minimax", hostKey: "host-a", preferencesJSON: preferences),
            Set(["muse-wonder-1.0-contributor", "muse-wonder-full-1.0-contributor"])
        )
    }

    func testEngineLabelsCoverEveryEngine() {
        XCTAssertEqual(EngineLabels.label(for: "deepseek"), "DeepSeek")
        XCTAssertEqual(EngineLabels.label(for: "minimax"), "MiniMax")
        XCTAssertEqual(EngineLabels.label(for: "mcode"), "MiniMax Code")
        XCTAssertEqual(EngineLabels.label(for: "muse"), "Muse Code")
        XCTAssertEqual(EngineLabels.label(for: "something-new"), "something-new")
    }

    func testPinStoreTogglesPerHost() {
        let name = "PinStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let hostA = UUID()
        let hostB = UUID()
        XCTAssertFalse(ThreadPinStore.isPinned("s-1", forHost: hostA, defaults: defaults))
        XCTAssertTrue(ThreadPinStore.toggle("s-1", forHost: hostA, defaults: defaults))
        XCTAssertTrue(ThreadPinStore.isPinned("s-1", forHost: hostA, defaults: defaults))
        XCTAssertFalse(ThreadPinStore.isPinned("s-1", forHost: hostB, defaults: defaults))
        XCTAssertFalse(ThreadPinStore.toggle("s-1", forHost: hostA, defaults: defaults))
        XCTAssertTrue(ThreadPinStore.pinnedIDs(forHost: hostA, defaults: defaults).isEmpty)
    }

    /// The Mac rail and the iOS sidebar share this ordering, so a thread must
    /// land in the same slot on both platforms.
    func testNewestFirstOrdersDatedRowsAndSinksUnreadableStamps() {
        let old = AcpSessionInfo(sessionId: "old", updatedAt: "2026-10-15T09:00:00Z")
        let new = AcpSessionInfo(sessionId: "new", updatedAt: "2026-10-16T09:00:00Z")
        let brokenA = AcpSessionInfo(sessionId: "broken-a", updatedAt: "not a date")
        let brokenB = AcpSessionInfo(sessionId: "broken-b", updatedAt: nil)

        let ordered = AcpSessionInfo.newestFirst([old, brokenA, new, brokenB])
        XCTAssertEqual(ordered.map(\.sessionId), ["new", "old", "broken-a", "broken-b"])
    }

    /// Two rows sharing an instant must not swap places between reloads of the
    /// same payload, or the list flickers under the user's finger.
    func testNewestFirstIsStableForEqualInstants() {
        let stamp = "2026-10-16T09:00:00Z"
        let first = AcpSessionInfo(sessionId: "first", updatedAt: stamp)
        let second = AcpSessionInfo(sessionId: "second", updatedAt: stamp)
        let ordered = AcpSessionInfo.newestFirst([first, second])
        XCTAssertEqual(ordered.map(\.sessionId), ["first", "second"])
    }

    func testNewestFirstHandlesEmptyInput() {
        XCTAssertTrue(AcpSessionInfo.newestFirst([]).isEmpty)
    }
}

/// The local update that follows a permission acknowledgment.
///
/// The acknowledgment names the request it answers, so it clears the card
/// for that request and the activity state that belongs to it, and nothing
/// else.  Everything here is local state:  no host is asked anything, and
/// the assertions are about the device's own state.
@MainActor
final class PermissionAcknowledgementTests: XCTestCase {
    private func request(_ id: String) -> AcpPermissionRequest {
        AcpPermissionRequest(
            requestId: id,
            title: "Run a command",
            toolName: "bash",
            options: [AcpPermissionOption(optionId: "allow-once", kind: "allow_once", name: "Allow once")]
        )
    }

    func testFocusedApprovalReviewsOnlyTheNamedRequestInQueueOrder() {
        var requests = PermissionRequests()
        let earlier = request("perm-1")
        let target = request("perm-2")
        let later = request("perm-3")
        requests.arrive(earlier)
        requests.arrive(target)
        requests.arrive(later)

        XCTAssertEqual(requests.reviewState(for: target.requestId), .waiting)
        XCTAssertEqual(requests.reviewState(for: "missing"), .unavailable)
        XCTAssertTrue(requests.acknowledge(requestId: earlier.requestId))
        XCTAssertEqual(requests.reviewState(for: target.requestId), .ready(target))
        XCTAssertTrue(requests.acknowledge(requestId: target.requestId))
        XCTAssertEqual(requests.reviewState(for: target.requestId), .unavailable)
        XCTAssertEqual(requests.first, later)
    }

    func testAnAcknowledgmentClearsOnlyTheCardItNames() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))
        requests.arrive(request("perm-2"))

        XCTAssertTrue(requests.acknowledge(requestId: "perm-1"))

        // The card that went is the card the answer named, and the card
        // behind it is still on screen.
        XCTAssertEqual(requests.requests.map(\.requestId), ["perm-2"])
        XCTAssertEqual(requests.first?.requestId, "perm-2")
        XCTAssertEqual(requests.count, 1)
    }

    func testAcknowledgingACardThatIsNotOnScreenChangesNothing() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))

        // A request that is not on screen is a no-op:  nothing is cleared,
        // nothing is recorded and nothing is raised.
        XCTAssertFalse(requests.acknowledge(requestId: "perm-missing"))
        XCTAssertEqual(requests.requests.map(\.requestId), ["perm-1"])
        XCTAssertTrue(requests.acknowledged.isEmpty)
    }

    func testAnAnsweredRequestDoesNotComeBackAsACard() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))
        requests.acknowledge(requestId: "perm-1")

        // The engine asked again about a request that was already answered:
        // the card does not come back, because the owner already answered
        // it and a second card would invite a second answer.
        requests.arrive(request("perm-1"))

        XCTAssertTrue(requests.isEmpty)
    }

    func testTheSameRequestIsOneCard() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))
        requests.arrive(request("perm-1"))

        XCTAssertEqual(requests.count, 1)
    }

    func testARequestThatArrivesAgainWithNewTermsReplacesTheCardOnScreen() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))

        // The engine asked the same question again with new terms, and the
        // engine is blocked on the new ones.  The card on screen is replaced,
        // so the owner approves what the engine is waiting on now and not
        // what it sent before.
        let updated = AcpPermissionRequest(
            requestId: "perm-1",
            title: "Run a different command",
            toolName: "bash",
            options: [AcpPermissionOption(optionId: "allow-once", kind: "allow_once", name: "Allow once")]
        )
        let arrival = requests.arrive(updated)

        XCTAssertEqual(arrival, .alreadyOnScreen)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.title, "Run a different command")
        XCTAssertEqual(requests.first?.requestId, "perm-1")
    }

    func testTheActivityStateIsClearedForTheRequestTheAcknowledgmentNames() {
        let activity = TurnActivity()
        let hostId = UUID()
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1", title: "Fix the test")
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-2", title: "Fix the test")

        activity.approvalAcknowledged(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1")

        // The other request's own activity state is still there:  the
        // acknowledgment named one request and cleared one request.
        XCTAssertEqual(activity.approvals.map(\.requestId), ["perm-2"])
    }

    func testAcknowledgingAnApprovalThatIsNotThereChangesNothing() {
        let activity = TurnActivity()
        let hostId = UUID()
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1", title: "Fix the test")

        activity.approvalAcknowledged(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-missing")

        XCTAssertEqual(activity.approvals.map(\.requestId), ["perm-1"])
    }

    func testTheAnsweredIdsGoWhenTheTurnEnds() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))
        requests.acknowledge(requestId: "perm-1")

        // The engine numbers its requests from one each time it starts, so a
        // later turn can present the same id for a different question.  The
        // card that was suppressed because the id was already answered would
        // leave the engine waiting for an answer nobody can give.
        requests.clearAll()

        requests.arrive(request("perm-1"))
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.requestId, "perm-1")
    }

    func testARequestThatDidNotArriveSaysSo() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))

        // The same request is one card, so the second arrival adds no card
        // and the caller is told which arrival it was.
        XCTAssertEqual(requests.arrive(request("perm-1")), .alreadyOnScreen)
        XCTAssertEqual(requests.arrive(request("perm-2")), .shown)
        XCTAssertEqual(requests.count, 2)
    }

    func testAnAlreadyAnsweredRequestIsRefused() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))
        requests.acknowledge(requestId: "perm-1")

        // The owner already answered it, so a second card would invite a
        // second answer, and the caller is told the card did not go on.
        XCTAssertEqual(requests.arrive(request("perm-1")), .alreadyAnswered)
        XCTAssertEqual(requests.count, 0)
    }

    func testARequestAlreadyOnScreenStillLeavesACardToAnswer() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))

        // The engine can ask again about a request that is already on
        // screen.  The card is still there and the engine is still blocked
        // on it, so the owner is still woken for it:  the arrival that adds
        // no second card is not the arrival that raises nothing.
        let arrival = requests.arrive(request("perm-1"))

        XCTAssertEqual(arrival, .alreadyOnScreen)
        XCTAssertTrue(arrival.leavesACardToAnswer)
        XCTAssertEqual(requests.count, 1)
    }

    func testAnAnsweredRequestLeavesNoCardToAnswer() {
        var requests = PermissionRequests()
        requests.arrive(request("perm-1"))
        requests.acknowledge(requestId: "perm-1")

        // The answer has already gone back and the card is gone, so there
        // is nothing for the owner to answer and nothing to wake them for.
        let arrival = requests.arrive(request("perm-1"))

        XCTAssertEqual(arrival, .alreadyAnswered)
        XCTAssertFalse(arrival.leavesACardToAnswer)
    }

    func testANewRequestLeavesACardToAnswer() {
        var requests = PermissionRequests()

        let arrival = requests.arrive(request("perm-1"))

        XCTAssertEqual(arrival, .shown)
        XCTAssertTrue(arrival.leavesACardToAnswer)
    }

    func testTheSiblingApprovalTakesTheNewTitle() {
        let activity = TurnActivity()
        let hostId = UUID()
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1", title: "Old name")
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-2", title: "New name")

        // The title is the thread's name, so the row the home list shows
        // carries the name the thread has now, not the name it had when the
        // first request arrived.
        XCTAssertEqual(activity.approvals.map(\.title), ["New name", "New name"])
    }

    func testTheWholeActivityStateGoesWhenTheTurnEnds() {
        let activity = TurnActivity()
        let hostId = UUID()
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1", title: "Fix the test")
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-2", title: "Fix the test")

        activity.approvalsCleared(hostId: hostId, engine: "mcode", sessionId: "s-1")

        XCTAssertTrue(activity.approvals.isEmpty)
    }

    func testTheHomeListShowsOneRowForAThreadWaitingOnTwoRequests() {
        let hostId = UUID()
        let otherHost = UUID()
        let approvals = [
            TurnActivityApproval(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1", title: "Fix the test"),
            TurnActivityApproval(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-2", title: "Fix the test"),
            TurnActivityApproval(hostId: hostId, engine: "mcode", sessionId: "s-2", requestId: "perm-3", title: "Fix the test"),
            TurnActivityApproval(hostId: otherHost, engine: "mcode", sessionId: "s-3", requestId: "perm-4", title: "Fix the test"),
        ]

        let rows = TurnActivity.approvalsForHomeList(approvals, hostId: hostId, listed: [])

        // One row per thread, and another host's approval is not this
        // host's business.
        XCTAssertEqual(rows.map(\.sessionId), ["s-1", "s-2"])

        // A thread the list already shows is not shown twice.
        let listed = TurnActivity.approvalsForHomeList(
            approvals,
            hostId: hostId,
            listed: [TurnThreadKey(hostId: hostId, engine: "mcode", sessionId: "s-1")]
        )
        XCTAssertEqual(listed.map(\.sessionId), ["s-2"])
    }

    func testWorkspaceApprovalCountTracksCurrentHostRequestsAsTheyAreAnswered() {
        let hostId = UUID()
        let otherHost = UUID()
        let activity = TurnActivity()
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1", title: "Fix the test")
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-2", title: "Fix the test")
        activity.approvalArrived(hostId: hostId, engine: "muse", sessionId: "s-1", requestId: "perm-3", title: "Fix the test")
        activity.approvalArrived(hostId: hostId, engine: "mcode", sessionId: "s-2", requestId: "perm-4", title: "Fix the test")
        activity.approvalArrived(hostId: otherHost, engine: "mcode", sessionId: "s-3", requestId: "perm-5", title: "Fix the test")

        XCTAssertEqual(RootView.pendingApprovalCount(forHost: hostId, approvals: activity.approvals), 4)
        XCTAssertEqual(RootView.pendingApprovalCount(forHost: UUID(), approvals: activity.approvals), 0)

        activity.approvalAcknowledged(hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1")

        XCTAssertEqual(RootView.pendingApprovalCount(forHost: hostId, approvals: activity.approvals), 3)
    }

    func testWorkspaceApprovalAccessibilityIncludesTheWaitingCount() {
        XCTAssertEqual(RootView.workspaceLabel(pendingApprovalCount: 0), "Workspace")
        XCTAssertEqual(RootView.workspaceLabel(pendingApprovalCount: 1), "Workspace (1)")
        XCTAssertEqual(RootView.workspaceLabel(pendingApprovalCount: 3), "Workspace (3)")
        XCTAssertEqual(RootView.workspaceAccessibilityLabel(pendingApprovalCount: 0), "Workspace")
        XCTAssertEqual(RootView.workspaceAccessibilityLabel(pendingApprovalCount: 1), "Workspace, 1 approval waiting")
        XCTAssertEqual(RootView.workspaceAccessibilityLabel(pendingApprovalCount: 3), "Workspace, 3 approvals waiting")
    }

    // MARK: - Two engines, one host

    func testATurnEndingOnOneEngineLeavesTheOtherEnginesThreadAlone() {
        let activity = TurnActivity()
        let hostId = UUID()
        // Both engines number their own sessions, so the same raw id is two
        // threads on one host and not one.  Ending the Muse turn must not
        // take the MiniMax Code turn's row with it.
        activity.runStarted(hostId: hostId, engine: "mcode", sessionId: "s-1", title: "MiniMax")
        activity.runStarted(hostId: hostId, engine: "muse", sessionId: "s-1", title: "Muse")

        activity.runEnded(hostId: hostId, engine: "muse", sessionId: "s-1")

        XCTAssertEqual(activity.runs.map(\.engine), ["mcode"])
    }

    func testAnApprovalOnOneEngineIsNotClearedByTheOther() {
        let activity = TurnActivity()
        let hostId = UUID()
        activity.approvalArrived(
            hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1", title: "MiniMax"
        )
        activity.approvalArrived(
            hostId: hostId, engine: "muse", sessionId: "s-1", requestId: "perm-1", title: "Muse"
        )

        activity.approvalsCleared(hostId: hostId, engine: "muse", sessionId: "s-1")

        XCTAssertEqual(activity.approvals.map(\.engine), ["mcode"])
    }

    func testBothEnginesThreadsAreTwoRowsAndNotOne() {
        let hostId = UUID()
        let approvals = [
            TurnActivityApproval(
                hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1", title: "MiniMax"
            ),
            TurnActivityApproval(
                hostId: hostId, engine: "muse", sessionId: "s-1", requestId: "perm-2", title: "Muse"
            ),
        ]

        let rows = TurnActivity.approvalsForHomeList(approvals, hostId: hostId, listed: [])

        XCTAssertEqual(rows.map(\.engine), ["mcode", "muse"])
    }

    func testAListedThreadDoesNotHideTheOtherEnginesApproval() {
        // The list on screen is one engine's.  Its thread with this raw id
        // is not the other engine's thread with the same id, so the other
        // engine's approval still needs its row.
        let hostId = UUID()
        let approvals = [
            TurnActivityApproval(
                hostId: hostId, engine: "mcode", sessionId: "s-1", requestId: "perm-1", title: "MiniMax"
            ),
            TurnActivityApproval(
                hostId: hostId, engine: "muse", sessionId: "s-1", requestId: "perm-2", title: "Muse"
            ),
        ]
        let listed: Set<TurnThreadKey> = [
            TurnThreadKey(hostId: hostId, engine: "mcode", sessionId: "s-1"),
        ]

        let rows = TurnActivity.approvalsForHomeList(approvals, hostId: hostId, listed: listed)

        XCTAssertEqual(rows.map(\.engine), ["muse"])
    }

    func testTheEnginesWithActivityOnARawSessionIdAreResolved() {
        let activity = TurnActivity()
        let hostId = UUID()
        activity.runStarted(hostId: hostId, engine: "muse", sessionId: "s-9", title: "Muse")

        XCTAssertEqual(activity.enginesWithActivity(hostId: hostId, sessionId: "s-9"), ["muse"])
        XCTAssertTrue(activity.enginesWithActivity(hostId: hostId, sessionId: "not-a-thread").isEmpty)
    }
}

/// A thread list is one page of the newest threads, and the sidecar says
/// whether older threads exist beyond it.  The phone and the Mac read that
/// answer, so it is pinned here.
final class SessionListPageTests: XCTestCase {
    func testTheSessionListCarriesTheSidecarsHasMoreFlag() throws {
        let body = """
        {"sessions":[{"sessionId":"s-1","cwd":"/srv/work","title":"Fix the login redirect"}],
         "hasMore":true}
        """
        let page = try SessionsClient.decodeSessionList(Data(body.utf8), limit: 100)

        XCTAssertEqual(page.sessions.count, 1)
        XCTAssertEqual(page.sessions.first?.sessionId, "s-1")
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.limit, 100)
    }

    func testASessionListWithoutTheFlagIsNotMore() throws {
        // A host that answers without the flag has no older threads to say
        // so, and its page is not a broken answer.
        let body = """
        {"sessions":[{"sessionId":"s-1","cwd":"/srv/work","title":"Fix the login redirect"}]}
        """
        let page = try SessionsClient.decodeSessionList(Data(body.utf8), limit: 100)

        XCTAssertEqual(page.sessions.count, 1)
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(page.limit, 100)
    }

    func testABrokenBodyFailsRatherThanLookingLikeAnEmptyPage() throws {
        XCTAssertThrowsError(try SessionsClient.decodeSessionList(Data("not JSON".utf8), limit: 100))
    }

    func testAWiderPageAppendsTheOlderThreadsWithoutRepeatingAny() throws {
        let shown = [
            AcpSessionInfo(sessionId: "s-1", title: "Newest"),
            AcpSessionInfo(sessionId: "s-2", title: "Second"),
        ]
        let wider = SessionsClient.SessionListPage(
            sessions: [
                AcpSessionInfo(sessionId: "s-2", title: "Second"),
                AcpSessionInfo(sessionId: "s-3", title: "Third"),
            ],
            hasMore: false,
            limit: 300
        )

        let merged = wider.merging(into: shown)

        // The rows already on screen keep their place, the older row the
        // wider page brought in is appended, and no row is listed twice.
        XCTAssertEqual(merged.map(\.sessionId), ["s-1", "s-2", "s-3"])
    }

    func testWiderPageKeepsTiesStableWhileUpdatingAndSortingDatedRows() {
        let existing = [
            AcpSessionInfo(sessionId: "s-1", title: "Old Title", updatedAt: "2026-12-01T11:00:00.000Z"),
            AcpSessionInfo(sessionId: "s-2", title: "Equal Time", updatedAt: "2026-12-01T11:00:00.000Z"),
            AcpSessionInfo(sessionId: "s-undated-1", title: "First Undated"),
        ]
        let wider = SessionsClient.SessionListPage(
            sessions: [
                AcpSessionInfo(sessionId: "s-1", title: "Fresh Title", updatedAt: "2026-12-01T12:00:00.000Z"),
                AcpSessionInfo(sessionId: "s-3", title: "Same New Time", updatedAt: "2026-12-01T12:00:00.000Z"),
                AcpSessionInfo(sessionId: "s-undated-2", title: "Second Undated"),
            ],
            hasMore: false,
            limit: 300
        )

        let merged = wider.merging(into: existing)

        XCTAssertEqual(merged.map(\.sessionId), ["s-1", "s-3", "s-2", "s-undated-1", "s-undated-2"])
        XCTAssertEqual(merged.first?.title, "Fresh Title")
    }

    func testTheThreadListStepsThroughThePagesTheSidecarServes() throws {
        // The sidecar caps a page at a thousand threads, so the steps stop
        // there:  asking for more asks for the same page again.
        XCTAssertEqual(SessionsClient.SessionListLimit.initial, 100)
        XCTAssertEqual(SessionsClient.SessionListLimit.maximum, 1000)
        XCTAssertEqual(SessionsClient.SessionListLimit.next(after: 100), 300)
        XCTAssertEqual(SessionsClient.SessionListLimit.next(after: 300), 1000)
        XCTAssertNil(SessionsClient.SessionListLimit.next(after: 1000))
    }
}

/// The engine the owner picked is remembered per host and per surface, so
/// a surface opens on the engine they were working in.
final class EngineChoicePreferencesTests: XCTestCase {
    func testAHostThatPickedNothingHasNoRememberedEngine() {
        XCTAssertNil(EngineChoicePreferences.engine(
            scope: EngineChoicePreferences.threadsScope,
            hostKey: "host-1",
            preferencesJSON: "{}"
        ))
    }

    func testTheEngineIsRememberedForTheHostThatPickedIt() {
        let json = EngineChoicePreferences.setting(
            "muse",
            scope: EngineChoicePreferences.threadsScope,
            hostKey: "host-1",
            preferencesJSON: nil
        )

        XCTAssertEqual(EngineChoicePreferences.engine(
            scope: EngineChoicePreferences.threadsScope,
            hostKey: "host-1",
            preferencesJSON: json
        ), "muse")
    }

    func testOneHostsEngineIsNotAnotherHostsEngine() {
        var json = EngineChoicePreferences.setting(
            "muse",
            scope: EngineChoicePreferences.threadsScope,
            hostKey: "host-1",
            preferencesJSON: nil
        )
        json = EngineChoicePreferences.setting(
            "deepseek",
            scope: EngineChoicePreferences.threadsScope,
            hostKey: "host-2",
            preferencesJSON: json
        )

        XCTAssertEqual(EngineChoicePreferences.engine(
            scope: EngineChoicePreferences.threadsScope,
            hostKey: "host-1",
            preferencesJSON: json
        ), "muse")
        XCTAssertEqual(EngineChoicePreferences.engine(
            scope: EngineChoicePreferences.threadsScope,
            hostKey: "host-2",
            preferencesJSON: json
        ), "deepseek")
    }

    func testTheThreadListAndTheAgentChatKeepTheirOwnEngine() {
        var json = EngineChoicePreferences.setting(
            "mcode",
            scope: EngineChoicePreferences.threadsScope,
            hostKey: "host-1",
            preferencesJSON: nil
        )
        json = EngineChoicePreferences.setting(
            "deepseek",
            scope: EngineChoicePreferences.agentScope,
            hostKey: "host-1",
            preferencesJSON: json
        )

        XCTAssertEqual(EngineChoicePreferences.engine(
            scope: EngineChoicePreferences.threadsScope,
            hostKey: "host-1",
            preferencesJSON: json
        ), "mcode")
        XCTAssertEqual(EngineChoicePreferences.engine(
            scope: EngineChoicePreferences.agentScope,
            hostKey: "host-1",
            preferencesJSON: json
        ), "deepseek")
    }
}

final class ChatModelChoicePreferencesTests: XCTestCase {
    private let models = [
        EngineModel(id: "a-model", label: "A Model", value: "provider-a/a-model"),
        EngineModel(id: "b-model", label: "B Model", value: "provider-b/b-model"),
    ]

    func testChoicesReturnWhenSwitchingFromEngineAToBAndBack() {
        var json = ChatModelChoicePreferences.setting(
            .init(modelID: "a-model", effort: "high"),
            engineID: "provider-a",
            hostKey: "host-1",
            preferencesJSON: nil
        )
        json = ChatModelChoicePreferences.setting(
            .init(modelID: "b-model", effort: "low"),
            engineID: "provider-b",
            hostKey: "host-1",
            preferencesJSON: json
        )

        XCTAssertEqual(
            ChatModelChoicePreferences.choice(engineID: "provider-b", hostKey: "host-1", preferencesJSON: json),
            .init(modelID: "b-model", effort: "low")
        )
        XCTAssertEqual(
            ChatModelChoicePreferences.choice(engineID: "provider-a", hostKey: "host-1", preferencesJSON: json),
            .init(modelID: "a-model", effort: "high")
        )
    }

    func testChoicesDoNotCrossHostsEnginesOrScopes() {
        let json = ChatModelChoicePreferences.setting(
            .init(modelID: "a-model", effort: "high"),
            engineID: "provider-a",
            hostKey: "host-1",
            preferencesJSON: nil
        )

        XCTAssertNil(ChatModelChoicePreferences.choice(engineID: "provider-a", hostKey: "host-2", preferencesJSON: json))
        XCTAssertNil(ChatModelChoicePreferences.choice(engineID: "provider-b", hostKey: "host-1", preferencesJSON: json))
        XCTAssertNil(ChatModelChoicePreferences.choice(
            engineID: "provider-a", hostKey: "host-1", scope: EngineChoicePreferences.threadsScope,
            preferencesJSON: json
        ))
    }

    func testUnsupportedSavedModelAndEffortFallBackToDefaults() {
        let saved = ChatModelChoicePreferences.Choice(modelID: "removed-model", effort: "removed-effort")
        let valid = ChatModelChoicePreferences.validated(saved, models: models, efforts: ["low", "high"])

        XCTAssertEqual(valid, .init(modelID: nil, effort: nil))
        XCTAssertEqual(
            ChatModelChoicePreferences.validated(
                .init(modelID: "a-model", effort: "removed-effort"), models: models, efforts: ["low"]
            ),
            .init(modelID: "a-model", effort: nil)
        )
    }

    func testMissingAndMalformedPreferencesAreEmptyAndLegacyEngineStoreStillWorks() {
        XCTAssertNil(ChatModelChoicePreferences.choice(engineID: "provider-a", hostKey: "host-1", preferencesJSON: nil))
        XCTAssertNil(ChatModelChoicePreferences.choice(engineID: "provider-a", hostKey: "host-1", preferencesJSON: "not-json"))

        let legacy = EngineChoicePreferences.setting(
            "muse", scope: EngineChoicePreferences.agentScope, hostKey: "host-1", preferencesJSON: nil
        )
        XCTAssertEqual(
            EngineChoicePreferences.engine(scope: EngineChoicePreferences.agentScope, hostKey: "host-1", preferencesJSON: legacy),
            "muse"
        )
        XCTAssertNil(ChatModelChoicePreferences.choice(engineID: "muse", hostKey: "host-1", preferencesJSON: legacy))
        XCTAssertEqual(
            ChatModelChoicePreferences.choice(
                engineID: "provider-a", hostKey: "host-1",
                preferencesJSON: ChatModelChoicePreferences.setting(
                    .init(modelID: "a-model", effort: "high"), engineID: "provider-a",
                    hostKey: "host-1", preferencesJSON: "not-json"
                )
            ),
            .init(modelID: "a-model", effort: "high")
        )
    }
}

/// The unread mark on a row:  the engine wrote to the thread after the
/// owner last had it open.
final class UnreadThreadStoreTests: XCTestCase {
    func testAThreadNobodyOpenedCarriesNoMark() {
        XCTAssertFalse(UnreadThreadStore.isUnread(
            threadID: "mcode|s-1",
            updatedAt: Date(timeIntervalSince1970: 2_000),
            seenDates: [:]
        ))
    }

    func testAThreadTheEngineWroteToAfterTheOwnerLookedIsUnread() {
        XCTAssertTrue(UnreadThreadStore.isUnread(
            threadID: "mcode|s-1",
            updatedAt: Date(timeIntervalSince1970: 2_000),
            seenDates: ["mcode|s-1": Date(timeIntervalSince1970: 1_000)]
        ))
    }

    func testTheThreadTheOwnerHasOpenIsNotUnread() {
        // A turn running in the open thread moves that row's own update
        // time past the seen stamp, so the dot would light for the turn
        // the owner is watching.  The open thread is not unread.
        XCTAssertFalse(UnreadThreadStore.isUnread(
            threadID: "mcode|s-1",
            updatedAt: Date(timeIntervalSince1970: 2_000),
            seenDates: ["mcode|s-1": Date(timeIntervalSince1970: 1_000)],
            isSelected: true
        ))
    }

    func testAThreadTheEngineHasNotWrittenToSinceIsNotUnread() {
        XCTAssertFalse(UnreadThreadStore.isUnread(
            threadID: "mcode|s-1",
            updatedAt: Date(timeIntervalSince1970: 1_000),
            seenDates: ["mcode|s-1": Date(timeIntervalSince1970: 2_000)]
        ))
    }

    func testTheSeenTableKeepsEveryThread() {
        var json = UnreadThreadStore.setting(
            threadID: "mcode|s-1",
            seenAt: Date(timeIntervalSince1970: 10),
            preferencesJSON: nil
        )
        json = UnreadThreadStore.setting(
            threadID: "muse|s-1",
            seenAt: Date(timeIntervalSince1970: 20),
            preferencesJSON: json
        )

        let seen = UnreadThreadStore.seenDates(preferencesJSON: json)
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen["mcode|s-1"]?.timeIntervalSince1970, 10)
        XCTAssertEqual(seen["muse|s-1"]?.timeIntervalSince1970, 20)
    }

    func testOneHostsSeenThreadsAreNotAnotherHosts() {
        let suite = "codes.clutch.unread-thread-tests"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("expected a defaults suite")
        }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let hostId = UUID()
        UnreadThreadStore.markSeen(
            hostId: hostId,
            engine: "mcode",
            sessionId: "s-1",
            at: Date(timeIntervalSince1970: 10),
            defaults: defaults
        )

        XCTAssertEqual(UnreadThreadStore.seenDates(forHost: hostId, defaults: defaults).count, 1)
        XCTAssertTrue(UnreadThreadStore.seenDates(forHost: UUID(), defaults: defaults).isEmpty)
    }
}
