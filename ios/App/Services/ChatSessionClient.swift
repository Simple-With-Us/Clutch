import Foundation

/// Minimal client for the Mac chat bridge (`POST /clutch/v1/chat`, SSE).
/// The CometChat message list is the display source of truth; this stream
/// drives the sending state, the thought line, and turn completion.
public enum ChatStreamEvent: Equatable {
    case started(sessionId: String, engine: String)
    case capabilities(supportsSteering: Bool)
    case message(String)
    case thought(String)
    /// One tool call the agent ran, or a status update to one already shown.
    case tool(AcpToolCall)
    case done(stopReason: String, sessionId: String, remoteSessionId: String?)
    case turnMetrics(AcpTurnMetrics)
    case usage(AcpSessionUsage)
    /// The engine is waiting for a permission request to be answered.
    case permission(AcpPermissionRequest)
    /// The engine's execution plan, as it last reported it.
    case plan([AcpPlanEntry])
    /// Muse's advertised compaction command and live context occupancy.
    case contextControls(MuseContextControls)
    case failed(String)
}

public struct ChatSessionClient {
    // The chat sidecar applies this limit to the full JSON request, after
    // image bytes have been base64 encoded.
    static let maxRequestBodyBytes = 1_000_000

    public var host: ClutchHost
    public var model: String
    public var sessionId: String?
    public var relayReceiverUid: String
    /// Engine override (`mcode` for MiniMax Code remote, `muse` for Muse
    /// Code). Nil routes by model on the sidecar, preserving the
    /// DeepSeek/MiniMax behavior.
    public var engine: String?
    /// Working directory for a turn that creates a session.  The sidecar
    /// defaults a missing cwd to `$HOME`, and MiniMax Code then refuses to
    /// resume the thread from anywhere else — so the Mac sidebar's chosen
    /// folder has to ride along on the first turn.
    public var cwd: String?
    /// Reasoning effort for this turn.  The sidecar maps it onto whatever
    /// the engine calls its effort option.
    public var effort: String?
    /// Muse-only approval and contributor defaults for this turn.
    public var museOptions: MuseLaunchOptions?
    /// Muse-only early compaction preference for this turn.
    public var contextPolicy: MuseContextPolicy?
    /// Images attached to this turn, the way the web canvas attaches files.
    public var images: [ChatAttachment]

    public init(
        host: ClutchHost,
        model: String,
        sessionId: String? = nil,
        relayReceiverUid: String,
        engine: String? = nil,
        cwd: String? = nil,
        effort: String? = nil,
        museOptions: MuseLaunchOptions? = nil,
        contextPolicy: MuseContextPolicy? = nil,
        images: [ChatAttachment] = []
    ) {
        self.host = host
        self.model = model
        self.sessionId = sessionId
        self.relayReceiverUid = relayReceiverUid
        self.engine = engine
        self.cwd = cwd
        self.effort = effort
        self.museOptions = museOptions
        self.contextPolicy = contextPolicy
        self.images = images
    }

    public func chatURL() -> URL? {
        var comps = URLComponents()
        comps.scheme = host.origin.scheme
        comps.host = host.origin.host
        comps.port = host.chatPort
        comps.path = "/clutch/v1/chat"
        return comps.url
    }

    /// Streams one turn. Throws on transport failure; server-side turn
    /// problems arrive as `.failed` instead.
    public func stream(prompt: String) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    guard let url = chatURL() else { throw ChatClientError.badHost }
                    guard let token = host.chatToken, !token.isEmpty else { throw ChatClientError.missingToken }
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.timeoutInterval = 600
                    req.httpBody = try requestBody(prompt: prompt)
                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                        throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
                    }
                    var event = ""
                    for try await line in bytes.lines {
                        if line.hasPrefix("event:") {
                            event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                            if let ev = ChatSessionClient.decode(event: event, payload: payload) {
                                continuation.yield(ev)
                            }
                            event = ""
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in
                producer.cancel()
            }
        }
    }

    func requestBody(prompt: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: requestPayload(prompt: prompt))
    }

    func requestPayload(prompt: String) -> [String: Any] {
        let requestedModel = engine == "muse" && sessionId == nil && model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "muse-spark-1.3-contributor" : model
        var body: [String: Any] = [
            "prompt": prompt,
            "model": requestedModel,
            "relay": ["receiver": relayReceiverUid, "receiverType": "user"],
            // The sidecar holds a permission request until the answer comes back, so the
            // engine asks this client rather than answering for itself.
            "permissions": "ask",
        ]
        if let sessionId { body["sessionId"] = sessionId }
        if let engine { body["engine"] = engine }
        if let cwd, !cwd.isEmpty { body["cwd"] = cwd }
        if let effort, !effort.isEmpty { body["effort"] = effort }
        if engine == "muse", let museOptions {
            body["museOptions"] = [
                "yolo": museOptions.yolo,
                "contributorMode": museOptions.contributorMode,
            ]
        }
        if engine == "muse", let contextPolicy {
            body["contextPolicy"] = [
                "autoCompact": contextPolicy.autoCompact,
                "thresholdPercent": MuseContextPolicy.clampedThreshold(contextPolicy.thresholdPercent),
            ]
        }
        if !images.isEmpty {
            body["images"] = images.map { image in
                [
                    "mimeType": image.mimeType,
                    "data": image.data,
                    "name": image.name,
                ]
            }
        }
        return body
    }

    /// Stop one in-flight turn without dropping the stream first
    /// (`POST /clutch/v1/chat/cancel`).  Best effort: the stream's own close
    /// handler on the sidecar cancels again, so a failed call here still
    /// ends with the local task cancelled by the caller.
    public static func cancel(host: ClutchHost, sessionId: String) async {
        guard let token = host.chatToken, !token.isEmpty else { return }
        var comps = URLComponents()
        comps.scheme = host.origin.scheme
        comps.host = host.origin.host
        comps.port = host.chatPort
        comps.path = "/clutch/v1/chat/cancel"
        guard let url = comps.url else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["sessionId": sessionId])
        req.timeoutInterval = 10
        _ = try? await URLSession.shared.data(for: req)
    }

    /// Injects a correction into the active Muse turn (`POST /clutch/v1/chat/steer`).  The request succeeds only when the existing turn accepts it.
    public static func steer(host: ClutchHost, sessionId: String, text: String) async throws {
        guard let token = host.chatToken, !token.isEmpty else { throw ChatClientError.missingToken }
        var comps = URLComponents()
        comps.scheme = host.origin.scheme
        comps.host = host.origin.host
        comps.port = host.chatPort
        comps.path = "/clutch/v1/chat/steer"
        guard let url = comps.url else { throw ChatClientError.badHost }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["sessionId": sessionId, "text": text])
        req.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw ChatClientError.http(-1) }
        guard http.statusCode == 200 else {
            let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw ChatClientError.steerRejected((payload?["error"] as? String) ?? "Chat bridge answered \(http.statusCode).")
        }
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              payload["outcome"] as? String == "injected" else {
            throw ChatClientError.steerRejected("Muse did not confirm the steering request.")
        }
    }

    static func reviewPermission(
        host: ClutchHost,
        threadId: String,
        engine: String,
        requestId: String
    ) async throws -> PermissionReview {
        guard let token = host.chatToken, !token.isEmpty else { throw ChatClientError.missingToken }
        var comps = URLComponents()
        comps.scheme = host.origin.scheme
        comps.host = host.origin.host
        comps.port = host.chatPort
        comps.path = "/clutch/v1/permissions/review"
        comps.queryItems = [
            URLQueryItem(name: "threadId", value: threadId),
            URLQueryItem(name: "engine", value: engine),
            URLQueryItem(name: "requestId", value: requestId),
        ]
        guard let url = comps.url else { throw ChatClientError.badHost }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw ChatClientError.http(status) }
        let review = try JSONDecoder().decode(PermissionReviewResponse.self, from: data)
        switch review.state {
        case .ready:
            guard let chatId = review.chatId, !chatId.isEmpty,
                  let request = review.request, request.id == requestId,
                  let queuedCount = review.queuedCount, queuedCount >= 0,
                  review.denyOptionId == nil || request.options.contains(where: {
                      $0.optionId == review.denyOptionId && $0.isReject
                  }) else { throw URLError(.cannotParseResponse) }
            return .ready(chatId: chatId, request: request, queuedCount: queuedCount, denyOptionId: review.denyOptionId)
        case .waiting:
            guard let chatId = review.chatId, !chatId.isEmpty else { throw URLError(.cannotParseResponse) }
            return .waiting(chatId: chatId, denyOptionId: review.denyOptionId)
        case .unavailable:
            return .unavailable
        }
    }

    /// Answer a permission request the engine is waiting on
    /// (`POST /clutch/v1/permissions`).
    ///
    /// The option id is the one the engine offered.  A nil option cancels the
    /// request, which is what a "deny" answer amounts to when the engine
    /// offered no reject option of its own.
    @discardableResult
    public static func answerPermission(
        host: ClutchHost,
        sessionId: String,
        requestId: String,
        optionId: String?
    ) async -> Bool {
        guard let token = host.chatToken, !token.isEmpty else { return false }
        var comps = URLComponents()
        comps.scheme = host.origin.scheme
        comps.host = host.origin.host
        comps.port = host.chatPort
        comps.path = "/clutch/v1/permissions"
        guard let url = comps.url else { return false }
        var payload: [String: Any] = ["sessionId": sessionId, "requestId": requestId]
        if let optionId { payload["optionId"] = optionId }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        req.timeoutInterval = 15
        guard let (_, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// What a permission request this app could not read says to the owner.
    ///
    /// The engine stays blocked until it is answered, so dropping the event
    /// would leave the turn waiting on a question nobody saw; failing the
    /// turn out loud is the honest end.
    static let unreadablePermissionMessage =
        "The engine asked for permission in a form this app could not read, so the turn was stopped."

    static func decode(event: String, payload: String) -> ChatStreamEvent? {
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return event == "permission" ? .failed(unreadablePermissionMessage) : nil
        }
        switch event {
        case "capabilities":
            guard let supported = json["supportsSteering"] as? Bool else { return nil }
            return .capabilities(supportsSteering: supported)
        case "start":
            guard let id = json["sessionId"] as? String else { return nil }
            return .started(sessionId: id, engine: (json["engine"] as? String) ?? "")
        case "message":
            guard let text = json["text"] as? String else { return nil }
            return .message(text)
        case "thought":
            guard let text = json["text"] as? String else { return nil }
            return .thought(text)
        case "tool":
            return .tool(
                AcpToolCall(
                    id: (json["id"] as? String) ?? "",
                    name: (json["name"] as? String) ?? "Tool call",
                    status: (json["status"] as? String) ?? "running",
                    // A tool that runs other tools is the parent of them, and
                    // the client shows the children hanging under it.
                    parentId: json["parentId"] as? String,
                    input: json["input"] as? String,
                    output: json["output"] as? String
                )
            )
        case "done":
            return .done(
                stopReason: (json["stopReason"] as? String) ?? "",
                sessionId: (json["sessionId"] as? String) ?? "",
                remoteSessionId: json["remoteSessionId"] as? String
            )
        case "turn_metrics":
            guard let metricsData = try? JSONSerialization.data(withJSONObject: json),
                  let metrics = try? JSONDecoder().decode(AcpTurnMetrics.self, from: metricsData) else { return nil }
            return .turnMetrics(metrics)
        case "usage":
            // The sidecar pushes the engine's own accounting record as it
            // writes it; without this case the event was dropped and the
            // usage strip never left "not reported".
            guard let usageDict = json["usage"] as? [String: Any],
                  let usageData = try? JSONSerialization.data(withJSONObject: usageDict),
                  let usage = try? JSONDecoder().decode(AcpSessionUsage.self, from: usageData) else { return nil }
            return .usage(usage)
        case "permission":
            // The engine is blocked on this request until the answer goes
            // back, so it is carried with the turn rather than dropped.  One
            // this app cannot read fails the turn instead of vanishing.
            guard let requestData = try? JSONSerialization.data(withJSONObject: json),
                  let request = try? JSONDecoder().decode(AcpPermissionRequest.self, from: requestData) else {
                return .failed(unreadablePermissionMessage)
            }
            return .permission(request)
        case "plan":
            // The plan is a state rather than a line of the transcript: the
            // client shows the list the engine last reported.
            guard let entries = json["entries"] as? [[String: Any]] else { return nil }
            let plan = entries.compactMap { entry -> AcpPlanEntry? in
                guard let content = entry["content"] as? String else { return nil }
                return AcpPlanEntry(
                    content: content,
                    priority: (entry["priority"] as? String) ?? "medium",
                    status: (entry["status"] as? String) ?? "pending"
                )
            }
            return .plan(plan)
        case "context_controls":
            guard let supported = json["supportsCompaction"] as? Bool else { return nil }
            return .contextControls(MuseContextControls(
                supportsCompaction: supported,
                contextUsedTokens: json["contextUsedTokens"] as? Int,
                contextWindow: json["contextWindow"] as? Int
            ))
        case "error":
            return .failed((json["message"] as? String) ?? "unknown error")
        default:
            return nil
        }
    }
}

enum PermissionReview: Equatable, Sendable {
    case ready(chatId: String, request: AcpPermissionRequest, queuedCount: Int, denyOptionId: String?)
    case waiting(chatId: String, denyOptionId: String?)
    case unavailable

    var refusal: (chatId: String, optionId: String?)? {
        switch self {
        case .ready(let chatId, _, _, let optionId), .waiting(let chatId, let optionId):
            return (chatId, optionId)
        case .unavailable:
            return nil
        }
    }
}

private struct PermissionReviewResponse: Decodable {
    enum State: String, Decodable {
        case ready, waiting, unavailable
    }

    var state: State
    var chatId: String?
    var request: AcpPermissionRequest?
    var queuedCount: Int?
    var denyOptionId: String?
}

public enum ChatClientError: Error, LocalizedError {
    case badHost
    case missingToken
    case http(Int)
    case steerRejected(String)

    public var errorDescription: String? {
        switch self {
        case .badHost:
            return "This host has no usable chat address."
        case .missingToken:
            return "Pair again to enable native chat."
        case .http(let code):
            return "Chat bridge answered \(code)."
        case .steerRejected(let message):
            return message
        }
    }
}
