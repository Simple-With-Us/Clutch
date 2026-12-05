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
        XCTAssertEqual(days.first?.turns, 4)
        XCTAssertEqual(days.first?.inputTokens, 400)
        XCTAssertEqual(days.first?.outputTokens, 400)
        // The two usable turns generated 400 tokens in 10 + 15 seconds.
        XCTAssertEqual(days.first?.meanOutputTokensPerSecond ?? 0, 16, accuracy: 0.001)
        XCTAssertEqual(days.first?.inputMeasuredTurns, 2)
        XCTAssertEqual(days.first?.outputMeasuredTurns, 3)
        XCTAssertEqual(days.first?.generationRateMeasuredTurns, 2)
        XCTAssertEqual(days.first?.firstVisibleTextMeasuredTurns, 2)
        XCTAssertEqual(days.first?.meanFirstVisibleTextMs, 2000)
        XCTAssertNil(days.last?.inputTokens)
        XCTAssertEqual(days.last?.outputTokens, 40)
        XCTAssertNil(days.last?.meanOutputTokensPerSecond)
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
        XCTAssertEqual(days.first?.outputTokens, 10)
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
        XCTAssertEqual(summary.turns, 2)
        XCTAssertEqual(summary.inputTokens, Decimal(Int.max) * 2)
        XCTAssertEqual(summary.outputTokens, Decimal(Int.max) * 2)
        XCTAssertEqual(summary.meanFirstVisibleTextMs, .max)
        XCTAssertNil(summary.meanOutputTokensPerSecond)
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
