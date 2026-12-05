import Foundation
import Observation

/// An engine's native session ID is not unique across tools or paired hosts.
struct ProjectThreadID: Codable, Hashable, Sendable {
    let hostID: UUID
    let engineID: String
    let sessionID: String
}

/// Organizer metadata only. The host's credentials remain in HostStore.
struct ProjectThread: Codable, Hashable, Identifiable, Sendable {
    let id: ProjectThreadID
    let hostName: String
    let title: String
    let cwd: String?

    init(hostID: UUID, hostName: String, engineID: String, session: AcpSessionInfo) {
        id = ProjectThreadID(hostID: hostID, engineID: engineID, sessionID: session.sessionId)
        self.hostName = hostName
        title = session.displayTitle
        cwd = session.cwd
    }

    var session: AcpSessionInfo { session(usingPreviewCwd: nil) }

    func session(usingPreviewCwd previewCwd: String?) -> AcpSessionInfo {
        let confirmedCwd = previewCwd.flatMap { $0.isEmpty ? nil : $0 }
        return AcpSessionInfo(sessionId: id.sessionID, cwd: confirmedCwd ?? cwd, title: title)
    }

    /// A missing pairing never falls through to the current host.
    func pairedHost(in hosts: [ClutchHost]) -> ClutchHost? {
        hosts.first { $0.id == id.hostID }
    }
}

struct ThreadProject: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var threads: [ProjectThread] = []
    var pinned: Bool? = nil
}

/// The local device can organize references from several hosts without
/// choosing a host to own the project or changing any host-side project.
@MainActor
@Observable
final class ThreadProjectStore {
    static let shared = ThreadProjectStore(defaults: HostStore.resolveDefaults())
    static let storageKey = "codes.clutch.thread-projects.v1"

    private let defaults: UserDefaults
    private let encode: ([ThreadProject]) throws -> Data
    private(set) var projects: [ThreadProject] = []
    private(set) var storageError = false

    init(
        defaults: UserDefaults = .standard,
        encode: @escaping ([ThreadProject]) throws -> Data = { try JSONEncoder().encode($0) }
    ) {
        self.defaults = defaults
        self.encode = encode
        guard let stored = defaults.object(forKey: Self.storageKey) else { return }
        guard let data = stored as? Data,
              let decoded = try? JSONDecoder().decode([ThreadProject].self, from: data) else {
            storageError = true
            return
        }
        projects = decoded
    }

    @discardableResult
    func create(name: String) -> UUID? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !storageError else { return nil }
        let project = ThreadProject(id: UUID(), name: name)
        return save(projects + [project]) ? project.id : nil
    }

    @discardableResult
    func rename(projectID: UUID, name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !storageError,
              let i = projects.firstIndex(where: { $0.id == projectID }) else { return false }
        guard projects[i].name != name else { return true }
        var next = projects
        next[i].name = name
        return save(next)
    }

    @discardableResult
    func add(_ thread: ProjectThread, to projectID: UUID) -> Bool {
        guard let i = projects.firstIndex(where: { $0.id == projectID }),
              !thread.id.engineID.isEmpty, !thread.id.sessionID.isEmpty else { return false }
        guard !projects[i].threads.contains(where: { $0.id == thread.id }) else { return true }
        var next = projects
        next[i].threads.append(thread)
        return save(next)
    }

    @discardableResult
    func remove(_ threadID: ProjectThreadID, from projectID: UUID) -> Bool {
        guard let i = projects.firstIndex(where: { $0.id == projectID }) else { return false }
        var next = projects
        next[i].threads.removeAll { $0.id == threadID }
        return save(next)
    }

    var pinnedProjects: [ThreadProject] { projects.filter { $0.pinned == true } }

    @discardableResult
    func togglePin(_ projectID: UUID) -> Bool {
        guard let i = projects.firstIndex(where: { $0.id == projectID }) else { return false }
        var next = projects
        next[i].pinned = next[i].pinned == true ? nil : true
        return save(next)
    }

    @discardableResult
    private func save(_ next: [ThreadProject]) -> Bool {
        guard !storageError else { return false }
        guard let data = try? encode(next) else {
            storageError = true
            return false
        }
        defaults.set(data, forKey: Self.storageKey)
        projects = next
        return true
    }
}

/// A view of lifetime usage for project members, optionally selected by recent activity.
struct ProjectUsageReport: Sendable {
    struct Route: Hashable, Sendable {
        let hostID: UUID
        let engine: String
    }

    enum Availability: Equatable, Sendable {
        case loaded, failed, unpaired
    }

    struct HostSnapshot: Sendable {
        var route: Route
        var hostName: String
        var sessions: [AcpSessionInfo]
        var availability: Availability
    }

    enum ActivityRange: String, CaseIterable, Sendable {
        case all, last7, last30

        func cutoff(relativeTo now: Date, calendar: Calendar = .current) -> Date? {
            switch self {
            case .all: nil
            case .last7: calendar.date(byAdding: .day, value: -7, to: now)
            case .last30: calendar.date(byAdding: .day, value: -30, to: now)
            }
        }
    }

    struct Entry: Identifiable, Sendable {
        var id: ProjectThreadID { thread.id }
        var thread: ProjectThread
        var hostName: String
        var route: Route
        var availability: Availability
        var session: AcpSessionInfo?

        var inputTokens: Int? { tokens(\.inputTokens, reported: \.inputTokensReported) }
        var outputTokens: Int? { tokens(\.outputTokens, reported: \.outputTokensReported) }

        private func tokens(
            _ count: KeyPath<AcpSessionUsage, Int>,
            reported flag: KeyPath<AcpSessionUsage, Bool?>
        ) -> Int? {
            guard availability == .loaded, let usage = session?.usage, usage.basis == "session-totals",
                  usage[keyPath: flag] != false else { return nil }
            let value = usage[keyPath: count]
            // The wire format omits the flag when the count is reported,
            // including a real zero. Missing counts carry an explicit false.
            return value >= 0 ? value : nil
        }
    }

    struct TokenTotal: Equatable, Sendable {
        var total: Decimal?
        var reported = 0
        var complete = 0

        fileprivate mutating func include(_ value: Int?, complete: Bool) {
            guard let value else { return }
            total = (total ?? 0) + Decimal(value)
            reported += 1
            if complete { self.complete += 1 }
        }
    }

    let entries: [Entry]
    let eligibleCount: Int
    let undatedCount: Int
    let foundCount: Int
    var unavailableCount: Int { eligibleCount - foundCount }
    let input: TokenTotal
    let output: TokenTotal

    init(
        threads: [ProjectThread],
        snapshots: [HostSnapshot],
        engine: String? = nil,
        hostID: UUID? = nil,
        range: ActivityRange = .all,
        now: Date = .now,
        calendar: Calendar = .current
    ) {
        let byRoute = Dictionary(snapshots.map { ($0.route, $0) }, uniquingKeysWith: { _, latest in latest })
        let sessionsByRoute = byRoute.mapValues { snapshot in
            Dictionary(snapshot.sessions.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let cutoff = range.cutoff(relativeTo: now, calendar: calendar)
        var seen: Set<ProjectThreadID> = []
        var eligible = 0
        var undated = 0
        var found = 0
        var selected: [Entry] = []

        for thread in threads {
            let route = Route(hostID: thread.id.hostID, engine: thread.id.engineID)
            guard engine == nil || engine == route.engine,
                  hostID == nil || hostID == route.hostID,
                  seen.insert(thread.id).inserted else { continue }
            eligible += 1
            let snapshot = byRoute[route]
            let availability = snapshot?.availability ?? .unpaired
            let session = availability == .loaded ? sessionsByRoute[route]?[thread.id.sessionID] : nil
            let updated = session?.updated
            if session != nil {
                found += 1
                if updated == nil { undated += 1 }
            }
            if range != .all {
                guard let cutoff, let updated, updated >= cutoff, updated <= now else { continue }
            }
            selected.append(Entry(thread: thread, hostName: snapshot?.hostName ?? thread.hostName,
                                  route: route, availability: availability, session: session))
        }

        entries = selected
        eligibleCount = eligible
        undatedCount = undated
        foundCount = found
        let totals = Self.totals(for: selected)
        input = totals.input
        output = totals.output
    }

    /// The host enriches a limited number of list rows. Read details only for
    /// saved members with missing cumulative usage and preserve list activity dates.
    static func fillMissingMuseUsage(
        in sessions: [AcpSessionInfo],
        for threads: [ProjectThread],
        client: SessionsClient
    ) async -> [AcpSessionInfo] {
        var members = Set(threads.compactMap { thread in
            thread.id.engineID == "muse" && thread.id.hostID == client.host.id ? thread.id.sessionID : nil
        })
        let missing = sessions.indices.filter { index in
            let row = sessions[index]
            return members.remove(row.sessionId) != nil && row.usage?.basis != "session-totals"
        }
        let parallelism = 4
        var enriched = sessions
        for start in stride(from: 0, to: missing.count, by: parallelism) {
            guard !Task.isCancelled else { break }
            let batch = missing[start..<min(start + parallelism, missing.count)]
            await withTaskGroup(of: (Int, AcpSessionUsage?).self) { group in
                for index in batch {
                    let row = sessions[index]
                    // Missing accounting is optional. Keep the list row on failure.
                    group.addTask {
                        let detail = try? await client.details(sessionId: row.sessionId, cwd: row.cwd)
                        return (index, detail?.usage)
                    }
                }
                for await (index, usage) in group {
                    if let usage, usage.basis == "session-totals" {
                        enriched[index].usage = usage
                    }
                }
            }
        }
        return enriched
    }

    static func totals(for entries: [Entry]) -> (input: TokenTotal, output: TokenTotal) {
        var input = TokenTotal()
        var output = TokenTotal()
        var seen: Set<ProjectThreadID> = []
        for entry in entries where seen.insert(entry.id).inserted {
            let complete = entry.session?.usage?.totalsComplete == true
            input.include(entry.inputTokens, complete: complete)
            output.include(entry.outputTokens, complete: complete)
        }
        return (input, output)
    }
}
