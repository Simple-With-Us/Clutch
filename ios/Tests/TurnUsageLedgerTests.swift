import XCTest
@testable import Clutch

/// The on-device turn ledger: one row per finished turn, counted once.
///
/// Hosts publish session totals and no per-turn history, so this ledger is
/// the only history the app can show without inventing one.  A replayed
/// report must replace its row, never add a second count for the turn.
final class TurnUsageLedgerTests: XCTestCase {
    private func metrics(
        input: Int? = nil,
        output: Int? = nil,
        rate: Double? = nil,
        firstText: Int? = nil
    ) throws -> AcpTurnMetrics {
        var fields = [
            "\"elapsedMs\":2000",
            "\"toolCount\":1",
            "\"approvalCount\":0",
            "\"usageProvenance\":\"reported\"",
        ]
        if let input { fields.append("\"inputTokens\":\(input)") }
        if let output { fields.append("\"outputTokens\":\(output)") }
        if let rate { fields.append("\"outputTokensPerSecond\":\(rate)") }
        if let firstText { fields.append("\"firstVisibleTextMs\":\(firstText)") }
        return try JSONDecoder().decode(
            AcpTurnMetrics.self,
            from: Data(("{" + fields.joined(separator: ",") + "}").utf8)
        )
    }

    private func record(
        host: String = "host-a",
        engine: String = "mcode",
        session: String = "s1",
        prompt: String,
        date: Date,
        metrics: AcpTurnMetrics
    ) -> TurnUsageRecord {
        TurnUsageRecord(
            hostKey: host, engine: engine, sessionId: session,
            promptId: prompt, recordedAt: date, metrics: metrics
        )
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func testAReplayedReportReplacesItsRowInsteadOfCountingTwice() throws {
        let first = try metrics(input: 100, output: 50)
        let replayed = try metrics(input: 100, output: 60)
        var json = TurnUsageLedger.recording(
            record(prompt: "p1", date: day(2026, 12, 1), metrics: first),
            preferencesJSON: nil
        )
        json = TurnUsageLedger.recording(
            record(prompt: "p1", date: day(2026, 12, 2), metrics: replayed),
            preferencesJSON: json
        )
        let rows = TurnUsageLedger.records(preferencesJSON: json)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.outputTokens, 60)
        XCTAssertEqual(rows.first?.recordedAt, day(2026, 12, 1))
        XCTAssertEqual(TurnUsageLedger.dailySummaries(records: rows, calendar: utc).first?.day,
                       day(2026, 12, 1, hour: 0))
    }

    func testDailySummariesUseGenerationTimeFromMatchedObservations() throws {
        let rows = [
            record(prompt: "p1", date: day(2026, 12, 2), metrics: try metrics(input: 100, output: 100, rate: 10, firstText: 1000)),
            record(prompt: "p2", date: day(2026, 12, 2, hour: 18), metrics: try metrics(input: 300, output: 300, rate: 20, firstText: 3000)),
            record(prompt: "p3", date: day(2026, 12, 1), metrics: try metrics(output: 40)),
            record(prompt: "p4", date: day(2026, 12, 2), metrics: try metrics(rate: 900)),
            record(prompt: "p5", date: day(2026, 12, 2), metrics: try metrics(output: 0, rate: 100)),
            record(prompt: "p6", date: day(2026, 12, 1), metrics: try metrics(rate: 70)),
        ]
        let days = TurnUsageLedger.dailySummaries(records: rows, calendar: utc)
        XCTAssertEqual(days.count, 2)
        XCTAssertEqual(days.first?.metrics.turns, 4)
        XCTAssertEqual(days.first?.metrics.inputTokens, 400)
        XCTAssertEqual(days.first?.metrics.outputTokens, 400)
        // The two usable turns generated 400 tokens in 10 + 15 seconds.
        XCTAssertEqual(days.first?.metrics.meanOutputTokensPerSecond ?? 0, 16, accuracy: 0.001)
        XCTAssertEqual(days.first?.metrics.inputMeasuredTurns, 2)
        XCTAssertEqual(days.first?.metrics.outputMeasuredTurns, 3)
        XCTAssertEqual(days.first?.metrics.generationRateMeasuredTurns, 2)
        XCTAssertEqual(days.first?.metrics.firstVisibleTextMeasuredTurns, 2)
        XCTAssertEqual(days.first?.metrics.meanFirstVisibleTextMs, 2000)
        XCTAssertNil(days.last?.metrics.inputTokens)
        XCTAssertEqual(days.last?.metrics.outputTokens, 40)
        XCTAssertNil(days.last?.metrics.meanOutputTokensPerSecond)
    }

    func testLatencyUsesValidSamplesAndWaitsForTwentyBeforeReportingP95() {
        let absent = TurnLatency([-3, -1])
        XCTAssertNil(absent.medianMs)
        XCTAssertNil(absent.p95Ms)
        XCTAssertEqual(TurnLatency([0]).medianMs, 0)
        XCTAssertEqual(TurnLatency([.max, .max - 1]).medianMs, .max)
        XCTAssertEqual(TurnLatency([40, 15, 11, 0]).medianMs, 13)
        XCTAssertNil(TurnLatency(Array(1...19) + [-1]).p95Ms)
        XCTAssertEqual(TurnLatency(Array((1...20).reversed())).p95Ms, 19)
        XCTAssertEqual(TurnLatency(Array(1...21)).p95Ms, 20)
        XCTAssertEqual(TurnLatency(Array(1...40)).p95Ms, 38)
    }

    func testModelAndDailyLatencyUseIndependentClocksAndDeduplicateReplays() throws {
        let date = day(2026, 12, 1)
        var rows = try (1...20).map { index -> TurnUsageRecord in
            var row = record(prompt: String(index), date: date,
                             metrics: try self.metrics(firstText: index == 20 ? nil : index * 10))
            row.elapsedMs = index * 100
            return row
        }
        rows.append(rows[0])
        rows.append(record(host: "elsewhere", prompt: "1", date: date, metrics: try self.metrics(firstText: 5000)))
        let report = TurnUsageLedger.report(records: rows, routes: [rows[0].route], calendar: utc)
        let modelMetrics = try XCTUnwrap(report.models.first?.metrics)
        XCTAssertEqual(report.days.first?.metrics, modelMetrics)
        XCTAssertEqual(modelMetrics.turns, 20)
        XCTAssertEqual(modelMetrics.firstVisibleTextMeasuredTurns, 19)
        XCTAssertEqual(modelMetrics.firstTextLatency.medianMs, 100)
        XCTAssertNil(modelMetrics.firstTextLatency.p95Ms)
        XCTAssertEqual(modelMetrics.turnLatency.medianMs, 1050)
        XCTAssertEqual(modelMetrics.turnLatency.p95Ms, 1900)
    }

    func testSummariesFilterByExactRouteAndRange() throws {
        let rows = [
            record(session: "mine", prompt: "p1", date: day(2026, 12, 2), metrics: try metrics(output: 10)),
            record(host: "host-b", session: "mine", prompt: "p1", date: day(2026, 12, 2), metrics: try metrics(output: 20)),
            record(engine: "muse", session: "mine", prompt: "p1", date: day(2026, 12, 2), metrics: try metrics(output: 30)),
            record(session: "other", prompt: "p2", date: day(2026, 12, 2), metrics: try metrics(output: 40)),
            record(session: "mine", prompt: "p3", date: day(2026, 11, 1), metrics: try metrics(output: 30)),
        ]
        let days = TurnUsageLedger.dailySummaries(
            records: rows, routes: [rows[0].route], since: day(2026, 11, 15, hour: 0), calendar: utc
        )
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days.first?.metrics.outputTokens, 10)
    }

    func testOldJSONAndRecordsWithDelimitersKeepDistinctIdentities() throws {
        let old = """
        [{"hostKey":"host-a|mcode","engine":"extra","sessionId":"s1","promptId":"p1",
          "recordedAt":0,"outputTokens":3}]
        """
        let oldRow = try XCTUnwrap(TurnUsageLedger.records(preferencesJSON: old).first)
        let next = record(engine: "mcode|extra", prompt: "p1", date: day(2026, 12, 2),
                          metrics: try metrics(output: 5))
        XCTAssertNotEqual(oldRow.id, next.id)
        let json = TurnUsageLedger.recording(next, preferencesJSON: old)
        let rows = TurnUsageLedger.records(preferencesJSON: json)
        XCTAssertEqual(rows, [next, oldRow])
    }

    func testInvalidAndUnmeasuredRowsDoNotCorruptExactTotals() throws {
        let date = day(2026, 12, 2)
        let extreme = try metrics(input: .max, output: .max, firstText: .max)
        var invalid = record(prompt: "bad", date: date, metrics: try metrics(input: -1, output: -1, firstText: -1))
        invalid.elapsedMs = -1
        invalid.outputTokensPerSecond = .infinity
        var mixed = record(prompt: "mixed", date: date, metrics: extreme)
        mixed.outputTokensPerSecond = .nan
        let rows = [record(prompt: "large", date: date, metrics: extreme), mixed, invalid]

        let json = rows.reduce(nil as String?) { TurnUsageLedger.recording($1, preferencesJSON: $0) }
        XCTAssertEqual(TurnUsageLedger.records(preferencesJSON: json).count, 2)
        let summary = try XCTUnwrap(TurnUsageLedger.dailySummaries(records: rows, calendar: utc).first)
        XCTAssertEqual(summary.metrics.turns, 2)
        XCTAssertEqual(summary.metrics.inputTokens, Decimal(Int.max) * 2)
        XCTAssertEqual(summary.metrics.outputTokens, Decimal(Int.max) * 2)
        XCTAssertEqual(summary.metrics.meanFirstVisibleTextMs, .max)
        XCTAssertNil(summary.metrics.meanOutputTokensPerSecond)
    }

    func testReportUsesTheSameInclusiveExactFiltersForDaysAndModels() throws {
        let lower = day(2026, 12, 2)
        let upper = day(2026, 12, 3)
        let sample = try metrics(input: 12, output: 20, rate: 10, firstText: 300)
        let matching = [
            record(session: "mine", prompt: "first", date: lower, metrics: sample),
            record(session: "mine", prompt: "second", date: upper, metrics: sample),
        ]
        let other = [
            record(host: "host-b", session: "mine", prompt: "first", date: lower, metrics: sample),
            record(engine: "muse", session: "mine", prompt: "first", date: lower, metrics: sample),
            record(session: "other", prompt: "first", date: lower, metrics: sample),
            record(session: "mine", prompt: "early", date: lower.addingTimeInterval(-1), metrics: sample),
            record(session: "mine", prompt: "late", date: upper.addingTimeInterval(1), metrics: sample),
        ]
        let report = TurnUsageLedger.report(records: matching + other, routes: [matching[0].route],
                                            since: lower, through: upper, calendar: utc)
        XCTAssertEqual(report.days.map(\.day), [day(2026, 12, 3, hour: 0), day(2026, 12, 2, hour: 0)])
        XCTAssertEqual(report.days, TurnUsageLedger.dailySummaries(records: matching, calendar: utc))
        let model = try XCTUnwrap(report.models.first)
        XCTAssertEqual(report.models.count, 1)
        XCTAssertEqual(model.metrics.turns, 2)
        XCTAssertEqual(model.metrics.outputTokens, 40)
        XCTAssertEqual(model.metrics.outputMeasuredTurns, 2)
        XCTAssertEqual(model.metrics.generationRateMeasuredTurns, 2)
        let empty = TurnUsageLedger.report(records: matching, routes: [], calendar: utc)
        XCTAssertTrue(empty.days.isEmpty)
        XCTAssertTrue(empty.models.isEmpty)
    }

    func testTurnDurationAveragesOnlyRecordedTimes() throws {
        let date = day(2026, 12, 2)
        let sample = try metrics(output: 12)
        var short = record(prompt: "short", date: date, metrics: sample)
        var long = record(prompt: "long", date: date, metrics: sample)
        var unreported = record(prompt: "unreported", date: date, metrics: sample)
        short.elapsedMs = 500
        long.elapsedMs = 2_000
        unreported.elapsedMs = nil

        let report = TurnUsageLedger.report(records: [short, long, unreported], calendar: utc)
        let dayMetrics = try XCTUnwrap(report.days.first?.metrics)
        XCTAssertEqual(report.models.first?.metrics, dayMetrics)
        XCTAssertEqual(dayMetrics.turns, 3)
        XCTAssertEqual(dayMetrics.meanElapsedMs, 1_250)
        XCTAssertEqual(dayMetrics.elapsedMeasuredTurns, 2)
        XCTAssertNil(TurnUsageLedger.report(records: [unreported], calendar: utc).models.first?.metrics.meanElapsedMs)
    }

    func testReportGroupsOnlyMatchingReportedModelIdentities() throws {
        let date = day(2026, 12, 2)
        func row(
            _ prompt: String, engine: String = "mcode", model: String?, provider: String?,
            sample: AcpTurnMetrics
        ) -> TurnUsageRecord {
            var row = record(engine: engine, prompt: prompt, date: date, metrics: sample)
            row.model = model
            row.provider = provider
            return row
        }

        let fast = try metrics(input: 11, output: 30, rate: 30, firstText: 200)
        let slow = try metrics(output: 40, rate: 10, firstText: 400)
        let partial = try metrics(input: 0, rate: 999)
        let records = [
            row("p1", model: " Model ", provider: "Provider\n", sample: fast),
            row("p2", model: "Model", provider: "Provider", sample: slow),
            row("p3", model: "Model", provider: "Provider", sample: partial),
            row("p4", model: "Model", provider: "Other", sample: fast),
            row("p5", engine: "muse", model: "Model", provider: "Provider", sample: fast),
            row("p6", model: "Model", provider: " \t", sample: slow),
            row("p7", model: " \t", provider: "Provider", sample: fast),
            row("p8", model: nil, provider: " Provider ", sample: partial),
            row("p9", model: "model", provider: "Provider", sample: fast),
        ]
        let report = TurnUsageLedger.report(records: records, calendar: utc)
        XCTAssertEqual(report.models.count, 6)
        XCTAssertEqual(report.days.first?.metrics.turns, 9)
        XCTAssertEqual(report.models.reduce(0) { $0 + $1.metrics.turns }, 9)
        let comparison = try XCTUnwrap(report.models.first)
        XCTAssertEqual(comparison.id.engine, "mcode")
        XCTAssertEqual(comparison.id.model, "Model")
        XCTAssertEqual(comparison.id.provider, "Provider")
        XCTAssertEqual(comparison.metrics.turns, 3)
        XCTAssertEqual(comparison.metrics.inputTokens, 11)
        XCTAssertEqual(comparison.metrics.inputMeasuredTurns, 2)
        XCTAssertEqual(comparison.metrics.outputTokens, 70)
        XCTAssertEqual(comparison.metrics.outputMeasuredTurns, 2)
        XCTAssertEqual(comparison.metrics.meanOutputTokensPerSecond, 14)
        XCTAssertEqual(comparison.metrics.generationRateMeasuredTurns, 2)
        XCTAssertEqual(comparison.metrics.meanFirstVisibleTextMs, 300)
        XCTAssertEqual(comparison.metrics.firstVisibleTextMeasuredTurns, 2)
        XCTAssertTrue(report.models.contains { $0.id.model == "Model" && $0.id.provider == nil })
        XCTAssertTrue(report.models.contains { $0.id.model == nil && $0.id.provider == "Provider" && $0.metrics.turns == 2 })
    }

    func testTheLedgerKeepsOnlyTheNewestRowsPastItsCap() throws {
        let report = try metrics(output: 1)
        var json: String?
        for index in 0...(TurnUsageLedger.maxRecords + 4) {
            json = TurnUsageLedger.recording(
                record(prompt: "p\(index)", date: day(2026, 12, 2).addingTimeInterval(Double(index)), metrics: report),
                preferencesJSON: json
            )
        }
        let rows = TurnUsageLedger.records(preferencesJSON: json)
        XCTAssertEqual(rows.count, TurnUsageLedger.maxRecords)
        XCTAssertEqual(rows.first?.promptId, "p\(TurnUsageLedger.maxRecords + 4)")
    }
}
