import XCTest

/// The thread surfaces, exercised against a local stub sidecar.
///
/// The stub answers the sidecar's own routes (health, engines, sessions,
/// load, chat), so the app's real code path runs: the Workspace tab lists the
/// stub's threads, a thread replays the stub's history, and the find bar
/// highlights a match inside it.  Screenshots are kept as attachments named
/// `ios-<state>`, which is the visual evidence the review rules ask for.
final class ClutchThreadSurfaceUITests: XCTestCase {
    private var app: XCUIApplication!
    private var stub: StubSidecar!

    override func setUpWithError() throws {
        continueAfterFailure = false
        stub = try StubSidecar()
        try stub.start()
        app = XCUIApplication()
        app.launchArguments = ["-ClutchResetHosts"]
    }

    override func tearDownWithError() throws {
        stub?.stop()
        app = nil
        stub = nil
    }

    private func snap(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The on-screen tree, so a failure says what was actually there.
    private func dump(_ name: String) {
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name
        tree.lifetime = .keepAlways
        add(tree)
    }

    func testFindInThreadShowsMatches() throws {
        // The find bar opens with the query already in it: the simulator's
        // keyboard is not dependable in CI, and the point of this test is
        // the highlighted match, not the typing.
        app.launchArguments = ["-ClutchResetHosts", "-ClutchShowFind", "1", "-ClutchFindText", "login"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Pair With Clutch"].waitForExistence(timeout: 30))

        // Pair with the stub: the chat token is what the sidecar expects, and
        // the chat port is where the stub listens.
        let link = try XCTUnwrap(URL(string:
            "clutch://pair?h=127.0.0.1&tls=0&kind=mcode&chat=\(StubSidecar.chatToken)&chatPort=\(stub.port)"))
        app.open(link)

        // The home list is the root surface; the thread list needs no tab
        // tap anymore.
        //
        // The row is waited for before the capture, because a picture of a
        // list that has not loaded yet is a picture of a spinner, and the
        // assertion on that capture has to be about the surface the
        // capture is meant to show.
        //
        // The row is a selection-driven List row whose combined element
        // carries the thread's name and button semantics, so the query
        // targets that element, not a bare text.
        let thread = app.buttons["Thread, Fix The Login Redirect"].firstMatch
        if !thread.waitForExistence(timeout: 30) {
            snap("ios-workspace-threads-missing")
            dump("ios-workspace-threads-tree")
            XCTFail("the stub's thread did not appear in the Workspace tab")
            return
        }
        snap("ios-workspace-threads")
        assertSnapshot(
            "ios-workspace-threads",
            of: app.windows.firstMatch,
            expects: ["Fix The Login Redirect"]
        )

        thread.tap()

        // The thread replays the stub's history, so the reply is waited for
        // before the capture:  a picture of a thread that has not replayed
        // yet is a picture of an empty surface, and the assertion on that
        // capture has to be about the surface the capture is meant to show.
        let reply = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "The redirect now points"))
            .firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 30))
        snap("ios-thread-open")
        assertSnapshot(
            "ios-thread-open",
            of: app.windows.firstMatch,
            expects: ["The redirect now points"]
        )

        // The find bar is open with the query in it, and the position label
        // ("1 of 1") is the bar's own feedback that the search ran and can
        // be navigated.  Only one stub message mentions "login", so the
        // position is exactly one.
        XCTAssertTrue(app.staticTexts["1 of 1"].waitForExistence(timeout: 30))
        snap("ios-find-match")
        assertSnapshot(
            "ios-find-match",
            of: app.windows.firstMatch,
            expects: ["1 of 1"]
        )
    }

    func testProjectCombinesThreadsFromDifferentHostsAndCodingTools() throws {
        let mac = StubSidecar(projectEngine: "mcode")
        let server = StubSidecar(projectEngine: "muse")
        try mac.start()
        defer { mac.stop() }
        try server.start()
        defer { server.stop() }

        func tap(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
            let control = app.descendants(matching: .any).matching(identifier: label).firstMatch
            guard control.waitForExistence(timeout: 20) else {
                dump("ios-project-missing-" + label)
                XCTFail(label, file: file, line: line)
                return
            }
            control.tap()
        }

        /// Asserts that the output-token metric reads the expected number.
        ///
        /// The metric is recomputed after every filter change, and the
        /// recomputation is asynchronous:  the screen shows the old
        /// number until the new one arrives.  A single evaluation of the
        /// predicate can therefore be true a moment before the screen
        /// catches up, and on a loaded runner one evaluation of the
        /// predicate costs several seconds on its own, because every
        /// check re-reads the whole element tree.
        ///
        /// The wait is long enough for that cost and for the new number
        /// to arrive, and the failure says which of the two things went
        /// wrong:  a number that never came, or a number that came after
        /// the wait was over.
        func assertOutput(
            _ expected: String,
            timeout: TimeInterval = 30,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let metric = app.descendants(matching: .any).matching(identifier: "clutch-project-usage-output").firstMatch
            let expectedValue = NSPredicate(format: "exists == true AND value == %@", expected)
            let expectation = XCTNSPredicateExpectation(predicate: expectedValue, object: metric)
            guard XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed else {
                snap("ios-project-usage-output-mismatch")
                dump("ios-project-usage-output-tree")
                let actual = metric.exists ? (metric.value as? String ?? metric.label) : "missing"
                if actual == expected {
                    // The number is the one that was asked for, so the
                    // screen did settle on it:  it simply took longer
                    // than the wait allowed.  Saying so is the difference
                    // between a slow runner and a wrong number.
                    XCTFail(
                        "The output tokens read \(expected), but only after the wait of \(Int(timeout)) seconds was over.",
                        file: file,
                        line: line
                    )
                } else {
                    XCTFail("Expected \(expected) output tokens, found \(actual).", file: file, line: line)
                }
                return
            }
        }

        func pair(_ host: StubSidecar, name: String) throws {
            let link = try XCTUnwrap(URL(string:
                "clutch://pair?h=127.0.0.1&tls=0&kind=mcode&name=\(name)&chat=\(StubSidecar.chatToken)&chatPort=\(host.port)"))
            app.open(link)
            XCTAssertTrue(app.buttons["Host: \(name)"].firstMatch.waitForExistence(timeout: 20))
        }

        func back(from title: String) {
            let bar = app.navigationBars[title]
            XCTAssertTrue(bar.waitForExistence(timeout: 20))
            bar.buttons.firstMatch.tap()
        }

        // Opening a second deep link can launch a new app process. A unique
        // suite starts clean without wiping the first pairing on relaunch.
        app.launchArguments = ["-ClutchDefaultsSuite", "codes.clutch.uitest.projects.\(UUID().uuidString)"]
        app.launch()
        try pair(mac, name: "FixtureMac")
        try pair(server, name: "FixtureServer")
        tap("clutch-projects")
        tap("clutch-projects-create")
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        field.typeText("Mixed Fleet \(UUID().uuidString.prefix(6))")
        tap("Create")

        tap("clutch-project-add-threads")
        XCTAssertTrue(app.navigationBars["Choose A Host"].waitForExistence(timeout: 20))
        tap("clutch-project-host-FixtureMac")
        tap("clutch-project-add-mcode-same")
        back(from: "FixtureMac")
        tap("clutch-project-host-FixtureServer")
        tap("clutch-project-add-muse-same")
        tap("Load More Threads")
        tap("clutch-project-add-muse-older")
        back(from: "FixtureServer")
        back(from: "Choose A Host")

        XCTAssertTrue(app.staticTexts["FixtureMac · MiniMax Code"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["FixtureServer · Muse Code"].exists)
        snap("ios-cross-host-project")

        tap("clutch-project-usage")
        XCTAssertTrue(app.navigationBars["Project Usage"].waitForExistence(timeout: 20))
        assertOutput("175")
        tap("clutch-project-usage-thread")
        tap("Older Muse Thread · FixtureServer · Muse Code")
        assertOutput("55")
        snap("ios-project-single-thread-usage")
        tap("clutch-project-usage-thread")
        tap("All Threads")
        assertOutput("175")
        tap("clutch-project-usage-activity")
        tap("Last 7 Days")
        assertOutput("120")
        tap("clutch-project-usage-tool")
        tap("MiniMax Code")
        assertOutput("Unavailable")
        tap("clutch-project-usage-tool")
        tap("Muse Code")
        assertOutput("120")
        tap("clutch-project-usage-activity")
        tap("All Dates")
        assertOutput("175")
        snap("ios-project-usage")
        let historyHeading = app.descendants(matching: .any)
            .matching(identifier: "clutch-project-turn-history").firstMatch
        for _ in 0..<5 where !historyHeading.isHittable {
            app.swipeUp()
        }
        guard historyHeading.exists else {
            snap("ios-project-turn-history-missing")
            dump("ios-project-turn-history-tree")
            return XCTFail("Project Usage should expose the device’s turn history")
        }
        XCTAssertTrue(app.staticTexts["No Recorded Turns In This Selection"].exists)
        snap("ios-project-turn-history")
        back(from: "Project Usage")

        let permissionMonitor = addUIInterruptionMonitor(withDescription: "Turn Notification Permission") { alert in
            let title = alert.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "send you notifications")).firstMatch
            let deny = alert.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", "Don’t Allow", "Don't Allow")).firstMatch
            guard title.exists, deny.exists else { return false }
            deny.tap()
            return true
        }
        defer { removeUIInterruptionMonitor(permissionMonitor) }

        func recordTurn(engine: String) {
            tap("clutch-project-member-\(engine)-same")
            XCTAssertTrue(app.staticTexts["Preview from \(engine)"].waitForExistence(timeout: 20))
            tap("Resume This Thread")
            let composer = app.descendants(matching: .any)
                .matching(identifier: "clutch-thread-draft").firstMatch
            let send = app.buttons["Send Message"]
            XCTAssertTrue(composer.waitForExistence(timeout: 20))
            let composerReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: composer)
            XCTAssertEqual(XCTWaiter.wait(for: [composerReady], timeout: 20), .completed)
            composer.tap()
            composer.typeText("Measure this fixture")
            XCTAssertTrue(send.isEnabled)
            send.tap()
            let response = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "Measured fixture \(engine).")).firstMatch
            XCTAssertTrue(response.waitForExistence(timeout: 20))
            XCTAssertTrue(send.waitForExistence(timeout: 20))
            back(from: "Thread \(engine)")
            XCTAssertTrue(app.buttons["Resume This Thread"].firstMatch.waitForExistence(timeout: 20))
            back(from: "Thread \(engine)")
            XCTAssertTrue(app.buttons["clutch-project-member-\(engine)-same"].firstMatch.waitForExistence(timeout: 20))
        }
        recordTurn(engine: "mcode")
        recordTurn(engine: "mcode")
        recordTurn(engine: "muse")
        tap("clutch-project-usage")
        XCTAssertTrue(app.navigationBars["Project Usage"].waitForExistence(timeout: 20))

        func expectModel(provider: String, rate: String) {
            let row = app.descendants(matching: .any).matching(identifier: "clutch-project-model-row")
                .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", provider, provider))
                .firstMatch
            for _ in 0..<6 where !row.isHittable { app.swipeUp() }
            guard row.exists else {
                dump("ios-project-model-comparison-tree")
                XCTFail("Expected a row for \(provider)")
                return
            }
            let announced = row.label + " " + (row.value as? String ?? "")
            XCTAssertTrue(announced.contains("fixture-model"))
            XCTAssertTrue(announced.contains(rate), announced)
            XCTAssertTrue(announced.contains("Average Turn Duration"), announced)
            XCTAssertTrue(announced.contains("2.7 s"), announced)
            if provider == "fixture-mcode" {
                XCTAssertTrue(announced.contains("Median Time To First Text"), announced)
                XCTAssertTrue(announced.contains("300 ms"), announced)
                XCTAssertFalse(announced.contains("P95"), announced)
            }
        }
        expectModel(provider: "fixture-mcode", rate: "40 tok/s")
        expectModel(provider: "fixture-muse", rate: "25 tok/s")
        snap("ios-project-model-comparison")
        back(from: "Project Usage")

        tap("clutch-project-member-muse-older")
        XCTAssertTrue(app.staticTexts["Older preview from muse"].waitForExistence(timeout: 20))
    }
}
