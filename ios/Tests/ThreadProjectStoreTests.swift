import XCTest
@testable import Clutch

final class ThreadProjectStoreTests: XCTestCase {
    @MainActor
    func testSameSessionIDIsIndependentAcrossToolsAndHosts() throws {
        let suite = "codes.clutch.tests.projects.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ThreadProjectStore(defaults: defaults)
        let id = try XCTUnwrap(store.create(name: "  Fleet  "))
        let macID = UUID()
        let linuxID = UUID()
        let muse = ProjectThread(hostID: macID, hostName: "Mac", engineID: "muse",
                                 session: AcpSessionInfo(sessionId: "same", cwd: "/Mac/Repo", title: "Muse"))
        let miniMax = ProjectThread(hostID: macID, hostName: "Mac", engineID: "mcode",
                                    session: AcpSessionInfo(sessionId: "same", cwd: "/Mac/Second"))
        let server = ProjectThread(hostID: linuxID, hostName: "Linux", engineID: "muse",
                                   session: AcpSessionInfo(sessionId: "same", cwd: "/server/Repo"))

        for thread in [muse, miniMax, server, muse] { store.add(thread, to: id) }

        let restored = ThreadProjectStore(defaults: defaults)
        XCTAssertEqual(restored.projects.first?.name, "Fleet")
        XCTAssertEqual(restored.projects.first?.threads, [muse, miniMax, server])
        XCTAssertEqual(restored.projects.first?.threads.map { $0.session.cwd }, ["/Mac/Repo", "/Mac/Second", "/server/Repo"])
        XCTAssertEqual(restored.projects.first?.threads.map { $0.id.engineID }, ["muse", "mcode", "muse"])
        restored.remove(miniMax.id, from: id)
        XCTAssertEqual(ThreadProjectStore(defaults: defaults).projects.first?.threads, [muse, server])
    }

    func testOpeningRequiresTheExactPairedHost() throws {
        let origin = try XCTUnwrap(URL(string: "https://localhost"))
        let original = ClutchHost(name: "Original", origin: origin)
        let other = ClutchHost(name: "Original", origin: origin)
        let ref = ProjectThread(hostID: original.id, hostName: original.name, engineID: "muse",
                                session: AcpSessionInfo(sessionId: "thread"))
        XCTAssertNil(ref.pairedHost(in: [other]))
        XCTAssertEqual(ref.pairedHost(in: [other, original])?.id, original.id)
        XCTAssertEqual(ref.session.sessionId, "thread")
    }

    @MainActor
    func testRenamePersistsWithMembershipAndPinAndRollsBackOnFailure() throws {
        struct EncodingUnavailable: Error {}
        let suite = "codes.clutch.tests.projects.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ThreadProjectStore(defaults: defaults)
        let id = try XCTUnwrap(store.create(name: "Fleet"))
        let thread = ProjectThread(hostID: UUID(), hostName: "Mac", engineID: "muse",
                                   session: AcpSessionInfo(sessionId: "kept"))
        XCTAssertTrue(store.add(thread, to: id))
        XCTAssertTrue(store.togglePin(id))
        XCTAssertFalse(store.rename(projectID: id, name: " \n "))
        XCTAssertFalse(store.rename(projectID: UUID(), name: "Missing"))
        XCTAssertTrue(store.rename(projectID: id, name: "  Delivery  "))

        let unchanged = ThreadProject(id: id, name: "Delivery", threads: [thread], pinned: true)
        let failed = ThreadProjectStore(defaults: defaults) { _ in throw EncodingUnavailable() }
        XCTAssertEqual(failed.pinnedProjects, [unchanged])
        XCTAssertFalse(failed.rename(projectID: id, name: "Unavailable"))
        XCTAssertTrue(failed.storageError)
        XCTAssertEqual(failed.projects, [unchanged])
        XCTAssertEqual(ThreadProjectStore(defaults: defaults).projects, [unchanged])
    }

    @MainActor
    func testUnreadableStoreDoesNotOverwriteSavedProjects() throws {
        let suite = "codes.clutch.tests.projects.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = Data("not-json".utf8)
        defaults.set(data, forKey: ThreadProjectStore.storageKey)
        let store = ThreadProjectStore(defaults: defaults)
        XCTAssertTrue(store.storageError)
        XCTAssertNil(store.create(name: "New"))
        XCTAssertEqual(defaults.data(forKey: ThreadProjectStore.storageKey), data)
    }

    @MainActor
    func testMembershipWriteFailureDoesNotChangeStoredOrVisibleReferences() throws {
        struct EncodingUnavailable: Error {}
        let suite = "codes.clutch.tests.projects.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = ThreadProjectStore(defaults: defaults)
        let projectID = try XCTUnwrap(first.create(name: "Fleet"))
        let hostID = UUID()
        let existing = ProjectThread(hostID: hostID, hostName: "Mac", engineID: "muse",
                                     session: AcpSessionInfo(sessionId: "kept"))
        let extra = ProjectThread(hostID: hostID, hostName: "Mac", engineID: "muse",
                                  session: AcpSessionInfo(sessionId: "new"))
        XCTAssertTrue(first.add(existing, to: projectID))
        var encodeAttempts = 0
        let failed = ThreadProjectStore(defaults: defaults) { _ in
            encodeAttempts += 1
            throw EncodingUnavailable()
        }
        XCTAssertFalse(failed.storageError)
        XCTAssertFalse(failed.add(extra, to: projectID))
        XCTAssertTrue(failed.storageError)
        XCTAssertNil(failed.create(name: "Blocked"))
        XCTAssertFalse(failed.remove(existing.id, from: projectID))
        XCTAssertEqual(encodeAttempts, 1)
        XCTAssertEqual(failed.projects.first?.threads, [existing])
        XCTAssertEqual(ThreadProjectStore(defaults: defaults).projects.first?.threads, [existing])
    }

    func testInvalidSessionPagesDoNotLookLikeCompleteEmptyLists() throws {
        XCTAssertThrowsError(try SessionsClient.decodeSessionList(Data("{".utf8), limit: 100))
        XCTAssertThrowsError(try SessionsClient.decodeSessionList(Data(#"{"sessions":42}"#.utf8), limit: 100))
        let empty = try SessionsClient.decodeSessionList(Data(#"{"sessions":[]}"#.utf8), limit: 100)
        XCTAssertTrue(empty.sessions.isEmpty)
        XCTAssertFalse(empty.hasMore)
    }

    func testWidePagePreservesExistingRowsAndSortsNewArrivalsFirst() {
        let previous = AcpSessionInfo(sessionId: "current", title: "Before", updatedAt: "2026-11-25T12:00:00Z")
        let current = AcpSessionInfo(sessionId: "current", title: "After", updatedAt: "2026-11-25T12:00:00Z")
        let newest = AcpSessionInfo(sessionId: "new", updatedAt: "2026-11-25T12:01:00Z")
        let older = AcpSessionInfo(sessionId: "old", updatedAt: "2026-11-25T11:00:00Z")
        let page = SessionsClient.SessionListPage(sessions: [current, newest], hasMore: true, limit: 300)
        XCTAssertEqual(page.merging(into: [previous, older]), [newest, current, older])
    }
}

final class ProjectUsageReportTests: XCTestCase {
    func testTotalsKeepRoutesIndependentAndRespectUsageFlags() throws {
        let mac = ProjectUsageReport.Route(hostID: UUID(), engine: "muse")
        let linux = ProjectUsageReport.Route(hostID: UUID(), engine: "muse")
        let otherEngine = ProjectUsageReport.Route(hostID: mac.hostID, engine: "mcode")
        let complete = try JSONDecoder().decode(AcpSessionInfo.self, from: Data("""
        {"sessionId":"same","usage":{"inputTokens":\(Int.max),"outputTokens":0,
          "totalTokens":0,"basis":"session-totals","totalsComplete":true}}
        """.utf8))
        let partial = AcpSessionInfo(sessionId: "same", usage: AcpSessionUsage(
            inputTokens: Int.max, outputTokens: 22, basis: "session-totals",
            totalsComplete: false, outputTokensReported: false
        ))
        let latestResponse = AcpSessionInfo(sessionId: "same", usage: AcpSessionUsage(
            inputTokens: 50, outputTokens: 50, basis: "latest-response",
            totalsComplete: true, inputTokensReported: true, outputTokensReported: true
        ))
        let malformed = AcpSessionInfo(sessionId: "malformed", usage: AcpSessionUsage(
            inputTokens: -5, outputTokens: 0, basis: "session-totals",
            totalsComplete: true, inputTokensReported: true, outputTokensReported: false
        ))
        let macThread = thread(for: complete, route: mac)
        let report = ProjectUsageReport(
            threads: [macThread, macThread, thread(for: partial, route: linux),
                      thread(for: latestResponse, route: otherEngine), thread(for: malformed, route: mac)],
            snapshots: [
                .init(route: mac, hostName: "New Name", sessions: [complete, complete, malformed], availability: .loaded),
                .init(route: linux, hostName: "Linux", sessions: [partial], availability: .loaded),
                .init(route: otherEngine, hostName: "Mac", sessions: [latestResponse], availability: .loaded),
            ]
        )

        XCTAssertEqual(report.eligibleCount, 4)
        XCTAssertEqual(report.foundCount, 4)
        XCTAssertEqual(report.entries.map(\.inputTokens), [Int.max, Int.max, nil, nil])
        XCTAssertEqual(report.entries.map(\.outputTokens), [0, nil, nil, nil])
        XCTAssertEqual(report.entries.first?.hostName, "New Name")
        XCTAssertEqual(report.input, .init(total: Decimal(Int.max) * 2, reported: 2, complete: 1))
        XCTAssertEqual(report.output, .init(total: 0, reported: 1, complete: 1))
        let macEntry = try XCTUnwrap(report.entries.first)
        XCTAssertEqual(ProjectUsageReport.totals(for: [macEntry, macEntry]).input.total, Decimal(Int.max))
        XCTAssertNil(ProjectUsageReport.totals(for: []).input.total)
    }

    func testDateWindowsKeepLifetimeTotalsAndReportUndatedMembership() throws {
        let local = ProjectUsageReport.Route(hostID: UUID(), engine: "muse")
        let offline = ProjectUsageReport.Route(hostID: UUID(), engine: "muse")
        let unpaired = ProjectUsageReport.Route(hostID: UUID(), engine: "muse")
        let otherEngine = ProjectUsageReport.Route(hostID: local.hostID, engine: "mcode")
        let now = try XCTUnwrap(AcpSessionInfo.updatedDate("2026-11-05T15:00:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Chicago"))
        let sessions = [
            // The fall clock change makes the 7-day boundary 169 hours earlier.
            AcpSessionInfo(sessionId: "week", updatedAt: "2026-10-29T14:00:00.000Z",
                           usage: AcpSessionUsage(inputTokens: 120, basis: "session-totals",
                                                  totalsComplete: true, inputTokensReported: true)),
            AcpSessionInfo(sessionId: "before-week", updatedAt: "2026-10-29T13:59:59Z"),
            AcpSessionInfo(sessionId: "month", updatedAt: "2026-10-06T14:00:00Z"),
            AcpSessionInfo(sessionId: "before-month", updatedAt: "2026-10-06T13:59:59Z"),
            AcpSessionInfo(sessionId: "now", updatedAt: "2026-11-05T15:00:00Z"),
            AcpSessionInfo(sessionId: "future", updatedAt: "2026-11-05T15:00:01Z"),
            AcpSessionInfo(sessionId: "invalid", updatedAt: "unknown"),
            AcpSessionInfo(sessionId: "undated"),
        ]
        let missing = AcpSessionInfo(sessionId: "missing")
        let threads = (sessions + [missing]).map { thread(for: $0, route: local) } + [
            thread(for: sessions[0], route: offline),
            thread(for: sessions[0], route: unpaired),
            thread(for: sessions[0], route: otherEngine),
        ]
        let snapshots: [ProjectUsageReport.HostSnapshot] = [
            .init(route: local, hostName: "Online", sessions: sessions, availability: .loaded),
            .init(route: offline, hostName: "Offline", sessions: [sessions[0]], availability: .failed),
            .init(route: otherEngine, hostName: "Online", sessions: [sessions[0]], availability: .loaded),
        ]

        let all = ProjectUsageReport(threads: threads, snapshots: snapshots, now: now, calendar: calendar)
        XCTAssertEqual(all.eligibleCount, 12)
        XCTAssertEqual(all.undatedCount, 2)
        XCTAssertEqual(all.foundCount, 9)
        XCTAssertEqual(all.unavailableCount, 3)
        XCTAssertEqual(all.entries.map(\.availability).suffix(4), [.loaded, .failed, .unpaired, .loaded])
        XCTAssertNil(all.entries.first { $0.route == offline }?.session)

        let week = ProjectUsageReport(threads: threads, snapshots: snapshots, engine: "muse",
                                      range: .last7, now: now, calendar: calendar)
        XCTAssertEqual(week.eligibleCount, 11)
        XCTAssertEqual(week.undatedCount, 2)
        XCTAssertEqual(week.foundCount, 8)
        XCTAssertEqual(week.unavailableCount, 3)
        XCTAssertEqual(week.entries.map(\.id.sessionID), ["week", "now"])
        XCTAssertEqual(week.input.total, 120)

        let month = ProjectUsageReport(threads: threads, snapshots: snapshots, engine: "muse",
                                       hostID: local.hostID, range: .last30, now: now, calendar: calendar)
        XCTAssertEqual(month.eligibleCount, 9)
        XCTAssertEqual(month.undatedCount, 2)
        XCTAssertEqual(month.foundCount, 8)
        XCTAssertEqual(month.unavailableCount, 1)
        XCTAssertEqual(month.entries.map(\.id.sessionID), ["week", "before-week", "month", "now"])
        XCTAssertEqual(month.input.total, 120)
    }

    private func thread(for session: AcpSessionInfo, route: ProjectUsageReport.Route) -> ProjectThread {
        ProjectThread(hostID: route.hostID, hostName: "Saved Host", engineID: route.engine, session: session)
    }
}
