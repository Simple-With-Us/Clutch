import XCTest
@testable import Clutch

final class CronModelsTests: XCTestCase {
    func testDecodesACronList() throws {
        let payload = """
        {"crons":[
          {"id":"a1","sessionId":"sess-1","kind":"after","prompt":"water plants","scheduledAt":"2026-11-26T13:00:00.000Z","afterSeconds":600,"state":"scheduled","deliveryMode":"session-local"},
          {"id":"b2","sessionId":"sess-2","kind":"every","prompt":"standup notes","scheduledAt":"2026-11-26T11:00:00.000Z","everySeconds":3600,"state":"overdue","deliveryMode":"session-local"}
        ]}
        """
        let list = try JSONDecoder().decode(CronList.self, from: Data(payload.utf8))
        XCTAssertEqual(list.crons.count, 2)
        XCTAssertEqual(list.crons[0].ruleLabel, "In 10 min")
        XCTAssertEqual(list.crons[1].ruleLabel, "Every 1 hr")
        XCTAssertEqual(list.crons[1].state, "overdue")
        XCTAssertNotNil(list.crons[0].scheduledDate)
    }

    func testOverdueLabelNamesHowStaleTheScheduleIs() throws {
        let cron = CronItem(
            id: "d4", sessionId: "sess-1", kind: "at", prompt: "call",
            scheduledAt: "2026-12-01T09:00:00.000Z", state: "overdue"
        )
        let due = try XCTUnwrap(cron.scheduledDate)
        XCTAssertEqual(cron.overdueLabel(now: due.addingTimeInterval(30)), "Overdue By Less Than A Minute")
        XCTAssertEqual(cron.overdueLabel(now: due.addingTimeInterval(45 * 60)), "Overdue By 45 min")
        XCTAssertEqual(cron.overdueLabel(now: due.addingTimeInterval(5 * 3600)), "Overdue By 5 hr")
        XCTAssertEqual(cron.overdueLabel(now: due.addingTimeInterval(2 * 86_400)), "Overdue By 2 d")
        XCTAssertNil(cron.overdueLabel(now: due.addingTimeInterval(-60)))

        let scheduled = CronItem(
            id: "e5", sessionId: "sess-1", kind: "at", prompt: "call",
            scheduledAt: "2026-12-01T09:00:00.000Z", state: "scheduled"
        )
        XCTAssertNil(scheduled.overdueLabel(now: due.addingTimeInterval(3600)))
    }

    func testAtRuleNamesTheInstant() {
        let cron = CronItem(
            id: "c3", sessionId: "sess-1", kind: "at", prompt: "call",
            scheduledAt: "2026-12-01T09:00:00.000Z", state: "scheduled"
        )
        XCTAssertTrue(cron.ruleLabel.contains("2026"))
        XCTAssertNotNil(cron.scheduledDate)
    }
}
