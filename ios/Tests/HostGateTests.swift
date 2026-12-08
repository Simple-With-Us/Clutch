import XCTest
import UIKit
@testable import Clutch

/// The gate that decides whether the native app can talk to the active host.
///
/// The web canvas used to draw this state from the web origin's auth wall.
/// The native apps ask the sidecar, so the gate is the sidecar's own answer.
final class HostGateTests: XCTestCase {
    func testAcceptedHealthAnswerIsReady() {
        XCTAssertEqual(HostGate.classify(status: 200), .ready)
        XCTAssertTrue(HostGate.classify(status: 200).isReady)
    }

    func testRefusedTokenNeedsPairing() {
        XCTAssertEqual(HostGate.classify(status: 401), .needsPairing)
        XCTAssertEqual(HostGate.classify(status: 403), .needsPairing)
    }

    func testAnyOtherAnswerIsLeftToTheSurfaces() {
        // The sidecar answered, so the app shows what went wrong there
        // rather than a gate card over it.
        XCTAssertEqual(HostGate.classify(status: 404), .ready)
    }

    func testABrokenSidecarReadsAsUnreachableNotReady() {
        // A 5xx is the sidecar speaking but failing: green at the gate
        // would send every surface into its own opaque error instead.
        guard case .unreachable(let reason500) = HostGate.classify(status: 500) else {
            return XCTFail("expected 500 to read as unreachable")
        }
        XCTAssertTrue(reason500.contains("500"))
        guard case .unreachable = HostGate.classify(status: 503) else {
            return XCTFail("expected 503 to read as unreachable")
        }
        XCTAssertFalse(HostGate.classify(status: 500).isReady)
        XCTAssertEqual(HostGate.classify(status: 500).pickerStatus, .offline)
    }

    func testThePickerFollowsTheGateRatherThanTheProbe() {
        // The probe reads an auth wall as "online", so a host that is
        // running but has dropped this device's token would say green.  The
        // gate knows better, and the picker has to show it.
        XCTAssertNil(HostGateState.ready.pickerStatus)
        XCTAssertEqual(HostGateState.needsPairing.pickerStatus, .notClutch)
        XCTAssertEqual(HostGateState.unreachable("no route to host").pickerStatus, .offline)
    }

    func testHostWithoutATokenNeedsPairing() async {
        let host = ClutchHost(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, chatToken: nil)
        let state = await HostGate.check(host: host)
        XCTAssertEqual(state, .needsPairing)
    }

    func testHostWithAnEmptyTokenNeedsPairing() async {
        let host = ClutchHost(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, chatToken: "")
        let state = await HostGate.check(host: host)
        XCTAssertEqual(state, .needsPairing)
    }

    func testUnreachableHostIsNotReady() async {
        // Nothing is listening on this port, so the gate cannot ask.
        let host = ClutchHost(
            name: "Mac",
            origin: URL(string: "http://127.0.0.1:3180")!,
            chatToken: "chat-one",
            chatPort: 1
        )
        let state = await HostGate.check(host: host, timeout: 2)
        guard case .unreachable = state else {
            return XCTFail("expected an unreachable host, got \(state)")
        }
    }
}

/// The host status vocabulary.
///
/// I5: a status is never colour alone.  Every host status carries its own
/// mark and its own word as well as its colour, so the picker still reads
/// on a grayscale screen and VoiceOver still says the word out loud.  A
/// status that arrived without a mark would put the bare swatch back, and
/// the swatch is what this item removed.
final class HostStatusVocabularyTests: XCTestCase {
    private let statuses: [HostStatus] = [.online, .notClutch, .offline, .unknown]

    func testEveryHostStatusHasItsOwnMarkAndWord() {
        for status in statuses {
            XCTAssertFalse(status.symbol.isEmpty, "\(status) carries no symbol")
            XCTAssertFalse(status.label.isEmpty, "\(status) carries no label")
        }
        // Two statuses that shared a mark would read as one in grayscale.
        XCTAssertEqual(Set(statuses.map(\.symbol)).count, statuses.count)
        XCTAssertEqual(Set(statuses.map(\.label)).count, statuses.count)
    }

    func testEveryHostStatusMarkIsASymbolTheSystemHas() {
        // A mark the system does not have draws nothing, which would leave
        // the colour as the only thing left to read.
        for status in statuses {
            XCTAssertNotNil(
                UIImage(systemName: status.symbol),
                "\(status) asks for \(status.symbol), which is not a system symbol"
            )
        }
    }
}

/// The focus ring on plain-styled controls.
///
/// I7: a plain-styled button draws no bezel of its own, so a keyboard user
/// had nothing on screen to tell them where the focus was.  The ring is the
/// only thing that says it, so the ring has to show up whenever the control
/// holds focus, and it has to stay out of the way when it does not.
final class FocusRingTests: XCTestCase {
    func testTheRingOnlyShowsWhileTheControlHoldsFocus() {
        // A ring that never went away would be decoration, not focus.
        XCTAssertEqual(ClutchFocusRing.opacity(isFocused: false), 0)
        XCTAssertGreaterThan(ClutchFocusRing.opacity(isFocused: true), 0)
    }

    func testTheRingIsAVisibleStrokeAtTheControlRadius() {
        XCTAssertGreaterThan(ClutchFocusRing.width, 0)
        XCTAssertEqual(ClutchFocusRing.radius, ClutchRadius.control)
    }

    func testReducedMotionTakesTheAnimationAway() {
        // The fade is a courtesy, so the setting takes it away rather than
        // shortening it.
        XCTAssertNil(ClutchFocusRing.animation(reduceMotion: true))
        XCTAssertNotNil(ClutchFocusRing.animation(reduceMotion: false))
    }

    func testEveryPlainButtonCarriesTheRing() throws {
        // The ring only helps if the control that needs it has one, so the
        // plain buttons are counted against the source tree itself.
        let root = try XCTUnwrap(Self.iosSourceRoot(), "the ios source tree is not reachable from the test bundle")
        let files = try Self.swiftSources(under: root)
        XCTAssertFalse(files.isEmpty, "no Swift sources were found under \(root.path)")

        var plainButtons = 0
        var withoutRing: [String] = []
        for file in files {
            let contents = try String(contentsOf: file, encoding: .utf8)
            let lines = contents.components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() where line.contains(".buttonStyle(.plain)") {
                plainButtons += 1
                let upper = min(index + 3, lines.count - 1)
                let window = index + 1 <= upper ? Array(lines[(index + 1)...upper]) : []
                if !window.contains(where: { $0.contains(".clutchFocusRing()") }) {
                    withoutRing.append("\(file.lastPathComponent):\(index + 1)")
                }
            }
        }

        XCTAssertGreaterThan(plainButtons, 0, "the scan found no plain buttons at all")
        XCTAssertEqual(
            withoutRing,
            [],
            "these plain buttons carry no focus ring: \(withoutRing.joined(separator: ", "))"
        )
    }

    /// The ios source tree, found from the path this file was compiled
    /// from.  Returns nil when the tree is not reachable, which is the case
    /// when the tests run somewhere other than the checkout.
    private static func iosSourceRoot() -> URL? {
        let testsFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let iosFolder = testsFolder.deletingLastPathComponent()
        let appFolder = iosFolder.appendingPathComponent("App")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: appFolder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return iosFolder
    }

    /// Every Swift source that can hold a button, so the test folders and
    /// the test code itself never count as plain buttons.
    private static func swiftSources(under root: URL) throws -> [URL] {
        let manager = FileManager.default
        let skip = ["Tests", "UITests", "MacUITests"]
        guard let walker = manager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var files: [URL] = []
        for case let url as URL in walker {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                if skip.contains(url.lastPathComponent) {
                    walker.skipDescendants()
                }
                continue
            }
            if url.pathExtension == "swift" {
                files.append(url)
            }
        }
        return files
    }
}
