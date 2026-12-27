import Foundation

/// Client for the sidecar's session endpoints (see
/// `src/web/chat-bridge.ts`).  Same chat-token gate as the send path; the
/// token never leaves the device.
///
/// Every engine is discoverable: the code engines through their own ACP
/// bridge, and the dsh-hosted engines (DeepSeek, MiniMax) through the dsh
/// host that owns their session log.  The sidecar answers both with the same
/// shape, so the client does not branch on the engine.
public struct SessionsClient {
    public var host: ClutchHost

    public init(host: ClutchHost) {
        self.host = host
    }

    /// Session failures retain the sidecar's bounded, user-facing reason.
    static func loadFailure(status: Int, data: Data) -> Error {
        struct Payload: Decodable { var error: String }
        guard status == 409 || status == 502,
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              !payload.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ChatClientError.http(status)
        }
        return SessionLoadFailure(message: String(payload.error.prefix(2048)))
    }

    private func authorized(_ url: URL, timeout: TimeInterval = 90) throws -> URLRequest {
        guard let token = host.chatToken, !token.isEmpty else { throw ChatClientError.missingToken }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // Session discovery and full-history replay cross process spawns on a
        // loaded Mac; the old 30s budget timed out routinely.
        req.timeoutInterval = timeout
        return req
    }

    private func base() throws -> URLComponents {
        var comps = URLComponents()
        comps.scheme = host.origin.scheme
        comps.host = host.origin.host
        comps.port = host.chatPort
        guard comps.url != nil else { throw ChatClientError.badHost }
        return comps
    }

    /// Sidecar health: reachable, token accepted, and whether this host can
    /// actually run MiniMax Code (`mcode` installed and signed in there).
    public func health() async throws -> Health {
        var comps = try base()
        comps.path = "/clutch/v1/health"
        guard let url = comps.url else { throw ChatClientError.badHost }
        let (data, resp) = try await URLSession.shared.data(for: authorized(url, timeout: 15))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        struct Payload: Decodable {
            var ok: Bool
            var mcode: Mcode?
            struct Mcode: Decodable { var available: Bool }
        }
        let payload = try? JSONDecoder().decode(Payload.self, from: data)
        return Health(ok: payload?.ok ?? true, mcodeAvailable: payload?.mcode?.available ?? true)
    }

    public struct Health: Equatable, Sendable {
        public var ok: Bool
        public var mcodeAvailable: Bool

        public init(ok: Bool, mcodeAvailable: Bool) {
            self.ok = ok
            self.mcodeAvailable = mcodeAvailable
        }
    }

    /// The threads on one page, for a caller that only wants the rows.
    ///
    /// A page is the sidecar's answer, and the sidecar also says whether
    /// older threads exist beyond it.  A caller that throws that answer away
    /// cannot tell a complete list from a cut one, so a surface that shows
    /// the list uses `listPage` instead.
    public func list(engine: String = "mcode", limit: Int = SessionListLimit.initial, includingArchived: Bool = false, folder: String? = nil, includeDescendants: Bool = true) async throws -> [AcpSessionInfo] {
        try await listPage(
            engine: engine,
            limit: limit,
            includingArchived: includingArchived,
            folder: folder,
            includeDescendants: includeDescendants
        ).sessions
    }

    /// One page of threads, with the sidecar's own answer on whether older
    /// threads exist beyond it.
    ///
    /// The flag says that more exist and never how many, so a caller that
    /// shows it must not turn it into a total.
    public func listPage(
        engine: String = "mcode",
        limit: Int = SessionListLimit.initial,
        includingArchived: Bool = false,
        folder: String? = nil,
        includeDescendants: Bool = true,
        timeout: TimeInterval = 90
    ) async throws -> SessionListPage {
        var comps = try base()
        comps.path = "/clutch/v1/sessions"
        // The sidecar serves at most `maximum` rows a page, so asking for
        // more asks for the same page again.
        let requested = min(limit, SessionListLimit.maximum)
        var items = [
            URLQueryItem(name: "engine", value: engine),
            URLQueryItem(name: "limit", value: String(requested)),
        ]
        if includingArchived { items.append(URLQueryItem(name: "archived", value: "include")) }
        if let folder, !folder.isEmpty {
            items.append(URLQueryItem(name: "cwd", value: folder))
            items.append(URLQueryItem(name: "scope", value: includeDescendants ? "tree" : "exact"))
        }
        comps.queryItems = items
        guard let url = comps.url else { throw ChatClientError.badHost }
        let (data, resp) = try await URLSession.shared.data(for: authorized(url, timeout: timeout))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try Self.decodeSessionList(data, limit: requested)
    }

    /// The body of a sessions page.
    ///
    /// A body without the flag is a page with nothing more in it rather than
    /// a broken answer:  the flag is newer than some hosts' answers, and a
    /// missing one must not throw the whole page away.  A body that is not a
    /// sessions page at all throws, so a failed answer never looks like a
    /// complete empty list.
    static func decodeSessionList(_ data: Data, limit: Int) throws -> SessionListPage {
        struct Payload: Decodable {
            var sessions: [AcpSessionInfo]
            var hasMore: Bool
            enum CodingKeys: String, CodingKey { case sessions, hasMore }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                sessions = try container.decode([AcpSessionInfo].self, forKey: .sessions)
                hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
            }
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        return SessionListPage(sessions: payload.sessions, hasMore: payload.hasMore, limit: limit)
    }

    /// One page of threads:  the rows, whether older threads exist beyond
    /// them, and the limit the page was asked for.
    public struct SessionListPage: Equatable, Sendable {
        public var sessions: [AcpSessionInfo]
        /// True when the sidecar says older threads exist beyond this page.
        ///
        /// It never says how many, so nothing built on it may claim a total.
        public var hasMore: Bool
        /// The limit this page was asked for.
        public var limit: Int

        public init(sessions: [AcpSessionInfo], hasMore: Bool, limit: Int) {
            self.sessions = sessions
            self.hasMore = hasMore
            self.limit = limit
        }

        /// Keep the freshest metadata from the latest answer, retain any
        /// previously loaded rows, and sort the union newest first.
        public func merging(into existing: [AcpSessionInfo]) -> [AcpSessionInfo] {
            var latest: [String: AcpSessionInfo] = [:]
            for row in sessions where !row.sessionId.isEmpty && latest[row.sessionId] == nil {
                latest[row.sessionId] = row
            }
            var seen = Set<String>()
            // The rows already shown keep their place and take the freshest
            // metadata; rows only the wider page has are appended.
            let kept = existing.compactMap { row -> AcpSessionInfo? in
                guard !row.sessionId.isEmpty, seen.insert(row.sessionId).inserted else { return nil }
                return latest[row.sessionId] ?? row
            }
            let added = sessions.filter { !$0.sessionId.isEmpty && seen.insert($0.sessionId).inserted }
            return AcpSessionInfo.newestFirst(kept + added)
        }
    }

    /// The page sizes a thread list steps through.
    ///
    /// The sidecar serves the newest threads in one page and caps a page at
    /// `maximum` rows, so the steps stop there:  asking for more would ask
    /// for the same page again.
    public enum SessionListLimit {
        /// The first page:  the newest threads.
        public static let initial = 100
        /// The widest page the sidecar serves.
        public static let maximum = 1000
        /// The pages a list steps through.
        public static let steps = [100, 300, 1000]

        /// The next page size after `current`, or nil when there is none.
        public static func next(after current: Int) -> Int? {
            steps.first { $0 > current }
        }
    }

    /// Load one Muse session's metadata and usage without acquiring the ACP session.
    public func details(sessionId: String, cwd: String?) async throws -> AcpSessionInfo {
        var comps = try base()
        comps.path = "/clutch/v1/sessions/details"
        comps.queryItems = [
            URLQueryItem(name: "engine", value: "muse"),
            URLQueryItem(name: "sessionId", value: sessionId),
        ]
        if let cwd, !cwd.isEmpty {
            comps.queryItems?.append(URLQueryItem(name: "cwd", value: cwd))
        }
        guard let url = comps.url else { throw ChatClientError.badHost }
        let (data, resp) = try await URLSession.shared.data(for: authorized(url, timeout: 15))
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw ChatClientError.http(status) }
        return try Self.decodeDetailsResponse(data, expectedSessionId: sessionId)
    }

    static func decodeDetailsResponse(_ data: Data, expectedSessionId: String) throws -> AcpSessionInfo {
        struct Payload: Decodable {
            var readOnly: Bool
            var sessionId: String
            var cwd: String?
            var title: String?
            var model: String?
            var provider: String?
            var usage: AcpSessionUsage?
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard payload.readOnly, payload.sessionId == expectedSessionId else {
            throw SessionDetailsResponseError.invalidResponse
        }
        return AcpSessionInfo(
            sessionId: payload.sessionId,
            cwd: payload.cwd,
            title: payload.title,
            provider: payload.provider,
            model: payload.model,
            usage: payload.usage
        )
    }

    static func mergeDetails(_ details: AcpSessionInfo, into summary: AcpSessionInfo) -> AcpSessionInfo? {
        guard details.sessionId == summary.sessionId else { return nil }
        let provider = nonempty(details.provider) ?? nonempty(details.usage?.provider)
            ?? nonempty(summary.provider) ?? nonempty(summary.usage?.provider)
        let model = nonempty(details.model) ?? nonempty(details.usage?.model)
            ?? nonempty(summary.model) ?? nonempty(summary.usage?.model)
        var usage = details.usage ?? summary.usage
        if var usageValue = usage {
            usageValue.provider = nonempty(usageValue.provider) ?? provider
            usageValue.model = nonempty(usageValue.model) ?? model
            usage = usageValue
        }
        return AcpSessionInfo(
            sessionId: summary.sessionId,
            cwd: nonempty(details.cwd) ?? summary.cwd,
            title: nonempty(details.title) ?? summary.title,
            updatedAt: summary.updatedAt,
            provider: provider,
            model: model,
            usage: usage,
            projectId: summary.projectId,
            archived: summary.archived
        )
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private enum SessionDetailsResponseError: Error {
        case invalidResponse
    }

    /// Read a transcript without acquiring the engine session or sending a prompt.
    public func preview(sessionId: String, cwd: String? = nil, engine: String = "mcode", limit: Int = 200) async throws -> PreviewSession {
        var comps = try base()
        comps.path = "/clutch/v1/sessions/preview"
        comps.queryItems = [
            URLQueryItem(name: "engine", value: engine),
            URLQueryItem(name: "sessionId", value: sessionId),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let cwd { comps.queryItems?.append(URLQueryItem(name: "cwd", value: cwd)) }
        guard let url = comps.url else { throw ChatClientError.badHost }
        let (data, resp) = try await URLSession.shared.data(for: authorized(url))
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            struct Failure: Decodable { var error: String }
            if let failure = try? JSONDecoder().decode(Failure.self, from: data) {
                throw SessionLoadFailure(message: String(failure.error.prefix(2048)))
            }
            throw ChatClientError.http(status)
        }
        return try JSONDecoder().decode(PreviewSession.self, from: data)
    }

    public struct PreviewSession: Decodable, Equatable, Sendable {
        public var remoteSessionId: String
        public var cwd: String?
        public var title: String?
        public var model: String?
        public var provider: String?
        public var history: [AcpHistoryEntry]
        public var usage: AcpSessionUsage?
        public var running: Bool
        /// The chat session a client can steer while this thread's turn runs.
        /// It is absent when nothing is running or the engine cannot steer.
        public var liveSessionId: String?
        public var truncated: Bool
    }

    public func contextControls(sessionId: String) async throws -> MuseContextControls {
        var comps = try base()
        comps.path = "/clutch/v1/sessions/context"
        comps.queryItems = [URLQueryItem(name: "sessionId", value: sessionId)]
        guard let url = comps.url else { throw ChatClientError.badHost }
        let (data, resp) = try await URLSession.shared.data(for: authorized(url, timeout: 15))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try JSONDecoder().decode(MuseContextControls.self, from: data)
    }

    func accountQuotas() async throws -> AccountQuotaSnapshot {
        var components = try base()
        components.path = "/clutch/v1/quotas"
        guard let url = components.url else { throw ChatClientError.badHost }
        var request = try authorized(url, timeout: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw ChatClientError.http(status) }
        return try JSONDecoder().decode(AccountQuotaSnapshot.self, from: data)
    }

    struct AccountQuotaSnapshot: Decodable, Sendable {
        var available: Bool
        var source: String
        var generatedAt: String?
        var windows: [Window]

        struct Window: Decodable, Sendable {
            var id: String
            var provider: String
            var providerLabel: String?
            var label: String
            var quotaUnit: String?
            var resetAt: String?
            var remainingPercent: Double?
            var absoluteRemaining: Double?
            var absoluteLimit: Double?
            var remainingUnknown: Bool?
            var skip: Bool?
        }
    }

    // MARK: - Crons
    //
    // The reminders the host's sessions hold, through the sidecar's cron
    // routes.  Create and delete are verified by the sidecar against the
    // schedule projection, so a 201 or a deleted answer is the host's own
    // record, not the engine's claim.

    public func crons() async throws -> [CronItem] {
        var comps = try base()
        comps.path = "/clutch/v1/crons"
        guard let url = comps.url else { throw ChatClientError.badHost }
        let (data, resp) = try await URLSession.shared.data(for: authorized(url, timeout: 30))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try JSONDecoder().decode(CronList.self, from: data).crons
    }

    public func createCron(sessionId: String, prompt: String, rule: [String: Any]) async throws -> CronItem {
        var payload: [String: Any] = ["sessionId": sessionId, "prompt": prompt]
        for (key, value) in rule { payload[key] = value }
        return try await cronRequest(method: "POST", payload: payload, status: 201, decode: CronCreated.self).cron
    }

    public func deleteCron(sessionId: String, id: String) async throws {
        var comps = try base()
        comps.path = "/clutch/v1/crons"
        comps.queryItems = [URLQueryItem(name: "sessionId", value: sessionId), URLQueryItem(name: "id", value: id)]
        guard let url = comps.url else { throw ChatClientError.badHost }
        var request = try authorized(url, timeout: 120)
        request.httpMethod = "DELETE"
        let (_, resp) = try await URLSession.shared.data(for: request)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    private func cronRequest<T: Decodable>(method: String, payload: [String: Any], status: Int, decode: T.Type) async throws -> T {
        var comps = try base()
        comps.path = "/clutch/v1/crons"
        guard let url = comps.url else { throw ChatClientError.badHost }
        var request = try authorized(url, timeout: 120)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await URLSession.shared.data(for: request)
        guard (resp as? HTTPURLResponse)?.statusCode == status else {
            throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Projects and archiving
    //
    // The engine has no concept of either, so this is Clutch-side metadata that
    // the sidecar owns in `$CLUTCH_HOME/session-meta.json`, keyed by engine
    // session id.  Archiving hides a thread from the default list and is fully
    // reversible; nothing the engine owns is moved or deleted.

    public struct Project: Decodable, Equatable, Hashable, Identifiable, Sendable {
        public var id: String
        public var name: String
        public var createdAt: String?
        public init(id: String, name: String, createdAt: String? = nil) {
            self.id = id
            self.name = name
            self.createdAt = createdAt
        }
    }

    /// A session's stored Project assignment and archive state.
    public struct SessionMetaEntry: Decodable, Equatable, Sendable {
        public var title: String?
        public var projectId: String?
        public var archived: Bool?
        public var archivedAt: String?
        public var engine: String?
        public init(projectId: String? = nil, archived: Bool? = nil, archivedAt: String? = nil, title: String? = nil, engine: String? = nil) {
            self.projectId = projectId
            self.archived = archived
            self.archivedAt = archivedAt
            self.title = title
            self.engine = engine
        }
    }

    /// One thread a host project holds, on one coding tool.
    public struct ProjectMember: Decodable, Equatable, Identifiable, Sendable {
        public var sessionId: String
        public var engine: String?
        public var title: String?
        public var archived: Bool?
        public var id: String { "\(engine ?? "unknown")|\(sessionId)" }

        public init(sessionId: String, engine: String? = nil, title: String? = nil, archived: Bool? = nil) {
            self.sessionId = sessionId
            self.engine = engine
            self.title = title
            self.archived = archived
        }
    }

    public struct SessionMeta: Decodable, Equatable, Sendable {
        public var projects: [Project]
        public var sessions: [String: SessionMetaEntry]
        public init(projects: [Project] = [], sessions: [String: SessionMetaEntry] = [:]) {
            self.projects = projects
            self.sessions = sessions
        }
    }

    public func meta() async throws -> SessionMeta {
        var comps = try base()
        comps.path = "/clutch/v1/session-meta"
        guard let url = comps.url else { throw ChatClientError.badHost }
        let (data, resp) = try await URLSession.shared.data(for: authorized(url))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return (try? JSONDecoder().decode(SessionMeta.self, from: data)) ?? SessionMeta()
    }

    /// Assign, unassign (`projectId: nil`), archive or unarchive one session.
    /// Returns the fresh metadata so the caller can redraw without a refetch.
    @discardableResult
    public func updateMeta(
        sessionId: String,
        projectId: String?? = nil,
        archived: Bool? = nil,
        title: String?? = nil,
        engine: String? = nil
    ) async throws -> SessionMeta {
        var comps = try base()
        comps.path = "/clutch/v1/session-meta"
        guard let url = comps.url else { throw ChatClientError.badHost }
        var req = try authorized(url)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // `projectId` is doubly optional so "leave it alone" and "clear it" are
        // distinguishable:  the outer nil omits the key, the inner nil sends null.
        var body: [String: Any] = ["sessionId": sessionId]
        if let projectId { body["projectId"] = projectId as Any? ?? NSNull() }
        if let archived { body["archived"] = archived }
        if let title { body["title"] = title as Any? ?? NSNull() }
        if let engine, !engine.isEmpty { body["engine"] = engine }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        struct Payload: Decodable {
            var entry: SessionMetaEntry?
            var projects: [Project]
            var sessions: [String: SessionMetaEntry]
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw ChatClientError.http(200)
        }
        var sessions = payload.sessions
        if let entry = payload.entry {
            sessions[sessionId] = entry
        } else {
            sessions[sessionId] = nil
        }
        return SessionMeta(projects: payload.projects, sessions: sessions)
    }

    /// The threads a project holds on every coding tool, including ones the
    /// current list does not show.
    public func projectMembers(projectId: String) async throws -> (project: Project, members: [ProjectMember]) {
        var comps = try base()
        let encoded = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        comps.path = "/clutch/v1/projects/\(encoded)/members"
        guard let url = comps.url else { throw ChatClientError.badHost }
        let (data, resp) = try await URLSession.shared.data(for: authorized(url))
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw ChatClientError.http(status) }
        struct Payload: Decodable {
            var project: Project
            var members: [ProjectMember]
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw ChatClientError.http(200)
        }
        return (payload.project, payload.members)
    }

    /// Create a Project, or return the existing one when the name already
    /// exists — the sidecar matches case-insensitively and reports `created`.
    @discardableResult
    public func createProject(name: String) async throws -> (project: Project, created: Bool) {
        var comps = try base()
        comps.path = "/clutch/v1/projects"
        guard let url = comps.url else { throw ChatClientError.badHost }
        var req = try authorized(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["name": name])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 || status == 201 else {
            throw ChatClientError.http(status)
        }
        struct Payload: Decodable { var project: Project; var created: Bool }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw ChatClientError.http(200)
        }
        return (payload.project, payload.created)
    }

    /// `cwd` is effectively required: the sidecar falls back to `$HOME` when it
    /// is absent, and the ACP bridge then refuses any thread whose persisted
    /// workspace is elsewhere ("Requested cwd does not match the persisted
    /// session workspace").  Always pass the cwd the session was listed with,
    /// or every thread outside `$HOME` fails to resume.
    @discardableResult
    public func load(
        sessionId: String,
        cwd: String? = nil,
        engine: String = "mcode",
        model: String? = nil,
        effort: String? = nil,
        limit: Int = 200
    ) async throws -> LoadedSession {
        var comps = try base()
        comps.path = "/clutch/v1/sessions/load"
        guard let url = comps.url else { throw ChatClientError.badHost }
        var req = try authorized(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["engine": engine, "sessionId": sessionId, "limit": limit]
        if let cwd, !cwd.isEmpty { body["cwd"] = cwd }
        if let model, !model.isEmpty { body["model"] = model }
        if let effort, !effort.isEmpty { body["effort"] = effort }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw Self.loadFailure(status: (resp as? HTTPURLResponse)?.statusCode ?? -1, data: data)
        }
        struct Payload: Decodable {
            var sessionId: String
            var remoteSessionId: String?
            var cwd: String?
            var history: [AcpHistoryEntry]?
            var model: String?
            var provider: String?
            var contextControls: MuseContextControls?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw ChatClientError.http(200)
        }
        // The sidecar does not echo cwd back, so keep the one we asked for:
        // the pull-to-refresh path needs it to resume this same thread again.
        return LoadedSession(
            chatId: payload.sessionId,
            remoteSessionId: payload.remoteSessionId ?? sessionId,
            cwd: payload.cwd ?? cwd,
            history: payload.history ?? [],
            model: payload.model,
            provider: payload.provider,
            contextControls: payload.contextControls
        )
    }

    /// What `load` hands back: a fresh sidecar chat id plus the replayed
    /// transcript.  `remoteSessionId` is the durable ACP id, which is the only
    /// thing that survives a sidecar restart.
    public struct LoadedSession {
        public var chatId: String
        public var remoteSessionId: String
        public var cwd: String?
        public var history: [AcpHistoryEntry]
        public var model: String?
        public var provider: String?
        public var contextControls: MuseContextControls?

        public init(chatId: String, remoteSessionId: String, cwd: String?, history: [AcpHistoryEntry], model: String? = nil, provider: String? = nil, contextControls: MuseContextControls? = nil) {
            self.chatId = chatId
            self.remoteSessionId = remoteSessionId
            self.cwd = cwd
            self.history = history
            self.model = model
            self.provider = provider
            self.contextControls = contextControls
        }
    }
}

private struct SessionLoadFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
