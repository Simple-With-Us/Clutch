import XCTest
@testable import Clutch

/// The state a relaunch restores.
///
/// The tab, the open thread and the composer draft all ride the scene, so a
/// relaunch that restores the scene finds them where the owner left them.
final class SceneRestorationTests: XCTestCase {
    private let hostId = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let otherHostId = UUID(uuidString: "66666666-7777-8888-9999-000000000000")!

    // MARK: - The tab

    func testARestoredTabLandsOnATabTheHostStillOffers() {
        let web = ClutchHost(name: "Mac", origin: URL(string: "http://127.0.0.1:3180")!)
        let code = ClutchHost(name: "MiniMax", origin: URL(string: "http://127.0.0.1:3180")!, kind: .codeServer)
        // The scene restores the tab the owner left on, and a host that
        // takes a tab away moves the selection rather than showing nothing.
        XCTAssertEqual(HostTabs.clamp(3, for: web, platform: .phone), 3)
        XCTAssertEqual(HostTabs.clamp(1, for: code, platform: .phone), 1)
        XCTAssertEqual(HostTabs.clamp(2, for: code, platform: .phone), HostTabs.workspace)
        XCTAssertEqual(HostTabs.clamp(1, for: code, platform: .mac), HostTabs.workspace)
    }

    // MARK: - The open thread

    func testAnOpenThreadSurvivesTheSceneValue() {
        let value = HomeSelection.sceneValue(hostId: hostId, selection: .thread("session-1", engine: "muse"))
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: value, hostId: hostId),
            .thread("session-1", engine: "muse")
        )
    }

    func testAThreadOnTheSidebarEngineSurvivesTheSceneValue() {
        // A thread opened from the list names no engine, and it has to come
        // back that way:  naming the sidebar's engine would pin the thread
        // to an engine the owner may have moved off later.
        let value = HomeSelection.sceneValue(hostId: hostId, selection: .thread("session-1", engine: nil))
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: value, hostId: hostId),
            .thread("session-1", engine: nil)
        )
    }

    func testTheOtherSurfacesSurviveTheSceneValue() {
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: HomeSelection.sceneValue(hostId: hostId, selection: .quickChat), hostId: hostId),
            .quickChat
        )
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: HomeSelection.sceneValue(hostId: hostId, selection: .approvals), hostId: hostId),
            .approvals
        )
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: HomeSelection.sceneValue(hostId: hostId, selection: .crons), hostId: hostId),
            .crons
        )
    }

    func testNothingOpenIsNothing() {
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: HomeSelection.sceneValue(hostId: hostId, selection: .none), hostId: hostId),
            .none
        )
        XCTAssertEqual(HomeSelection.selection(sceneValue: "", hostId: hostId), .none)
    }

    func testAThreadOfAnotherHostIsNotOpened() {
        // The thread ids belong to the host that issued them, so one carried
        // over to another host is a different conversation.
        let value = HomeSelection.sceneValue(hostId: hostId, selection: .thread("session-1", engine: "mcode"))
        XCTAssertEqual(HomeSelection.selection(sceneValue: value, hostId: otherHostId), .none)
    }

    func testAThreadIdWithASeparatorInItSurvives() {
        let id = "session\u{1F}1"
        let value = HomeSelection.sceneValue(hostId: hostId, selection: .thread(id, engine: "mcode"))
        XCTAssertEqual(
            HomeSelection.selection(sceneValue: value, hostId: hostId),
            .thread(id, engine: "mcode")
        )
    }

    func testAnUnknownSceneValueIsNothing() {
        XCTAssertEqual(HomeSelection.selection(sceneValue: "nonsense", hostId: hostId), .none)
    }

    // MARK: - The draft

    func testADraftSurvivesTheSceneValue() {
        let value = DraftStore.sceneValue(text: "Fix the parser first", thread: "host#session")
        XCTAssertEqual(DraftStore.sceneDraft(stored: value, thread: "host#session"), "Fix the parser first")
    }

    func testADraftOfAnotherThreadIsNotRestored() {
        // A draft restored into another thread would put the owner's own
        // sentence in the wrong conversation.
        let value = DraftStore.sceneValue(text: "Fix the parser first", thread: "host#session-a")
        XCTAssertNil(DraftStore.sceneDraft(stored: value, thread: "host#session-b"))
    }

    func testAClearedComposerIsNotTheSameAsNothing() {
        // The empty text is a composer the owner cleared, and it clears the
        // store's copy with it;  nothing at all leaves the store's copy be.
        let cleared = DraftStore.sceneValue(text: "", thread: "host#session")
        XCTAssertEqual(DraftStore.sceneDraft(stored: cleared, thread: "host#session"), "")
        XCTAssertNil(DraftStore.sceneDraft(stored: "", thread: "host#session"))
    }
}
