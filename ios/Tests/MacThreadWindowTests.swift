import XCTest
@testable import Clutch

final class MacThreadWindowRequestTests: XCTestCase {
    func testWindowRequestRoundTripsHostEngineAndOptionalThreadIdentity() throws {
        let request = MacThreadWindowRequest(
            windowID: UUID(uuidString: "1391DD58-5A73-46D2-9E26-38B42EF12345")!,
            hostID: UUID(uuidString: "92CECF14-FDB9-4D43-BA9A-0CE5B0946A3D")!,
            engineID: "muse",
            sessionID: "remote-session-7",
            cwd: "/srv/work/tree",
            title: "Review the migration"
        )
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(MacThreadWindowRequest.self, from: data), request)

        let newThread = MacThreadWindowRequest(hostID: request.hostID, engineID: request.engineID, cwd: request.cwd)
        XCTAssertNotEqual(newThread.windowID, request.windowID)
        XCTAssertNil(newThread.sessionID)
        XCTAssertNil(newThread.title)
    }

    func testPreviewUsesItsCwdOrMatchingSidebarTargetFallback() {
        XCTAssertEqual(
            MacThreadPreviewWorkspace.cwd(
                previewCwd: nil,
                previewSessionID: "session-a",
                targetSessionID: "session-a",
                targetCwd: "/srv/work/a"
            ),
            "/srv/work/a"
        )
        XCTAssertEqual(
            MacThreadPreviewWorkspace.cwd(
                previewCwd: "/srv/work/preview",
                previewSessionID: "session-a",
                targetSessionID: "session-a",
                targetCwd: "/srv/work/a"
            ),
            "/srv/work/preview"
        )
        XCTAssertNil(
            MacThreadPreviewWorkspace.cwd(
                previewCwd: nil,
                previewSessionID: "session-a",
                targetSessionID: "session-b",
                targetCwd: "/srv/work/b"
            )
        )
        XCTAssertEqual(
            MacThreadPreviewWorkspace.cwd(
                previewCwd: "  ",
                previewSessionID: "session-a",
                targetSessionID: "session-a",
                targetCwd: "/srv/work/a"
            ),
            "/srv/work/a"
        )
    }

    func testFolderChoicesIncludeAncestorFoldersAndHideFilesystemRoot() {
        XCTAssertEqual(
            MacThreadFolderScope.folderOptions(from: ["/srv/work/clutch", "/srv/work/other"]),
            ["/srv", "/srv/work", "/srv/work/clutch", "/srv/work/other"]
        )
        XCTAssertEqual(MacThreadFolderScope.folderOptions(from: []), [])
    }

    func testLoadMoreLimitsGrowByOneHundredAndStopAtOneThousand() {
        XCTAssertEqual(MacThreadFolderScope.nextLimit(after: 100), 200)
        XCTAssertEqual(MacThreadFolderScope.nextLimit(after: 950), 1000)
        XCTAssertNil(MacThreadFolderScope.nextLimit(after: 1000))
    }
}

@MainActor
final class MacRunningSessionRegistryTests: XCTestCase {
    func testClaimsAreExclusivePerHostEngineAndSessionUntilOwnerReleases() {
        let registry = MacRunningSessionRegistry()
        let firstOwner = UUID()
        let secondOwner = UUID()
        let host = UUID()

        XCTAssertTrue(registry.claim(hostID: host, engineID: "muse", sessionID: "thread-1", owner: firstOwner))
        XCTAssertTrue(registry.isRunning(hostID: host, engineID: "muse", sessionID: "thread-1"))
        XCTAssertFalse(registry.claim(hostID: host, engineID: "muse", sessionID: "thread-1", owner: secondOwner))
        XCTAssertTrue(registry.claim(hostID: host, engineID: "muse", sessionID: "thread-2", owner: secondOwner))
        XCTAssertTrue(registry.claim(hostID: UUID(), engineID: "muse", sessionID: "thread-1", owner: secondOwner))
        XCTAssertTrue(registry.claim(hostID: host, engineID: "minimax", sessionID: "thread-1", owner: secondOwner))

        registry.release(owner: firstOwner)
        XCTAssertFalse(registry.isRunning(hostID: host, engineID: "muse", sessionID: "thread-1"))
        XCTAssertTrue(registry.isRunning(hostID: host, engineID: "muse", sessionID: "thread-2"))
    }
}

final class MacHostWatchTests: XCTestCase {
    func testProbeAnswersBecomeHealth() {
        XCTAssertEqual(MacHostHealth(probe: .serving), .reachable)
        XCTAssertEqual(MacHostHealth(probe: .needsPairing), .needsPairing)
        XCTAssertEqual(MacHostHealth(probe: .notServing), .notServing)
        XCTAssertEqual(MacHostHealth(probe: .silent), .unreachable)
        XCTAssertEqual(MacHostHealth(probe: .notAsked), .unknown)
    }

    func testHealthDrawsOnlyTheStatusItHasEarned() {
        XCTAssertEqual(MacHostHealth.unknown.pickerStatus, .unknown)
        XCTAssertEqual(MacHostHealth.reachable.pickerStatus, .online)
        XCTAssertEqual(MacHostHealth.needsPairing.pickerStatus, .needsPairing)
        XCTAssertEqual(MacHostHealth.notServing.pickerStatus, .notClutch)
        XCTAssertEqual(MacHostHealth.unreachable.pickerStatus, .offline)
    }

    func testAHostThatAnsweredIsProbedSlowlyAndOneThatDidNotIsProbedSoon() {
        XCTAssertEqual(MacHostWatch(hostID: UUID(), health: .reachable).probeInterval, 30)
        XCTAssertEqual(MacHostWatch(hostID: UUID(), health: .unknown).probeInterval, 5)
        XCTAssertEqual(MacHostWatch(hostID: UUID(), health: .needsPairing).probeInterval, 5)
        XCTAssertEqual(MacHostWatch(hostID: UUID(), health: .notServing).probeInterval, 5)
        XCTAssertEqual(MacHostWatch(hostID: UUID(), health: .unreachable).probeInterval, 5)
    }

    func testTheNextProbeCountsFromTheLastAnswer() {
        let host = UUID()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let neverAsked = MacHostWatch(hostID: host)
        XCTAssertEqual(neverAsked.nextProbeDelay(from: start), MacHostWatch.failingInterval)

        let answered = neverAsked.recording(.reachable, for: host, at: start)
        XCTAssertEqual(answered.nextProbeDelay(from: start), 30)
        XCTAssertEqual(answered.nextProbeDelay(from: start.addingTimeInterval(28)), 2, accuracy: 0.001)
        XCTAssertEqual(answered.nextProbeDelay(from: start.addingTimeInterval(45)), 0, accuracy: 0.001)
    }

    func testActivationBurstsAreOneRead() {
        let start = Date(timeIntervalSince1970: 2_000_000)
        let fresh = MacHostWatch(hostID: UUID())
        XCTAssertTrue(fresh.mayRefresh(at: start))
        let read = fresh.recordingRefresh(at: start)
        XCTAssertFalse(read.mayRefresh(at: start.addingTimeInterval(1)))
        XCTAssertFalse(read.mayRefresh(at: start.addingTimeInterval(1.9)))
        XCTAssertTrue(read.mayRefresh(at: start.addingTimeInterval(2)))
    }

    func testTheHealthOfAnotherHostIsUnknown() {
        let host = UUID()
        let other = UUID()
        let watch = MacHostWatch().recording(.reachable, for: host, at: Date())
        XCTAssertTrue(watch.describes(host))
        XCTAssertFalse(watch.describes(other))
        XCTAssertEqual(watch.health(of: host), .reachable)
        XCTAssertEqual(watch.health(of: other), .unknown)
    }

    func testRecordingKeepsTheHostAndTheAnswer() {
        let host = UUID()
        let when = Date(timeIntervalSince1970: 3_000_000)
        let watch = MacHostWatch(hostID: host, health: .unknown, lastRefresh: when)
            .recording(.unreachable, for: host, at: when.addingTimeInterval(1))
        XCTAssertEqual(watch.hostID, host)
        XCTAssertEqual(watch.health, .unreachable)
        XCTAssertEqual(watch.lastProbe, when.addingTimeInterval(1))
        XCTAssertEqual(watch.lastRefresh, when)
    }

    func testAReadOfTheHostKeepsTheHealthItAlreadyHas() {
        let host = UUID()
        let when = Date(timeIntervalSince1970: 4_000_000)
        let watch = MacHostWatch()
            .recording(.reachable, for: host, at: when)
            .recordingRefresh(at: when.addingTimeInterval(10))
        XCTAssertEqual(watch.health, .reachable)
        XCTAssertEqual(watch.lastProbe, when)
        XCTAssertEqual(watch.lastRefresh, when.addingTimeInterval(10))
    }
}
