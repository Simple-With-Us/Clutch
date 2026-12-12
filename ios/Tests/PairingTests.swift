import XCTest
@testable import Clutch

final class PairingLinkTests: XCTestCase {
    private func payload(_ raw: String, file: StaticString = #filePath, line: UInt = #line) throws -> PairingPayload {
        switch PairingLink.parse(raw) {
        case .success(let p): return p
        case .failure(let e):
            XCTFail("expected success for \(raw), got \(e)", file: file, line: line)
            throw e
        }
    }

    private func failure(_ raw: String) -> PairingLinkError? {
        if case .failure(let e) = PairingLink.parse(raw) { return e }
        return nil
    }

    func testClutchLinkWrappingTailnetLaunchURL() throws {
        let inner = "https://jay-macbook.boa-roygbiv.ts.net:3180/?token=abc123"
        var comps = URLComponents(string: "clutch://pair")!
        comps.queryItems = [URLQueryItem(name: "url", value: inner), URLQueryItem(name: "name", value: "Jay's MacBook")]
        let p = try payload(comps.url!.absoluteString)
        XCTAssertEqual(p.origin.absoluteString, "https://jay-macbook.boa-roygbiv.ts.net:3180")
        XCTAssertEqual(p.launchToken, "abc123")
        XCTAssertEqual(p.name, "Jay's MacBook")
    }

    func testPlainLaunchURLFromDshWeb() throws {
        let p = try payload("http://127.0.0.1:3180/?token=t0k")
        XCTAssertEqual(p.origin.absoluteString, "http://127.0.0.1:3180")
        XCTAssertEqual(p.launchToken, "t0k")
        XCTAssertEqual(p.name, "This Mac")
    }

    func testLegacyV02Form() throws {
        let p = try payload("clutch://pair?name=Studio&h=studio.local&p=3180&tls=0&t=xyz&v=1")
        XCTAssertEqual(p.origin.absoluteString, "http://studio.local:3180")
        XCTAssertEqual(p.launchToken, "xyz")
        XCTAssertEqual(p.name, "Studio")
    }

    func testLegacyMiniMaxSchemeUsesClutchPort() throws {
        let p = try payload("minimax://pair?h=studio.local")
        XCTAssertEqual(p.origin.absoluteString, "http://studio.local:3180")
        XCTAssertEqual(p.name, "MiniMax Remote")
    }

    func testBareAddressDefaultsPortAndScheme() throws {
        XCTAssertEqual(try payload("127.0.0.1").origin.absoluteString, "http://127.0.0.1:3180")
        XCTAssertEqual(try payload("jay-macbook.boa-roygbiv.ts.net").origin.absoluteString, "https://jay-macbook.boa-roygbiv.ts.net:3180")
        XCTAssertEqual(try payload("jay-macbook.boa-roygbiv.ts.net").name, "jay-macbook")
        XCTAssertNil(try payload("127.0.0.1:3180").launchToken)
    }

    func testBareAddressSchemeFollowsTheAddressRange() throws {
        // Private, loopback and link-local addresses keep the plaintext
        // default a local sidecar needs.
        for local in ["10.0.0.5", "172.16.4.2", "172.31.255.1", "192.168.1.20", "169.254.9.9"] {
            XCTAssertEqual(try payload(local).origin.scheme, "http", "\(local) should stay http")
        }
        // A public address never earns it: the pairing tokens would travel
        // in the clear.  The 100.64/10 shared range counts as public here:
        // carrier NAT hands it out too, so only a full http:// address the
        // owner typed keeps plaintext on a tailnet range.
        for publicAddress in ["8.8.8.8", "172.32.0.1", "192.169.0.1", "100.64.1.2", "100.127.0.1", "100.128.0.1", "203.0.113.7"] {
            XCTAssertEqual(try payload(publicAddress).origin.scheme, "https", "\(publicAddress) should default to https")
        }
        XCTAssertEqual(try payload("http://100.64.1.2:3180/?token=t0k").origin.absoluteString, "http://100.64.1.2:3180")
    }

    func testServerLinkPairsMiniMaxCodeHostWithoutLaunchToken() throws {
        let p = try payload("clutch://pair?h=jay-server.boa-roygbiv.ts.net&tls=1&kind=mcode&chat=bridge-token-9&chatPort=3181&name=jay-server")
        XCTAssertEqual(p.kind, .codeServer)
        XCTAssertEqual(p.chatToken, "bridge-token-9")
        XCTAssertEqual(p.chatPort, 3181)
        XCTAssertNil(p.launchToken)
        // No web port exists on a server host: the origin rides the chat port.
        XCTAssertEqual(p.origin.absoluteString, "https://jay-server.boa-roygbiv.ts.net:3181")
        XCTAssertEqual(p.name, "jay-server")
    }

    func testWebLinksCarryNoServerKind() throws {
        let p = try payload("http://127.0.0.1:3180/?token=t0k")
        XCTAssertNil(p.kind)
    }

    func testGarbageIsRejected() {
        XCTAssertEqual(failure("   "), .empty)
        XCTAssertEqual(failure("ftp://example.com"), .unsupportedScheme("ftp"))
        XCTAssertEqual(failure("clutch://pair?name=x"), .missingHost)
        XCTAssertEqual(failure("not a link"), .invalidURL)
    }

    func testChatTokenAndPortRideThePairingLink() throws {
        var comps = URLComponents(string: "clutch://pair")!
        comps.queryItems = [
            URLQueryItem(name: "url", value: "https://mac.example.ts.net:3180/?token=abc123"),
            URLQueryItem(name: "chat", value: "bridge-token-1"),
            URLQueryItem(name: "chatPort", value: "3911"),
        ]
        let p = try payload(comps.url!.absoluteString)
        XCTAssertEqual(p.launchToken, "abc123")
        XCTAssertEqual(p.chatToken, "bridge-token-1")
        XCTAssertEqual(p.chatPort, 3911)

        let plain = try payload("http://127.0.0.1:3180/?token=t0k")
        XCTAssertNil(plain.chatToken)
        XCTAssertNil(plain.chatPort)
    }
}

final class ClutchHostTests: XCTestCase {
    func testLaunchURLCarriesTokenOnlyWhilePending() {
        var host = ClutchHost(name: "Mac", origin: URL(string: "https://mac.example.ts.net:3180")!, pendingLaunchToken: "abc")
        XCTAssertEqual(host.launchURL.absoluteString, "https://mac.example.ts.net:3180/?token=abc")
        host.pendingLaunchToken = nil
        XCTAssertEqual(host.launchURL.absoluteString, "https://mac.example.ts.net:3180/")
    }

    func testSameOriginComparesSchemeHostAndPort() {
        let host = ClutchHost(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!)
        XCTAssertTrue(host.isSameOrigin(URL(string: "http://127.0.0.1:3180/api/x")!))
        XCTAssertFalse(host.isSameOrigin(URL(string: "http://127.0.0.1:3081/")!))
        XCTAssertFalse(host.isSameOrigin(URL(string: "https://127.0.0.1:3180/")!))
        XCTAssertFalse(host.isSameOrigin(URL(string: "https://github.com/")!))
        let tls = ClutchHost(name: "TLS", origin: URL(string: "https://example.com")!)
        XCTAssertTrue(tls.isSameOrigin(URL(string: "https://example.com:443/x")!))
    }

    func testLocalMeansLoopbackOnly() throws {
        // The sidecar's paths name local files only when the sidecar runs
        // here; a Tailscale, LAN, or public address is another machine.
        for local in ["http://127.0.0.1:3180", "http://localhost:3180", "http://[::1]:3180", "http://127.0.0.2:3180", "http://127.0.1.1:3180"] {
            let host = ClutchHost(name: "Mac", origin: try XCTUnwrap(URL(string: local)))
            XCTAssertTrue(host.isLocal, "\(local) should be local")
        }
        for mapped in ["http://[::ffff:127.0.0.1]:3180", "http://[::ffff:7f00:1]:3180"] {
            let host = ClutchHost(name: "Mac", origin: try XCTUnwrap(URL(string: mapped)))
            XCTAssertTrue(host.isLocal, "\(mapped) should be local")
        }
        for notMapped in ["http://[::ffff:fe00:1]:3180", "http://[::ffff:7f00:1:2]:3180"] {
            let host = ClutchHost(name: "Remote", origin: try XCTUnwrap(URL(string: notMapped)))
            XCTAssertFalse(host.isLocal, "\(notMapped) should not be local")
        }
        for remote in ["100.64.0.1", "studio.local", "jay-macbook.boa-roygbiv.ts.net", "example.com"] {
            let host = ClutchHost(name: "Remote", origin: URL(string: "https://\(remote):3180")!)
            XCTAssertFalse(host.isLocal, "\(remote) should not be local")
        }
    }
}

final class HostProbeTests: XCTestCase {
    func testBothHostKindsCheckTheAuthenticatedNativePort() async {
        for kind in [HostKind.web, .codeServer] {
            let host = ClutchHost(
                name: "Fixture",
                origin: URL(string: "https://native.example:3180")!,
                kind: kind,
                chatToken: "chat-one",
                chatPort: 4242
            )
            let status = await HostProbe.probe(host, timeout: 1, session: makeStubbedHostSession())
            XCTAssertEqual(status, .online)
        }
    }

    func testRejectedPairingIsDistinctFromAnOfflineHost() async {
        let host = ClutchHost(
            name: "Fixture",
            origin: URL(string: "https://pairing.example:3180")!,
            chatToken: "chat-one",
            chatPort: 4242
        )
        let status = await HostProbe.probe(host, timeout: 1, session: makeStubbedHostSession())
        XCTAssertEqual(status, .needsPairing)
        XCTAssertEqual(status.label, "Pair Again")
    }

    func testHTMLAndMissingHealthRoutesCannotReportOnline() async {
        for address in ["html.example", "web-auth.example", "untrusted.example", "wrong-port.example", "broken.example", "slow.example"] {
            let host = ClutchHost(
                name: "Fixture",
                origin: URL(string: "https://\(address):3180")!,
                chatToken: "chat-one",
                chatPort: 4242
            )
            let status = await HostProbe.probe(host, timeout: 1, session: makeStubbedHostSession())
            XCTAssertEqual(status, .offline, address)
        }
    }

    func testMissingNativeCredentialsRequirePairingWithoutARequest() async {
        let host = ClutchHost(name: "Fixture", origin: URL(string: "https://unused.example:3180")!)
        let status = await HostProbe.probe(host, timeout: 1, session: makeStubbedHostSession())
        XCTAssertEqual(status, .needsPairing)
    }

    func testPairingStatusSurvivesAnArchiveRoundTrip() throws {
        let host = ClutchHost(name: "Fixture", origin: URL(string: "https://native.example:3180")!, status: .needsPairing)
        let decoded = try JSONDecoder().decode(ClutchHost.self, from: JSONEncoder().encode(host))
        XCTAssertEqual(decoded.status, .needsPairing)
        XCTAssertEqual(decoded.nativeServiceURL?.absoluteString, "https://native.example:3181")
    }
}

/// A gate that lets a test hold a probe open while it changes the pairing
/// the probe is about.
private actor ProbeGate {
    private var hasArrived = false
    private var released = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    /// The probe is running now.
    func arrived() {
        hasArrived = true
        let waiters = arrivalWaiters
        arrivalWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Waits until the probe is running.
    func waitForArrival() async {
        if hasArrived { return }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append(continuation)
        }
    }

    /// Lets the probe finish.
    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Waits until the probe is let go.
    func waitForRelease() async {
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }
}

@MainActor
final class HostStoreTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        let name = "HostStoreTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testAThreadWindowStoreSwitchStaysInTheWindow() {
        let defaults = freshDefaults()
        let main = HostStore(defaults: defaults)
        let server = main.pair(PairingPayload(name: "Server", origin: URL(string: "http://100.64.0.9:3180")!, launchToken: "s", chatToken: nil))
        let mac = main.pair(PairingPayload(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: "m", chatToken: nil))
        main.activate(server)

        // A thread window picks the Mac in its own store.
        let window = HostStore(defaults: defaults, persistsActiveHost: false)
        guard let macInWindow = window.hosts.first(where: { $0.id == mac.id }) else {
            return XCTFail("the window store should hold the paired Mac")
        }
        window.activate(macInWindow)
        XCTAssertEqual(window.activeHost?.id, mac.id)

        // Nothing it did, including a status save, changes the app's active host.
        window.setStatus(.offline, for: server.id)
        XCTAssertEqual(HostStore(defaults: defaults).activeHost?.id, server.id)

        // The main window's own store still persists its choice.
        main.activate(mac)
        XCTAssertEqual(HostStore(defaults: defaults).activeHost?.id, mac.id)
    }

    func testPairAddsActivatesAndPersists() {
        let defaults = freshDefaults()
        let store = HostStore(defaults: defaults)
        XCTAssertNil(store.activeHost)
        let host = store.pair(PairingPayload(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: "one", chatToken: "chat-one"))
        XCTAssertEqual(store.activeHost?.id, host.id)
        // The surfaces key their loads by the pairing, so the key has to
        // carry the tokens the sidecar and the host will be asked with.
        XCTAssertEqual(store.activeHost?.pairingKey, "\(host.id.uuidString)#chat-one#one")

        let reloaded = HostStore(defaults: defaults)
        XCTAssertEqual(reloaded.hosts.count, 1)
        XCTAssertEqual(reloaded.activeHost?.pendingLaunchToken, "one")
    }

    func testSuccessfulRecheckPersistsAndFailedRetriesKeepTheConfirmation() async throws {
        let defaults = freshDefaults()
        let firstCheck = Date(timeIntervalSince1970: 1_700_000_000)
        let host = ClutchHost(
            name: "Fixture", origin: URL(string: "https://fixture.example")!,
            status: .online, lastChecked: firstCheck
        )
        defaults.set(try JSONEncoder().encode([host]), forKey: HostStore.storageKey)
        let store = HostStore(defaults: defaults)

        await store.refreshStatuses(using: { _ in .online })
        let confirmed = try XCTUnwrap(store.activeHost?.lastConfirmedOnlineAt)
        XCTAssertGreaterThan(confirmed, firstCheck)
        XCTAssertEqual(HostStore(defaults: defaults).activeHost?.lastConfirmedOnlineAt, confirmed)

        await store.refreshStatuses(using: { _ in .offline })
        await store.refreshStatuses(using: { _ in .offline })
        XCTAssertEqual(store.activeHost?.status, .offline)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(store.activeHost?.lastChecked), confirmed)
        XCTAssertEqual(store.activeHost?.lastConfirmedOnlineAt, confirmed)

        await store.refreshStatuses(using: { _ in .notClutch })
        let reloaded = HostStore(defaults: defaults)
        XCTAssertEqual(reloaded.activeHost?.status, .notClutch)
        XCTAssertEqual(reloaded.activeHost?.lastConfirmedOnlineAt, confirmed)
    }

    func testStaleWindowSaveKeepsTheLatestProbeResult() throws {
        let defaults = freshDefaults()
        let store = HostStore(defaults: defaults)
        let host = store.pair(PairingPayload(name: "Fixture", origin: URL(string: "https://fixture.example")!, launchToken: nil))
        let window = HostStore(defaults: defaults, persistsActiveHost: false)
        XCTAssertNil(window.activeHost?.lastConfirmedOnlineAt)

        store.setStatus(.online, for: host.id)
        let confirmed = try XCTUnwrap(store.activeHost?.lastConfirmedOnlineAt)
        store.setStatus(.offline, for: host.id)
        let lastChecked = try XCTUnwrap(store.activeHost?.lastChecked)
        window.rename(host, to: "Renamed Fixture")
        XCTAssertEqual(window.activeHost?.lastConfirmedOnlineAt, confirmed)
        let reloaded = HostStore(defaults: defaults).activeHost
        XCTAssertEqual(reloaded?.lastConfirmedOnlineAt, confirmed)
        XCTAssertEqual(reloaded?.status, .offline)
        XCTAssertEqual(reloaded?.lastChecked, lastChecked)
    }

    func testAProbeFromAnOlderWindowDoesNotRestoreAReplacedPairing() async throws {
        let defaults = freshDefaults()
        let store = HostStore(defaults: defaults)
        var pairing = PairingPayload(name: "Fixture", origin: URL(string: "https://fixture.example")!, launchToken: nil)
        pairing.kind = .codeServer
        pairing.chatPort = 4381
        let host = store.pair(pairing)
        store.setStatus(.online, for: host.id)
        let window = HostStore(defaults: defaults, persistsActiveHost: false)

        // The probe starts against the pairing the window saw and comes back
        // after the repair, so its answer is about the pairing that was
        // replaced and must not mark the repaired one online.
        let gate = ProbeGate()
        let refresh = Task { @MainActor in
            await window.refreshStatuses(using: { _ in
                await gate.arrived()
                await gate.waitForRelease()
                return .online
            })
        }
        await gate.waitForArrival()
        pairing.chatPort = 4382
        let repaired = store.pair(pairing)
        await gate.release()
        await refresh.value

        let reloaded = try XCTUnwrap(HostStore(defaults: defaults).activeHost)
        XCTAssertEqual(reloaded.id, repaired.id)
        XCTAssertEqual(reloaded.chatPort, 4382)
        XCTAssertEqual(reloaded.status, .unknown)
        XCTAssertNil(reloaded.lastConfirmedOnlineAt)
    }

    func testRepairKeepsConfirmationForTheSameEndpointAndClearsItForANewOne() throws {
        let defaults = freshDefaults()
        let store = HostStore(defaults: defaults)
        var pairing = PairingPayload(name: "Fixture", origin: URL(string: "https://fixture.example")!, launchToken: nil)
        pairing.kind = .codeServer
        let host = store.pair(pairing)
        store.setStatus(.online, for: host.id)
        let confirmed = try XCTUnwrap(store.activeHost?.lastConfirmedOnlineAt)

        pairing.chatToken = "fixture-token"
        let refreshed = store.pair(pairing)
        XCTAssertEqual(refreshed.lastConfirmedOnlineAt, confirmed)
        XCTAssertEqual(refreshed.status, .unknown)
        XCTAssertNil(refreshed.lastChecked)
        pairing.chatPort = 4381
        XCTAssertNil(store.pair(pairing).lastConfirmedOnlineAt)
        XCTAssertNil(HostStore(defaults: defaults).activeHost?.lastConfirmedOnlineAt)
    }

    func testLegacyHostUsesLastCheckOnlyWhenItWasOnline() throws {
        func decode(_ status: HostStatus) throws -> ClutchHost {
            let json = """
            {"id":"\(UUID().uuidString)","name":"Fixture","origin":"https://fixture.example","status":"\(status.rawValue)","lastChecked":123}
            """
            return try JSONDecoder().decode(ClutchHost.self, from: Data(json.utf8))
        }

        XCTAssertEqual(try decode(.online).lastConfirmedOnlineAt, Date(timeIntervalSinceReferenceDate: 123))
        XCTAssertNil(try decode(.offline).lastConfirmedOnlineAt)
    }

    func testWebHostNativePortChangeClearsTheOldOnlineConfirmation() throws {
        let store = HostStore(defaults: freshDefaults())
        var pairing = PairingPayload(name: "Fixture Mac", origin: URL(string: "https://fixture.example:3180")!, launchToken: nil)
        let host = store.pair(pairing)
        store.setStatus(.online, for: host.id)
        XCTAssertNotNil(store.activeHost?.lastConfirmedOnlineAt)

        pairing.chatPort = 4381
        let repaired = store.pair(pairing)
        XCTAssertEqual(repaired.id, host.id)
        XCTAssertEqual(repaired.chatPort, 4381)
        XCTAssertEqual(repaired.status, .unknown)
        XCTAssertNil(repaired.lastConfirmedOnlineAt)
    }

    func testTheFirstRunResetHappensOnceForEachSetOfPreferences() {
        let preferences = self.freshDefaults()
        let other = self.freshDefaults()
        let arguments = ["-ClutchResetHosts"]

        HostStore.resetForFirstRun(defaults: preferences, arguments: arguments)
        let store = HostStore(defaults: preferences)
        store.pair(PairingPayload(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: "one", chatToken: "chat-one"))
        XCTAssertEqual(store.hosts.count, 1)

        // A second store over the same preferences must not clear the host
        // the first one paired.
        HostStore.resetForFirstRun(defaults: preferences, arguments: arguments)
        XCTAssertEqual(HostStore(defaults: preferences).hosts.count, 1)

        // A different set of preferences gets its own first run.
        let otherStore = HostStore(defaults: other)
        otherStore.pair(PairingPayload(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: "two", chatToken: "chat-two"))
        XCTAssertEqual(otherStore.hosts.count, 1)
        HostStore.resetForFirstRun(defaults: other, arguments: arguments)
        XCTAssertEqual(HostStore(defaults: other).hosts.count, 0)
    }

    func testTheTokensAreNotKeptInThePreferencesFile() {
        // The preferences file rides the device backup, so a token that can
        // drive a coding session stays out of it.
        let defaults = freshDefaults()
        let store = HostStore(defaults: defaults)
        let host = store.pair(PairingPayload(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: "one", chatToken: "chat-one"))
        let data = defaults.data(forKey: HostStore.storageKey)
        XCTAssertNotNil(data)
        let decoded = try? JSONDecoder().decode([ClutchHost].self, from: data ?? Data())
        XCTAssertEqual(decoded?.count, 1)
        XCTAssertNil(decoded?.first?.chatToken, "the chat token is in the preferences file")
        XCTAssertNil(decoded?.first?.pendingLaunchToken, "the launch token is in the preferences file")
        // The host itself is still there, and it still has its tokens.
        XCTAssertEqual(store.activeHost?.id, host.id)
        XCTAssertEqual(store.activeHost?.chatToken, "chat-one")
    }

    func testTheKeychainAccountsArePerHost() {
        let id = UUID()
        XCTAssertEqual(HostStore.chatAccount(for: id), "host.\(id.uuidString).chat")
        XCTAssertEqual(HostStore.launchAccount(for: id), "host.\(id.uuidString).launch")
        XCTAssertNotEqual(HostStore.chatAccount(for: id), HostStore.chatAccount(for: UUID()))
    }

    func testRepairSameOriginRefreshesTokenInsteadOfDuplicating() {
        let store = HostStore(defaults: freshDefaults())
        let first = store.pair(PairingPayload(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: "one", chatToken: "chat-one"))
        store.pair(PairingPayload(name: "Other", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: "two", chatToken: "chat-two"))
        XCTAssertEqual(store.hosts.count, 1)
        XCTAssertEqual(store.activeHost?.pendingLaunchToken, "two")
        XCTAssertEqual(store.activeHost?.name, "Mac")
        XCTAssertEqual(store.activeHost?.chatToken, "chat-two")
        // A re-pair hands the sidecar a new token, so the surfaces have to
        // load again with it.
        XCTAssertNotEqual(store.activeHost?.pairingKey, first.pairingKey)
    }

    func testRemoveActiveFallsBackToRemainingHost() {
        let store = HostStore(defaults: freshDefaults())
        let a = store.pair(PairingPayload(name: "A", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: nil))
        let b = store.pair(PairingPayload(name: "B", origin: URL(string: "https://b.example.ts.net:3180")!, launchToken: nil))
        XCTAssertEqual(store.activeHost?.id, b.id)
        store.remove(b)
        XCTAssertEqual(store.activeHost?.id, a.id)
    }

    func testChatTokenPersistsAndRefreshesOnRepair() {
        let defaults = freshDefaults()
        let store = HostStore(defaults: defaults)
        var payload = PairingPayload(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: "one")
        payload.chatToken = "chat-one"
        payload.chatPort = 3911
        store.pair(payload)
        XCTAssertEqual(store.activeHost?.chatToken, "chat-one")
        XCTAssertEqual(store.activeHost?.chatPort, 3911)

        let reloaded = HostStore(defaults: defaults)
        XCTAssertEqual(reloaded.activeHost?.chatToken, "chat-one")
        XCTAssertEqual(reloaded.activeHost?.chatPort, 3911)

        var repair = PairingPayload(name: "Other", origin: URL(string: "http://127.0.0.1:3180")!, launchToken: "two")
        repair.chatToken = "chat-two"
        store.pair(repair)
        XCTAssertEqual(store.hosts.count, 1)
        XCTAssertEqual(store.activeHost?.chatToken, "chat-two")
        // chatPort absent from the repair link: keep what the host has.
        XCTAssertEqual(store.activeHost?.chatPort, 3911)
    }

    func testPreChatArchiveDecodesWithNilChatToken() throws {
        let json = """
        {"id":"\(UUID().uuidString)","name":"Mac","origin":"http://127.0.0.1:3180","status":"online"}
        """.data(using: .utf8)!
        let host = try JSONDecoder().decode(ClutchHost.self, from: json)
        XCTAssertNil(host.chatToken)
        XCTAssertNil(host.pendingLaunchToken)
        XCTAssertEqual(host.chatPort, 3181)
        XCTAssertEqual(host.status, .online)
        // Archives written before server hosts existed decode as web hosts.
        XCTAssertEqual(host.kind, .web)
        XCTAssertFalse(host.isMiniMaxCodeOnly)
    }

    func testServerPairingPersistsKind() {
        let defaults = freshDefaults()
        let store = HostStore(defaults: defaults)
        var payload = PairingPayload(name: "jay-server", origin: URL(string: "https://jay-server.boa-roygbiv.ts.net:3181")!, launchToken: nil)
        payload.kind = .codeServer
        payload.chatToken = "chat-server"
        store.pair(payload)
        XCTAssertEqual(store.activeHost?.kind, .codeServer)
        XCTAssertTrue(store.activeHost?.isMiniMaxCodeOnly == true)

        let reloaded = HostStore(defaults: defaults)
        XCTAssertEqual(reloaded.activeHost?.kind, .codeServer)
    }
}

/// The working-folder recents behind the New Thread sheet and the Mac's
/// Working Folder menu.
final class RecentFoldersTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        let name = "RecentFoldersTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testAddRecordsNewestFirstDeduped() {
        let defaults = freshDefaults()
        let host = UUID()
        RecentFolderStore.add("/a", forHost: host, defaults: defaults)
        RecentFolderStore.add("/b", forHost: host, defaults: defaults)
        RecentFolderStore.add("/a", forHost: host, defaults: defaults)
        XCTAssertEqual(RecentFolderStore.recent(forHost: host, defaults: defaults), ["/a", "/b"])
    }

    func testSeedFillsGapsAndLeavesPicksFirst() {
        let defaults = freshDefaults()
        let host = UUID()
        RecentFolderStore.add("/picked", forHost: host, defaults: defaults)
        RecentFolderStore.seed(["/picked", "/mnt/fleet-extra/Code/Clutch", "  ", "/picked"], forHost: host, defaults: defaults)
        XCTAssertEqual(
            RecentFolderStore.recent(forHost: host, defaults: defaults),
            ["/picked", "/mnt/fleet-extra/Code/Clutch"]
        )
    }

    func testSeedCapsAtMaximum() {
        let defaults = freshDefaults()
        let host = UUID()
        RecentFolderStore.seed(["/a", "/b", "/c", "/d", "/e", "/f", "/g"], forHost: host, defaults: defaults)
        XCTAssertEqual(RecentFolderStore.recent(forHost: host, defaults: defaults).count, RecentFolderStore.maximum)
    }
}
