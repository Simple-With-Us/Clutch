import XCTest

/// The Mac surface, driven through one synthetic turn.
///
/// This is the fixture the C-137 handoff asks for:  a running turn, its
/// permission card, and the transcript the turn ends in, all from the stub
/// sidecar and all of it fake.
///
/// Nothing here touches an owner window, a live engine, a live approval, a
/// push or a biometric.  The permission card is looked at and never
/// answered, because a fixture that approved something would be evidence of
/// an approval rather than of the surface.
///
/// The sequence is the same on every machine, so two captures of it can be
/// compared with each other:  the thread is named, the turn streams the same
/// text, and the tool call is the same one.
final class ClutchMacFixtureUITests: XCTestCase {
    private var setup: MacSurfaceSetup!

    override func setUpWithError() throws {
        continueAfterFailure = false
        setup = try MacSurfaceSetup(test: self, fixture: true)
    }

    override func tearDownWithError() throws {
        // The turn is held open until the test says it has seen the card,
        // so a test that failed before that leaves the stream waiting for
        // as long as the stub allows.  The gate is opened here, so the
        // stream ends and the stub can stop instead of holding its
        // connection open into the next run.
        setup?.stub.releaseTurn()
        setup?.stub.armPermission()
        setup?.shutdown()
        setup?.stub.stop()
        setup = nil
    }

    /// Waits for the given text to be on screen, and says whether it is.
    ///
    /// SwiftUI exposes the words of a label as its value, and a control that
    /// carries an icon and a word exposes both, so a lookup that reads only
    /// the label misses half of what is on screen.
    ///
    /// A message bubble is one combined element that names the speaker and
    /// the words together, so the words of a message are not a static text
    /// at all:  a lookup that reads only the static texts never sees them,
    /// even though they are on screen and VoiceOver reads them.  The
    /// combined elements are read as well, and the two narrow queries keep
    /// the lookup cheap enough for a runner with a turn running.
    private func waitForText(_ app: XCUIApplication, _ text: String, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if app.staticTexts.matching(predicate).firstMatch.exists
                || app.otherElements.matching(predicate).firstMatch.exists {
                return true
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    func testWorkspaceOpensCrossHostProjects() throws {
        let app = setup.app
        app.launch()
        try setup.waitForWindow()
        setup.bringToFront()
        setup.dismissSystemPanel()

        let workspace = app.windows.firstMatch
        let projects = workspace.buttons["clutch-projects"].firstMatch
        guard projects.waitForExistence(timeout: 30), setup.tap(projects) else {
            setup.snap("mac-projects-entry-unavailable")
            setup.dump("mac-projects-entry-tree")
            XCTFail("The workspace Projects button could not be opened.")
            return
        }

        // App-wide element queries can stop at a native macOS modal boundary.
        let sheet = workspace.sheets.firstMatch
        guard sheet.waitForExistence(timeout: 10) else {
            setup.snap("mac-projects-sheet-missing")
            setup.dump("mac-projects-sheet-tree")
            XCTFail("The Projects sheet did not open after clicking Projects.")
            return
        }

        // The window's accessibility snapshot includes the native sheet's SwiftUI content
        // even when XCTest's element queries cannot traverse to it.
        let controls = ["clutch-projects-title", "clutch-projects-create", "clutch-projects-done"]
        let showsProjectsControls = NSPredicate { _, _ in
            let snapshot = app.debugDescription
            return controls.allSatisfy { snapshot.contains("identifier: '\($0)'") }
        }
        let controlsVisible = XCTNSPredicateExpectation(predicate: showsProjectsControls, object: nil)
        guard XCTWaiter.wait(for: [controlsVisible], timeout: 10) == .completed else {
            setup.snap("mac-projects-controls-missing")
            setup.dump("mac-projects-controls-tree")
            XCTFail("The Projects sheet did not expose its title, New Project, and Done.")
            return
        }
        setup.snap("mac-projects-open")
        app.typeKey(.escape, modifierFlags: [])
        guard setup.waitForGone(sheet, timeout: 10) else {
            setup.snap("mac-projects-sheet-stuck")
            setup.dump("mac-projects-dismissal-tree")
            XCTFail("Escape did not close the Projects sheet.")
            return
        }
    }

    func testTheFixtureTurnRunsStopsAtItsPermissionCardAndEndsInATranscript() throws {
        let app = setup.app
        app.launch()

        try setup.waitForWindow()
        // The app is a window on a desktop that belongs to somebody else, and
        // a control another window covers cannot be tapped at all.
        setup.bringToFront()
        // A panel the system puts over the app (a text field's auto-complete
        // list, the character palette) is modal for the automation session:
        // the app behind it reads as a background app, and a control in a
        // background app cannot be clicked at all.  One of them is open
        // over this app on the hosted runner, so it is closed before
        // anything is tapped.
        setup.dismissSystemPanel()

        // The fixture thread, by the name the stub gives it.  The name is
        // the identity of the fixture, so a capture says which sequence it
        // captured.
        let thread = app.buttons["Thread, \(StubSidecar.fixtureSessionTitle)"].firstMatch
        guard thread.waitForExistence(timeout: 60) else {
            setup.snap("mac-fixture-thread-missing")
            setup.dump("mac-fixture-thread-tree")
            XCTFail("the fixture thread did not appear in the Mac thread list")
            return
        }
        guard setup.tap(thread) else {
            setup.snap("mac-fixture-thread-not-hittable")
            setup.dump("mac-fixture-thread-tree")
            XCTFail("the fixture thread could not be tapped")
            return
        }

        // The Mac app previews a thread before it resumes it, and the
        // composer stays closed until the thread is resumed.
        let resume = app.buttons["Resume"].firstMatch
        guard resume.waitForExistence(timeout: 60) else {
            setup.snap("mac-fixture-resume-missing")
            setup.dump("mac-fixture-resume-tree")
            XCTFail("the fixture thread did not open its preview")
            return
        }
        guard setup.tap(resume) else {
            setup.snap("mac-fixture-resume-not-hittable")
            setup.dump("mac-fixture-resume-tree")
            XCTFail("the fixture thread's resume control could not be tapped")
            return
        }

        // The replayed history is on screen before the turn starts, and it
        // is not the transcript the turn ends in:  the replayed words and
        // the streamed words are different on purpose.
        guard waitForText(app, "Fixture: reading", timeout: 60) else {
            setup.snap("mac-fixture-history-missing")
            setup.dump("mac-fixture-history-tree")
            XCTFail("the fixture thread's replayed history did not appear")
            return
        }

        // The turn: a draft in the composer and the send button the Mac and
        // the phone share.
        let draft = app.descendants(matching: .any).matching(identifier: "message-draft").firstMatch
        guard draft.waitForExistence(timeout: 30) else {
            setup.snap("mac-fixture-composer-missing")
            setup.dump("mac-fixture-composer-tree")
            XCTFail("the Mac composer did not offer its draft field")
            return
        }
        guard setup.tap(draft) else {
            setup.snap("mac-fixture-composer-not-hittable")
            setup.dump("mac-fixture-composer-tree")
            XCTFail("the Mac composer could not be typed into")
            return
        }
        // The draft is filled by a paste and not by typing.  Typing holds
        // keys down, and a slow runner turns a held key into the system's
        // accent menu:  that panel is modal, it takes the click away from
        // the surface, and the app goes behind it, so a control that is
        // there cannot be clicked at all.  A paste sends no held key, and
        // the draft is read back afterwards, so a draft that did not take
        // the text is a failure rather than a silent empty turn.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("Run the fixture turn", forType: .string)
        app.typeKey("v", modifierFlags: [.command])
        XCTAssertTrue(
            (draft.value as? String)?.contains("Run the fixture turn") ?? false,
            "the composer did not take the pasted text"
        )
        // The composer has the focus now, and a field with the focus puts a
        // panel of the system's own over the app (an auto-complete list),
        // and a panel over the app is modal for the automation session:  the
        // app behind it reads as a background app, and a control in a
        // background app cannot be clicked at all.  So the panel is closed
        // here, after the composer took the focus, and not only at the
        // start of the run.
        //
        // The composer is checked afterwards, because the escape that
        // closes the panel also blurs the field, and a composer that lost
        // its text would send an empty turn.
        setup.dismissSystemPanel(draft)
        XCTAssertTrue(
            (draft.value as? String)?.contains("Run the fixture turn") ?? false,
            "the composer lost its text when the panel was dismissed"
        )
        let send = app.buttons["Send Message"].firstMatch
        guard send.waitForExistence(timeout: 30) else {
            setup.snap("mac-fixture-send-missing")
            setup.dump("mac-fixture-send-tree")
            XCTFail("the Mac composer did not offer its send button")
            return
        }
        guard setup.tap(send) else {
            setup.snap("mac-fixture-send-not-hittable")
            setup.dump("mac-fixture-send-tree")
            XCTFail("the Mac composer could not be sent from")
            return
        }

        // Moment one:  the turn is running.
        guard waitForText(app, "Fixture running", timeout: 60) else {
            setup.snap("mac-fixture-running-missing")
            setup.dump("mac-fixture-running-tree")
            XCTFail("the fixture turn did not show its running text")
            return
        }
        XCTAssertTrue(
            app.buttons["Stop"].firstMatch.waitForExistence(timeout: 30),
            "the composer did not swap its send button for a stop button while the turn ran"
        )
        // The app is in front before the capture, so the picture is of the
        // surface and not of whatever the desktop holds behind it.
        setup.bringToFront()
        setup.snap("mac-fixture-running")
        // The turn asks for permission only once the test opens the gate, so
        // a running-turn picture cannot carry the card that comes after it.
        setup.stub.armPermission()

        // Moment two:  the permission card.  The turn is held at its
        // request until the test has looked at it, and nothing here answers
        // it.
        guard waitForText(app, "Permission Needed", timeout: 60) else {
            setup.snap("mac-fixture-permission-missing")
            setup.dump("mac-fixture-permission-tree")
            XCTFail("the fixture turn did not show its permission card")
            return
        }
        XCTAssertTrue(
            waitForText(app, "Run the login test suite", timeout: 30),
            "the permission card did not say what the tool wanted"
        )
        // The card's option button is asked for by its identifier, and not by
        // matching a word against every button in the app:  a word match has
        // to ask the app for every button's label and value, and on the
        // hosted runner with a turn running that evaluation timed out and the
        // test failed at the query instead of at the card.
        XCTAssertTrue(
            app.buttons["permission-option-\(StubSidecar.fixtureAllowOnceOptionId)"]
                .waitForExistence(timeout: 30),
            "the permission card did not offer the engine's own options"
        )
        let countedWorkspace = app.descendants(matching: .any).matching(
            NSPredicate(format: "label IN %@ OR value IN %@",
                        ["Workspace (1)", "Workspace, 1 approval waiting"],
                        ["Workspace (1)", "Workspace, 1 approval waiting"])
        ).firstMatch
        XCTAssertTrue(countedWorkspace.waitForExistence(timeout: 15), "Workspace did not show its waiting approval count")
        setup.bringToFront()
        setup.snap("mac-fixture-permission")

        // The turn only ends once the card has been looked at.
        setup.stub.releaseTurn()

        // Moment three:  the transcript the turn ended in.
        guard waitForText(app, StubSidecar.fixtureFinalText, timeout: 60) else {
            setup.snap("mac-fixture-transcript-missing")
            setup.dump("mac-fixture-transcript-tree")
            XCTFail("the fixture turn did not end in its transcript")
            return
        }
        XCTAssertTrue(setup.waitForGone(countedWorkspace, timeout: 15), "Workspace kept an approval count after the turn ended")
        // The tool call is asked for by name too, and for the same reason:  a
        // word match over every button in the window asks the app for every
        // button's label and value, and that read does not come back on a
        // loaded runner while a turn is running.
        XCTAssertTrue(
            app.buttons["tool-call-\(StubSidecar.fixtureToolName)"]
                .waitForExistence(timeout: 30),
            "the fixture turn's tool call did not reach the transcript"
        )
        XCTAssertTrue(
            setup.waitForGone(app.buttons["Stop"].firstMatch, timeout: 30),
            "the composer still offered a stop button after the turn ended"
        )
        let details = app.descendants(matching: .any).matching(identifier: "clutch-turn-metrics").firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 20), "the finished turn did not expose its metrics")
        setup.bringToFront()
        setup.snap("mac-fixture-transcript")
    }
}
