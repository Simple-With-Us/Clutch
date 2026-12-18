import Foundation

/// One completed turn's measured usage, as this device observed it live.
///
/// Hosts publish session totals, not a per-turn history, so the only honest
/// history the app can show is the turns it watched finish itself.  This
/// ledger is that record: one row per finished turn, keyed by the turn's
/// own prompt id, so a replayed or re-delivered report replaces its row
/// instead of counting the turn twice.  Rows for turns the engine never
/// measured are not written — a missing report stays missing, the same
/// rule the per-turn disclosure already follows.
public struct TurnUsageRecord: Codable, Equatable, Identifiable, Sendable {
    /// Host, engine, session, and prompt together: the turn's identity on
    /// this device, and the dedupe key across replay.
    public struct Route: Hashable, Sendable {
        public let hostKey: String
        public let engine: String
        public let sessionId: String

        public init(hostKey: String, engine: String, sessionId: String) {
            self.hostKey = hostKey
            self.engine = engine
            self.sessionId = sessionId
        }
    }

    public struct ID: Hashable, Sendable {
        public let route: Route
        public let promptId: String
    }

    public var route: Route { Route(hostKey: hostKey, engine: engine, sessionId: sessionId) }
    public var id: ID { ID(route: route, promptId: promptId) }
    public var hostKey: String
    public var engine: String
    public var sessionId: String
    public var promptId: String
    /// When this device saw the turn finish.
    public var recordedAt: Date
    public var model: String?
    public var provider: String?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var outputTokensPerSecond: Double?
    public var elapsedMs: Int?
    public var firstVisibleTextMs: Int?

    public init(
        hostKey: String,
        engine: String,
        sessionId: String,
        promptId: String,
        recordedAt: Date,
        metrics: AcpTurnMetrics
    ) {
        self.hostKey = hostKey
        self.engine = engine
        self.sessionId = sessionId
        self.promptId = promptId
        self.recordedAt = recordedAt
        self.model = metrics.model
        self.provider = metrics.provider
        self.inputTokens = metrics.inputTokens
        self.outputTokens = metrics.outputTokens
        self.outputTokensPerSecond = metrics.outputTokensPerSecond
        self.elapsedMs = metrics.elapsedMs
        self.firstVisibleTextMs = metrics.firstVisibleTextMs
    }
}

/// One calendar day of recorded turns, for the usage history list.
public struct TurnUsageDay: Equatable, Identifiable, Sendable {
    /// The start of the day in the calendar the summary was built with.
    public var day: Date
    public var id: Date { day }
    public var metrics: TurnUsageMetrics
}

public struct TurnUsageModel: Equatable, Identifiable, Sendable {
    public struct ID: Hashable, Sendable {
        public let engine: String
        public let provider: String?
        public let model: String?
    }

    public var id: ID
    public var metrics: TurnUsageMetrics
}

public struct TurnUsageReport: Equatable, Sendable {
    public var days: [TurnUsageDay]
    public var models: [TurnUsageModel]
}

/// Durations use only observations that reported this particular clock.
/// Wait for 20 observations before showing a nearest-rank 95th percentile:
/// on a smaller sample it would just be the single slowest observation.
public struct TurnLatency: Equatable, Sendable {
    public let medianMs: Int?
    public let p95Ms: Int?

    init(_ milliseconds: [Int]) {
        let sorted = milliseconds.filter { $0 >= 0 }.sorted()
        let count = sorted.count
        guard count > 0 else {
            medianMs = nil
            p95Ms = nil
            return
        }
        let lower = sorted[(count - 1) / 2]
        let upper = sorted[count / 2]
        // Round a half millisecond up without adding two large durations.
        medianMs = upper - (upper - lower) / 2
        p95Ms = count >= 20 ? sorted[count - count / 20 - 1] : nil
    }
}

public struct TurnUsageMetrics: Equatable, Sendable {
    /// Turns with at least one valid token, rate, or timing observation.
    public var turns: Int
    /// Token totals over the turns that reported each count.
    public var inputTokens: Decimal?
    public var outputTokens: Decimal?
    public var inputMeasuredTurns: Int
    public var outputMeasuredTurns: Int
    /// Total output divided by total generation time over the same turns.
    public var meanOutputTokensPerSecond: Double?
    public var generationRateMeasuredTurns: Int
    /// Mean time to first visible text, over the turns that reported it.
    public var meanFirstVisibleTextMs: Int?
    public var firstVisibleTextMeasuredTurns: Int
    /// Mean end-to-end turn duration for turns with an elapsed time.
    public var meanElapsedMs: Int?
    public var elapsedMeasuredTurns: Int
    public var firstTextLatency: TurnLatency
    public var turnLatency: TurnLatency
}

/// The on-device turn ledger: a bounded JSON store in user defaults, in
/// the shape of the other native per-host stores.
public enum TurnUsageLedger {
    public static let storageKey = "turnUsageLedger"
    /// Oldest rows fall off past the cap, so the ledger stays a glanceable
    /// recent history rather than an archive.
    public static let maxRecords = 500

    /// Every recorded turn, newest first.
    public static func records(preferencesJSON: String?) -> [TurnUsageRecord] {
        guard let preferencesJSON, let data = preferencesJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([TurnUsageRecord].self, from: data) else {
            return []
        }
        return boundedRecords(decoded)
    }

    /// The JSON with one finished turn folded in.
    ///
    /// A report whose id already exists replaces that row, so replaying a
    /// thread or re-delivering a metrics event cannot count a turn twice.
    public static func recording(_ record: TurnUsageRecord, preferencesJSON: String?) -> String {
        guard var record = measured(record) else { return preferencesJSON ?? "[]" }
        var rows = records(preferencesJSON: preferencesJSON)
        if let existing = rows.firstIndex(where: { $0.id == record.id }) {
            record.recordedAt = rows[existing].recordedAt
            rows[existing] = record
        } else {
            rows.append(record)
        }
        rows = boundedRecords(rows)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(rows), let json = String(data: data, encoding: .utf8) else {
            return preferencesJSON ?? "[]"
        }
        return json
    }

    /// Record one finished turn in the shared defaults.
    @MainActor
    public static func record(_ record: TurnUsageRecord, defaults: UserDefaults = .standard) {
        let current = defaults.string(forKey: storageKey)
        defaults.set(recording(record, preferencesJSON: current), forKey: storageKey)
    }

    /// Daily summaries over the recorded turns that match, newest day first.
    public static func dailySummaries(
        records: [TurnUsageRecord],
        routes: Set<TurnUsageRecord.Route>? = nil,
        since: Date? = nil,
        calendar: Calendar = .current
    ) -> [TurnUsageDay] {
        let matching = matchingRecords(records, routes: routes, since: since, through: nil)
        return summarizeDays(matching, calendar: calendar)
    }

    /// Daily history and model comparisons over the same selected, measured turns.
    /// Both time bounds are inclusive when supplied.
    public static func report(
        records: [TurnUsageRecord],
        routes: Set<TurnUsageRecord.Route>? = nil,
        since: Date? = nil,
        through: Date? = nil,
        calendar: Calendar = .current
    ) -> TurnUsageReport {
        let matching = matchingRecords(records, routes: routes, since: since, through: through)
        let byModel = Dictionary(grouping: matching) { row in
            TurnUsageModel.ID(engine: row.engine, provider: reportedLabel(row.provider), model: reportedLabel(row.model))
        }
        let models = byModel.map { id, rows in
            TurnUsageModel(id: id, metrics: summarize(rows))
        }.sorted { first, second in
            if first.metrics.turns != second.metrics.turns {
                return first.metrics.turns > second.metrics.turns
            }
            return (first.id.model ?? "", first.id.provider ?? "", first.id.engine) <
                   (second.id.model ?? "", second.id.provider ?? "", second.id.engine)
        }
        return TurnUsageReport(days: summarizeDays(matching, calendar: calendar), models: models)
    }

    private static func matchingRecords(
        _ records: [TurnUsageRecord],
        routes: Set<TurnUsageRecord.Route>?,
        since: Date?,
        through: Date?
    ) -> [TurnUsageRecord] {
        boundedRecords(records).filter { record in
            if let routes, !routes.contains(record.route) { return false }
            if let since, record.recordedAt < since { return false }
            if let through, record.recordedAt > through { return false }
            return true
        }
    }

    private static func reportedLabel(_ raw: String?) -> String? {
        guard let label = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { return nil }
        return label
    }

    private static func summarizeDays(_ rows: [TurnUsageRecord], calendar: Calendar) -> [TurnUsageDay] {
        let byDay = Dictionary(grouping: rows) { calendar.startOfDay(for: $0.recordedAt) }
        return byDay.map { day, rows in
            TurnUsageDay(day: day, metrics: summarize(rows))
        }.sorted { $0.day > $1.day }
    }

    private static func summarize(_ rows: [TurnUsageRecord]) -> TurnUsageMetrics {
        let inputs = rows.compactMap(\.inputTokens)
        let outputs = rows.compactMap(\.outputTokens)
        let firstTexts = rows.compactMap(\.firstVisibleTextMs)
        let elapsed = rows.compactMap(\.elapsedMs)
        let generation = generationRate(rows)
        return TurnUsageMetrics(
            turns: rows.count,
            inputTokens: total(inputs),
            outputTokens: total(outputs),
            inputMeasuredTurns: inputs.count,
            outputMeasuredTurns: outputs.count,
            meanOutputTokensPerSecond: generation.rate,
            generationRateMeasuredTurns: generation.measuredTurns,
            meanFirstVisibleTextMs: roundedAverage(firstTexts),
            firstVisibleTextMeasuredTurns: firstTexts.count,
            meanElapsedMs: roundedAverage(elapsed),
            elapsedMeasuredTurns: elapsed.count,
            firstTextLatency: TurnLatency(firstTexts),
            turnLatency: TurnLatency(elapsed)
        )
    }

    private static func measured(_ row: TurnUsageRecord) -> TurnUsageRecord? {
        guard row.recordedAt.timeIntervalSinceReferenceDate.isFinite else { return nil }
        var row = row
        row.inputTokens = row.inputTokens.flatMap { $0 >= 0 ? $0 : nil }
        row.outputTokens = row.outputTokens.flatMap { $0 >= 0 ? $0 : nil }
        row.elapsedMs = row.elapsedMs.flatMap { $0 >= 0 ? $0 : nil }
        row.firstVisibleTextMs = row.firstVisibleTextMs.flatMap { $0 >= 0 ? $0 : nil }
        row.outputTokensPerSecond = row.outputTokensPerSecond.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        guard row.inputTokens != nil || row.outputTokens != nil || row.elapsedMs != nil ||
              row.firstVisibleTextMs != nil || row.outputTokensPerSecond != nil else { return nil }
        return row
    }

    private static func boundedRecords(_ records: [TurnUsageRecord]) -> [TurnUsageRecord] {
        var byID: [TurnUsageRecord.ID: TurnUsageRecord] = [:]
        let ordered = records.compactMap(measured).sorted { $0.recordedAt < $1.recordedAt }
        for var row in ordered {
            row.recordedAt = byID[row.id]?.recordedAt ?? row.recordedAt
            byID[row.id] = row
        }
        return Array(byID.values.sorted {
            if $0.recordedAt != $1.recordedAt { return $0.recordedAt > $1.recordedAt }
            return ($0.hostKey, $0.engine, $0.sessionId, $0.promptId) <
                ($1.hostKey, $1.engine, $1.sessionId, $1.promptId)
        }.prefix(maxRecords))
    }

    private static func total(_ values: [Int]) -> Decimal? {
        guard !values.isEmpty else { return nil }
        return values.reduce(Decimal.zero) { $0 + Decimal($1) }
    }

    private static func roundedAverage(_ values: [Int]) -> Int? {
        guard let total = total(values) else { return nil }
        var average = total / Decimal(values.count)
        var rounded = Decimal.zero
        NSDecimalRound(&rounded, &average, 0, .plain)
        return NSDecimalNumber(decimal: rounded).intValue
    }

    private static func generationRate(_ rows: [TurnUsageRecord]) -> (rate: Double?, measuredTurns: Int) {
        var output = 0.0
        var seconds = 0.0
        var measuredTurns = 0
        for row in rows {
            guard let rate = row.outputTokensPerSecond, let tokens = row.outputTokens, tokens > 0 else { continue }
            let duration = Double(tokens) / rate
            guard duration.isFinite, duration > 0 else { continue }
            output += Double(tokens)
            seconds += duration
            measuredTurns += 1
        }
        guard seconds.isFinite, seconds > 0 else { return (nil, measuredTurns) }
        let rate = output / seconds
        return (rate.isFinite && rate > 0 ? rate : nil, measuredTurns)
    }
}
