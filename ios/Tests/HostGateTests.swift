import XCTest
import UIKit
@testable import Clutch

/// A transport that fails the way the host it stands for would, so the
/// gate can be handed a slow host and a refused one without a host on the
/// far end of it.
///
/// The slow host fails with the error URLSession itself reports when a
/// request runs out of time: the NSURLErrorDomain with the code
/// NSURLErrorTimedOut.  That is the exact error a real 10-second health
/// check produces against a sleeping Mac, so the gate is given the same
/// thing here that it meets in the field.
final class StubbedHostURLProtocol: URLProtocol {
    /// The failure each stubbed host hands back.
    static let failures: [String: Error] = [
        "slow.example": URLError(.timedOut),
        "refused.example": URLError(.cannotConnectToHost),
    ]

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if let failure = Self.failures[host] {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        guard request.url?.port == 4242,
              request.url?.path == "/clutch/v1/health",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer chat-one" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let body: String
        switch host {
        case "native.example":
            status = 200
            body = #"{"ok":true,"engines":["mcode"]}"#
        case "pairing.example":
            status = 401
            body = #"{"error":"unauthorized"}"#
        case "html.example":
            status = 200
            body = "<html>Web sign-in</html>"
        case "web-auth.example":
            status = 401
            body = "dsh web authentication required"
        case "untrusted.example":
            status = 403
            body = #"{"error":"untrusted host"}"#
        case "wrong-port.example":
            status = 404
            body = #"{"error":"not found"}"#
        case "broken.example":
            status = 502
            body = "Bad Gateway"
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A session whose traffic never leaves the test process.
func makeStubbedHostSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubbedHostURLProtocol.self]
    return URLSession(configuration: configuration)
}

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
    }

    func testUntrustedHostIsAnAddressProblem() {
        guard case .unreachable(let reason) = HostGate.classify(status: 403) else {
            return XCTFail("a refused host address cannot be repaired by replacing the token")
        }
        XCTAssertTrue(reason.contains("trusted address"))
    }

    func testMissingHealthRouteExplainsTheNativeAddressProblem() {
        guard case .unreachable(let reason) = HostGate.classify(status: 404) else {
            return XCTFail("a missing health route cannot be ready")
        }
        XCTAssertTrue(reason.contains("404"))
        XCTAssertTrue(reason.contains("address and port"))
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
        XCTAssertEqual(HostGateState.ready.pickerStatus, .online)
        XCTAssertEqual(HostGateState.needsPairing.pickerStatus, .needsPairing)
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

/// The gate that degrades in place.
///
/// C4: a 10-second health timeout must not replace the open thread and
/// destroy its draft.  A timeout therefore reads as its own state, that
/// state carries no card, and it blocks nothing: the surface stays mounted,
/// visible, and usable, and the owner is told what happened in a line of
/// copy instead.
final class HostGateDegradationTests: XCTestCase {
    func testATimedOutProbeDegradesInPlaceInsteadOfReplacingTheSurface() async {
        // The host took too long to answer, which is what a sleeping or busy
        // Mac looks like from here.
        let host = ClutchHost(
            name: "Mac",
            origin: URL(string: "http://slow.example:3181")!,
            chatToken: "chat-one"
        )
        let state = await HostGate.check(host: host, timeout: 10, session: makeStubbedHostSession())
        guard case .timedOut(let reason) = state else {
            return XCTFail("expected a timeout to read as degraded, got \(state)")
        }
        XCTAssertTrue(reason.contains("10"))
        XCTAssertTrue(state.isDegraded)
        // The surface is what the owner was working in, so a timeout leaves
        // it alone: no card over it and nothing disabled under it.
        XCTAssertFalse(state.blocksSurface)
        XCTAssertNil(state.card)
    }

    func testARefusedConnectionStillReplacesTheSurface() async {
        // A host that is not there is a different thing from a host that is
        // slow, and it still gets the card.
        let host = ClutchHost(
            name: "Mac",
            origin: URL(string: "http://refused.example:3181")!,
            chatToken: "chat-one"
        )
        let state = await HostGate.check(host: host, timeout: 10, session: makeStubbedHostSession())
        guard case .unreachable = state else {
            return XCTFail("expected a refused host to read as unreachable, got \(state)")
        }
        XCTAssertTrue(state.blocksSurface)
        XCTAssertNotNil(state.card)
    }

    func testTheDegradedStateCarriesNoCardAndBlocksNothing() {
        // The states that stop a surface still stop it, and the one that
        // only costs time does not.
        XCTAssertTrue(HostGateState.needsPairing.blocksSurface)
        XCTAssertTrue(HostGateState.unreachable("no route to host").blocksSurface)
        XCTAssertFalse(HostGateState.ready.blocksSurface)
        XCTAssertFalse(HostGateState.timedOut("no answer").blocksSurface)
        XCTAssertNil(HostGateState.timedOut("no answer").card)
        XCTAssertNil(HostGateState.ready.card)
        XCTAssertEqual(HostGateState.needsPairing.card, .needsPairing)
        XCTAssertEqual(HostGateState.unreachable("no route to host").card, .unreachable("no route to host"))
    }

    func testTheDegradedStateSaysWhyAndWhatKeptWorking() {
        // The notice names what happened and says the thread is still there,
        // so the owner is not left guessing whether the draft survived.
        let reason = HostGateState.timedOut("The host did not answer within 10 seconds.").degradedReason
        XCTAssertEqual(reason, "The host did not answer within 10 seconds.")
        XCTAssertNil(HostGateState.ready.degradedReason)
        XCTAssertNil(HostGateState.unreachable("no route to host").degradedReason)
    }

    func testTheTimeoutReasonAgreesWithTheNumberItPrints() {
        // The unit follows the number that is printed, so a fractional
        // timeout reads "0.5 seconds" and never "0.5 second".
        XCTAssertEqual(
            HostGate.classify(error: URLError(.timedOut), timeout: 0.5)?.degradedReason,
            "The host did not answer within 0.5 seconds."
        )
        XCTAssertEqual(
            HostGate.classify(error: URLError(.timedOut), timeout: 1)?.degradedReason,
            "The host did not answer within 1 second."
        )
        XCTAssertEqual(
            HostGate.classify(error: URLError(.timedOut), timeout: 10)?.degradedReason,
            "The host did not answer within 10 seconds."
        )
    }

    func testOnlyATimeoutReadsAsDegraded() {
        // Every other transport failure is a host that cannot be reached,
        // and the card is still the right answer for it.
        XCTAssertNil(HostGate.classify(error: URLError(.cannotConnectToHost), timeout: 10))
        XCTAssertNil(HostGate.classify(error: URLError(.networkConnectionLost), timeout: 10))
        XCTAssertNotNil(HostGate.classify(error: URLError(.timedOut), timeout: 10))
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
    private let statuses: [HostStatus] = [.online, .needsPairing, .notClutch, .offline, .unknown]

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


/// The probe that is running, so one press means one probe.
///
/// C4: the "Try Again" button on the degraded notice started a fresh
/// 10-second health check on every tap, so repeated taps piled up
/// concurrent probes against the one host that had just failed to answer.
/// The probe keeps the one that is running and hands it back, so a second
/// tap waits for that probe instead of opening another.
final class HostGateProbeTests: XCTestCase {
    func testASecondTapWaitsForTheProbeThatIsRunning() async {
        // The counter counts the probes that were really started.
        let counter = ProbeCounter()
        let probe = HostGateProbe { _ in
            counter.bump()
            try? await Task.sleep(nanoseconds: 100_000_000)
            return .timedOut("The host did not answer within 10 seconds.")
        }
        let host = ClutchHost(
            name: "Mac",
            origin: URL(string: "http://slow.example:3181")!,
            chatToken: "chat-one"
        )
        let target = WorkspaceHostIdentity(host)
        let first = probe.probe(for: host, target: target)
        let second = probe.probe(for: host, target: target)
        XCTAssertEqual(first.id, second.id, "a second tap started a second probe")
        _ = await first.task.value
        XCTAssertEqual(counter.count, 1, "the host was probed more than once")
    }

    func testAnotherHostGetsItsOwnProbe() async {
        let counter = ProbeCounter()
        let probe = HostGateProbe { _ in
            counter.bump()
            return .ready
        }
        let mac = ClutchHost(
            name: "Mac",
            origin: URL(string: "http://mac.example:3181")!,
            chatToken: "chat-one"
        )
        let other = ClutchHost(
            name: "Other",
            origin: URL(string: "http://other.example:3181")!,
            chatToken: "chat-two"
        )
        let first = probe.probe(for: mac, target: WorkspaceHostIdentity(mac))
        let second = probe.probe(for: other, target: WorkspaceHostIdentity(other))
        XCTAssertNotEqual(first.id, second.id, "another host reused the running probe")
        _ = await first.task.value
        _ = await second.task.value
        XCTAssertEqual(counter.count, 2)
    }

    func testATapAfterTheProbeAnsweredStartsAFreshOne() async {
        let counter = ProbeCounter()
        let probe = HostGateProbe { _ in
            counter.bump()
            return .ready
        }
        let host = ClutchHost(
            name: "Mac",
            origin: URL(string: "http://slow.example:3181")!,
            chatToken: "chat-one"
        )
        let target = WorkspaceHostIdentity(host)
        let first = probe.probe(for: host, target: target)
        _ = await first.task.value
        probe.forget(id: first.id, target: target)
        let second = probe.probe(for: host, target: target)
        XCTAssertNotEqual(first.id, second.id, "a tap after the probe answered reused the old one")
        _ = await second.task.value
        XCTAssertEqual(counter.count, 2)
    }
}

/// Counts the probes a test really started.
final class ProbeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func bump() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
