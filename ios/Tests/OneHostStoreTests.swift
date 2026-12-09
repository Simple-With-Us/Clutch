import XCTest
@testable import Clutch

/// The one host store every window shares.
///
/// The hosts live in one list that every store reads and writes, so a pairing
/// made in one window shows up in all of them.  The host a window shows stays
/// the window's own choice.
@MainActor
final class OneHostStoreTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        let name = "OneHostStoreTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func payload(_ name: String, _ origin: String, token: String? = nil) -> PairingPayload {
        PairingPayload(name: name, origin: URL(string: origin)!, launchToken: token)
    }

    func testAWindowSeesTheHostAnotherWindowPaired() {
        let defaults = freshDefaults()
        let window = HostStore(defaults: defaults)
        let host = window.pair(payload("Mac", "http://127.0.0.1:3180", token: "one"))

        // A window opened after the pairing reads the same list.
        let other = HostStore(defaults: defaults)
        XCTAssertEqual(other.hosts.count, 1)
        XCTAssertEqual(other.hosts.first?.id, host.id)
        XCTAssertEqual(other.activeHost?.id, host.id)
    }

    func testAPairingInOneWindowShowsUpInTheWindowThatIsAlreadyOpen() {
        let defaults = freshDefaults()
        let window = HostStore(defaults: defaults)
        let other = HostStore(defaults: defaults)
        XCTAssertTrue(window.hosts.isEmpty)

        let host = other.pair(payload("Mac", "http://127.0.0.1:3180", token: "one"))

        // The window that was already open reads the same list.
        XCTAssertEqual(window.hosts.count, 1)
        XCTAssertEqual(window.hosts.first?.id, host.id)
    }

    func testARenameInOneWindowShowsUpInTheOther() {
        let defaults = freshDefaults()
        let window = HostStore(defaults: defaults)
        let other = HostStore(defaults: defaults)
        let host = other.pair(payload("Mac", "http://127.0.0.1:3180", token: "one"))

        window.rename(host, to: "Studio")

        XCTAssertEqual(other.hosts.first?.name, "Studio")
    }

    func testARemovalInOneWindowRemovesTheHostEverywhere() {
        let defaults = freshDefaults()
        let window = HostStore(defaults: defaults)
        let other = HostStore(defaults: defaults)
        let host = other.pair(payload("Mac", "http://127.0.0.1:3180", token: "one"))

        window.remove(host)

        XCTAssertTrue(other.hosts.isEmpty)
    }

    func testAThreadWindowKeepsItsOwnHostChoice() {
        let defaults = freshDefaults()
        let app = HostStore(defaults: defaults)
        let server = app.pair(payload("Server", "http://100.64.0.9:3180", token: "s"))
        let mac = app.pair(payload("Mac", "http://127.0.0.1:3180", token: "m"))
        app.activate(server)

        let window = HostStore(defaults: defaults, persistsActiveHost: false)
        guard let macInWindow = window.hosts.first(where: { $0.id == mac.id }) else {
            return XCTFail("the thread window should see the paired Mac")
        }
        window.activate(macInWindow)

        // The window shows the Mac;  the app keeps showing the server.
        XCTAssertEqual(window.activeHost?.id, mac.id)
        XCTAssertEqual(app.activeHost?.id, server.id)
        XCTAssertEqual(HostStore(defaults: defaults).activeHost?.id, server.id)
    }

    func testTheHostsAreWrittenOnce() {
        let defaults = freshDefaults()
        let window = HostStore(defaults: defaults)
        let other = HostStore(defaults: defaults)
        window.pair(payload("Mac", "http://127.0.0.1:3180", token: "one"))
        other.pair(payload("Mac", "http://127.0.0.1:3180", token: "two"))

        // One list, one host:  the second pairing refreshes the token of the
        // host that is already there.
        let data = defaults.data(forKey: HostStore.storageKey)
        let decoded = try? JSONDecoder().decode([ClutchHost].self, from: data ?? Data())
        XCTAssertEqual(decoded?.count, 1)
        XCTAssertEqual(window.hosts.count, 1)
        XCTAssertEqual(other.hosts.count, 1)
    }
}

