import XCTest

/// Offline Chat-tab run: pairs via a deep link (no web server needed) and
/// screenshots the tab.
///
/// The stub answers the sidecar's health route but not its CometChat config,
/// so the gate opens, the Chat surface draws, and the surface then reports
/// its own trouble instead of spinning.  The artifact proves the
/// CometChat-linked build launches, pairs, renders the thread surface, and
/// says what is wrong.
///
/// The second run pairs with a chat port nothing listens on.  There the gate
/// is closed, and the app draws the "Cannot Reach" card instead of asking a
/// host that is not there.  Screenshots are kept as attachments named
/// `ios-<state>`.
final class ClutchChatTabUITests: XCTestCase {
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

    func testChatTabShowsSetupStateWithoutCometChat() throws {
        app.launch()
        XCTAssertTrue(app.staticTexts["Pair With Clutch"].waitForExistence(timeout: 30))

        // The sidecar answers, so the gate opens and the home list draws;
        // the CometChat config is the thing it cannot get.
        let link = try XCTUnwrap(URL(string:
            "clutch://pair?host=127.0.0.1&port=3180&chat=\(StubSidecar.chatToken)&chatPort=\(stub.port)"))
        app.open(link)

        // The home list is the whole surface now; the quick conversation is
        // its last row rather than a tab.  The row is one combined element
        // with one name and one identifier, so the query finds that one
        // element instead of guessing between two answers to the same label.
        let quickChat = app.descendants(matching: .any)
            .matching(identifier: "quick-chat-row")
            .firstMatch
        XCTAssertTrue(quickChat.waitForExistence(timeout: 30))
        quickChat.tap()

        XCTAssertTrue(app.staticTexts["Chat Unavailable"].waitForExistence(timeout: 30))
        snap("ios-chat-unavailable")
        assertSnapshot(
            "ios-chat-unavailable",
            of: app.windows.firstMatch,
            expects: ["Chat Unavailable"]
        )
    }

    func testASidecarThatIsNotThereShowsTheGateCard() throws {
        app.launch()
        XCTAssertTrue(app.staticTexts["Pair With Clutch"].waitForExistence(timeout: 30))

        // Nothing listens on this port, so the gate stays closed.
        let link = try XCTUnwrap(URL(string:
            "clutch://pair?host=127.0.0.1&port=3180&chat=\(StubSidecar.chatToken)&chatPort=3811"))
        app.open(link)

        // The gate card overlays the home surface.  Its title is what says
        // the card is up, and its retry button carries an identifier of its
        // own, because the surface underneath has a retry button too and
        // the two must not be confused.
        let title = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Cannot Reach")
        ).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["host-gate-retry"].waitForExistence(timeout: 30))
        snap("ios-cannot-reach")
        assertSnapshot(
            "ios-cannot-reach",
            of: app.windows.firstMatch,
            expects: ["Cannot Reach"]
        )
    }

    func testQuickChatRestoresEachEnginesModelAndEffort() throws {
        stub.stop()
        stub = StubSidecar(modelChoiceFixture: true)
        try stub.start()
        let suite = "codes.clutch.uitest.engine-choices.\(UUID().uuidString)"
        app.launchArguments = ["-ClutchResetHosts", "-ClutchDefaultsSuite", suite]
        app.launch()
        XCTAssertTrue(app.staticTexts["Pair With Clutch"].waitForExistence(timeout: 30))
        let link = try XCTUnwrap(URL(string:
            "clutch://pair?host=127.0.0.1&port=3180&chat=\(StubSidecar.chatToken)&chatPort=\(stub.port)"))
        app.open(link)
        let quickChat = app.descendants(matching: .any).matching(identifier: "quick-chat-row").firstMatch
        XCTAssertTrue(quickChat.waitForExistence(timeout: 30))
        quickChat.tap()

        let firstModel = app.buttons["Model: DS Alpha"]
        XCTAssertTrue(firstModel.waitForExistence(timeout: 20))
        firstModel.tap()
        app.buttons["DS Beta"].tap()
        app.buttons["Reasoning Effort: Default"].tap()
        app.buttons["High"].tap()

        app.buttons["Engine: Fixture DeepSeek"].tap()
        app.buttons["Fixture MiniMax"].tap()
        let secondModel = app.buttons["Model: MM Alpha"]
        XCTAssertTrue(secondModel.waitForExistence(timeout: 20))
        secondModel.tap()
        app.buttons["MM Beta"].tap()
        app.buttons["Reasoning Effort: Default"].tap()
        app.buttons["Low"].tap()

        app.buttons["Engine: Fixture MiniMax"].tap()
        app.buttons["Fixture DeepSeek"].tap()
        XCTAssertTrue(app.buttons["Model: DS Beta"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Reasoning Effort: High"].exists)
        snap("ios-quick-chat-engine-choices-restored")

        app.buttons["Engine: Fixture DeepSeek"].tap()
        app.buttons["Fixture MiniMax"].tap()
        XCTAssertTrue(app.buttons["Model: MM Beta"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Reasoning Effort: Low"].exists)
    }

    func testOfflineHostShowsItsLastOnlineConfirmationAfterRelaunch() throws {
        app.launchArguments = ["-ClutchDefaultsSuite", "codes.clutch.uitest.host-status.\(UUID().uuidString)"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Pair With Clutch"].waitForExistence(timeout: 30))
        let link = try XCTUnwrap(URL(string:
            "clutch://pair?h=127.0.0.1&p=1&tls=0&name=FixtureHost&chat=\(StubSidecar.chatToken)&chatPort=\(stub.port)"))
        app.open(link)

        let host = app.buttons["Host: FixtureHost"]
        XCTAssertTrue(host.waitForExistence(timeout: 30))
        host.tap()
        let settings = app.buttons["Hosts and Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let settingsTitle = app.navigationBars["Hosts and Settings"]
        XCTAssertTrue(settingsTitle.waitForExistence(timeout: 15))

        // The switcher behind the sheet also contains the host name.
        // Use the selected host's settings button for both captures.
        let row = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "clutch-host-settings-", "FixtureHost"
        )).firstMatch
        let showsOnlineHost = NSPredicate(format: "exists == true AND value == %@", "Online")
        let online = XCTNSPredicateExpectation(predicate: showsOnlineHost, object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [online], timeout: 15), .completed)
        XCTAssertTrue(row.label.contains("http://127.0.0.1:\(stub.port)"))
        XCTAssertTrue(row.isHittable)
        let settingsRowID = row.identifier
        XCTAssertTrue(settingsRowID.hasPrefix("clutch-host-settings-"))
        snap("ios-native-host-online-without-web")
        assertSnapshot(
            "ios-native-host-online-without-web",
            of: app.windows.firstMatch,
            expects: ["Add Host", settingsRowID]
        )

        stub.stop()
        app.terminate()
        app.launch()
        let switchHost = app.buttons["Switch Host"]
        XCTAssertTrue(switchHost.waitForExistence(timeout: 30))
        switchHost.tap()
        XCTAssertTrue(settingsTitle.waitForExistence(timeout: 15))

        let showsOfflineHistory = NSPredicate(
            format: "exists == true AND value == %@ AND label CONTAINS %@",
            "Offline", "Last Confirmed Online"
        )
        let offline = XCTNSPredicateExpectation(predicate: showsOfflineHistory, object: row)
        let result = XCTWaiter.wait(for: [offline], timeout: 15)
        snap("ios-offline-host-confirmation")
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(row.identifier, settingsRowID)
    }
}
