import SwiftUI
import XCTest
@testable import Clutch

/// The tabs a host can take away, and the selection that has to move when
/// it does.
///
/// A code-server host has no dsh host behind it, so the Host console goes
/// away — and the Mac loses its Quick Chat with it, while the phone keeps
/// its Chat tab.
final class HostTabsTests: XCTestCase {
    private func codeServer() -> ClutchHost {
        ClutchHost(name: "MiniMax", origin: URL(string: "http://127.0.0.1:3180")!, kind: .codeServer)
    }

    private func webHost() -> ClutchHost {
        ClutchHost(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!)
    }

    func testAWebHostKeepsEveryTab() {
        XCTAssertTrue(HostTabs.hidden(for: webHost(), platform: .phone).isEmpty)
        XCTAssertTrue(HostTabs.hidden(for: webHost(), platform: .mac).isEmpty)
    }

    func testACodeServerTakesTheHostConsoleOnBothPlatforms() {
        XCTAssertEqual(HostTabs.hidden(for: codeServer(), platform: .phone), [2])
        XCTAssertEqual(HostTabs.hidden(for: codeServer(), platform: .mac), [1, 2])
    }

    func testThePhoneKeepsItsChatTabForACodeServer() {
        // Tag 1 is Chat on the phone and Quick Chat on the Mac, so only the
        // Mac loses it.
        XCTAssertEqual(HostTabs.clamp(1, for: codeServer(), platform: .phone), 1)
        XCTAssertEqual(HostTabs.clamp(1, for: codeServer(), platform: .mac), 0)
    }

    func testASelectionOnATabThatIsGoneMovesToTheWorkspace() {
        XCTAssertEqual(HostTabs.clamp(2, for: codeServer(), platform: .phone), 0)
        XCTAssertEqual(HostTabs.clamp(2, for: codeServer(), platform: .mac), 0)
    }

    func testTheFleetRecallTabIsAlwaysThere() {
        XCTAssertEqual(HostTabs.clamp(3, for: codeServer(), platform: .phone), 3)
        XCTAssertEqual(HostTabs.clamp(3, for: codeServer(), platform: .mac), 3)
    }

    func testAWebHostKeepsTheSelectionWhereItIs() {
        XCTAssertEqual(HostTabs.clamp(1, for: webHost(), platform: .phone), 1)
        XCTAssertEqual(HostTabs.clamp(2, for: webHost(), platform: .mac), 2)
    }
}

/// The colour a host status draws in.
///
/// I2: the picker and the hosts sheet show the same four states, so they
/// have to draw them in the same colours, and those colours have to be the
/// tuned status tokens rather than the bare system colours the sheet used
/// before.
final class HostStatusColourTests: XCTestCase {
    func testEveryHostStatusDrawsItsTunedToken() {
        XCTAssertEqual(HostStatus.online.statusColor, ClutchColor.success)
        XCTAssertEqual(HostStatus.notClutch.statusColor, ClutchColor.warning)
        XCTAssertEqual(HostStatus.offline.statusColor, ClutchColor.danger)
        XCTAssertEqual(HostStatus.unknown.statusColor, ClutchColor.textSecondary)
    }

    func testTheFourHostStatusesDrawFourDifferentColours() {
        // Two states sharing a colour would read as one in a glance.
        let colours: Set<Color> = [
            HostStatus.online.statusColor,
            HostStatus.notClutch.statusColor,
            HostStatus.offline.statusColor,
            HostStatus.unknown.statusColor,
        ]
        XCTAssertEqual(colours.count, 4)
    }

    func testAHostStatusIsNotTheBareSystemColour() {
        // The bare system greens, oranges and reds do not clear contrast on
        // the card in both appearances, which is why the states read through
        // the token layer now.
        XCTAssertNotEqual(HostStatus.online.statusColor, Color.green)
        XCTAssertNotEqual(HostStatus.notClutch.statusColor, Color.orange)
        XCTAssertNotEqual(HostStatus.offline.statusColor, Color.red)
    }
}

/// The status the picker says out loud.
///
/// I4: the picker draws a status mark beside every host, and the mark is
/// a picture, so the spoken half names the status in words, the way the
/// owner reads the word beside the mark.
final class HostStatusSpeechTests: XCTestCase {
    private func host(_ status: HostStatus = .online) -> ClutchHost {
        ClutchHost(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, status: status)
    }

    func testThePickerNamesTheHostAndItsStatusInWords() {
        XCTAssertEqual(host().spokenSummary(), "Mac, Online")
    }

    func testEveryHostStatusSpeaksTheWordTheOwnerReadsBesideTheMark() {
        for status in [HostStatus.online, .notClutch, .offline, .unknown] {
            XCTAssertEqual(host(status).spokenSummary(), "Mac, \(status.label)")
        }
    }

    func testTheFourHostStatusesSpeakFourDifferentThings() {
        let spoken = Set([HostStatus.online, .notClutch, .offline, .unknown].map { host($0).spokenSummary() })
        XCTAssertEqual(spoken.count, 4)
    }

    func testTheSpokenSummaryNeverNamesTheMark() {
        // Reading a mark's name out loud says "exclamationmark triangle
        // fill" instead of the status, which is the picture the owner
        // reads and not the state it stands for.
        for status in [HostStatus.online, .notClutch, .offline, .unknown] {
            XCTAssertFalse(host(status).spokenSummary().contains(status.symbol))
        }
    }

    func testASurfaceCanSpeakTheStatusItKnowsBetterThanTheProbe() {
        // The host the owner is on speaks the state the surface shows.
        XCTAssertEqual(host(.offline).spokenSummary(status: .online), "Mac, Online")
    }
}
