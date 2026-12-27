import XCTest
import Foundation
@testable import Clutch

/// J8: one empty state and one section header.
///
/// The empty state and the section header live in the design layer, and a
/// surface with nothing to show says it through them.  The copy stays
/// exactly where it was written; only the drawing moved.
final class EmptyStateTests: XCTestCase {

    // MARK: - The shared components

    func testTheEmptyStateKeepsTheCopyItWasGiven() {
        let content = ClutchEmptyStateContent.surface(
            title: "No Reminders",
            systemImage: "clock",
            description: "Reminders a thread creates for itself will show here."
        )
        XCTAssertEqual(
            content,
            .surface(title: "No Reminders", systemImage: "clock", description: "Reminders a thread creates for itself will show here.")
        )
    }

    func testTheInlineEmptyStateIsOneLineOfCopy() {
        XCTAssertEqual(
            ClutchEmptyStateContent.inline(text: "No threads added yet."),
            .inline(text: "No threads added yet.")
        )
    }

    func testTheSearchEmptyStateCarriesTheQuery() {
        XCTAssertEqual(ClutchEmptyStateContent.search(query: "clutch"), .search(query: "clutch"))
    }

    func testTheEmptyStateCarriesTheIdentifierItWasGiven() {
        let state = ClutchEmptyState(.inline(text: "No threads added yet."), accessibilityIdentifier: "clutch-project-empty")
        XCTAssertEqual(state.accessibilityIdentifier, "clutch-project-empty")
    }

    func testAnEmptyStateWithoutAnIdentifierCarriesNone() {
        let state = ClutchEmptyState(.inline(text: "No threads added yet."))
        XCTAssertNil(state.accessibilityIdentifier)
    }

    func testTheEmptyStateReadsBackTheContentItWasGiven() {
        let state = ClutchEmptyState(.surface(title: "Nothing Waiting", systemImage: "checkmark.circle", description: nil))
        XCTAssertEqual(state.content, .surface(title: "Nothing Waiting", systemImage: "checkmark.circle", description: nil))
    }

    func testTheSectionHeaderKeepsItsTitle() {
        XCTAssertEqual(ClutchSectionHeader("Needs You").title, "Needs You")
    }

    func testTheSectionHeaderCarriesTheIdentifierItWasGiven() {
        XCTAssertEqual(
            ClutchSectionHeader("Turn History On This Device", accessibilityIdentifier: "clutch-project-turn-history").accessibilityIdentifier,
            "clutch-project-turn-history"
        )
    }

    func testASectionHeaderWithoutAnIdentifierCarriesNone() {
        XCTAssertNil(ClutchSectionHeader("Needs You").accessibilityIdentifier)
    }

    // MARK: - The design layer

    func testTheDesignLayerHoldsBothComponents() throws {
        let theme = try source(of: "App/Design/ClutchTheme.swift")
        XCTAssertTrue(theme.contains("public struct ClutchEmptyState"))
        XCTAssertTrue(theme.contains("public struct ClutchSectionHeader"))
    }

    func testTheSharedComponentsHoldNoLiteralOfTheirOwn() throws {
        let theme = try source(of: "App/Design/ClutchTheme.swift")
        let parts = theme.components(separatedBy: "// MARK: - Empty state")
        let block = try XCTUnwrap(parts.last, "the theme has no empty-state section")
        let forbidden = [
            "\\.system\\(\\s*size:\\s*[0-9]",
            "cornerRadius:\\s*[0-9]",
            "\\bfont\\(\\s*\\.",
            "\\bColor\\(",
            "\\bFont\\(",
        ]
        for pattern in forbidden {
            let regex = try NSRegularExpression(pattern: pattern)
            XCTAssertEqual(
                regex.numberOfMatches(in: block, range: NSRange(block.startIndex..., in: block)),
                0,
                "the shared components draw with a literal of their own: \(pattern)"
            )
        }
    }

    func testTheSectionHeaderIsMarkedAsAHeader() throws {
        let theme = try source(of: "App/Design/ClutchTheme.swift")
        XCTAssertTrue(theme.contains(".accessibilityAddTraits(.isHeader)"))
    }

    // MARK: - The surfaces

    func testNoSurfaceDrawsTheSystemEmptyState() throws {
        for surface in Self.surfacesWithEmptyStates {
            let text = try source(of: surface)
            XCTAssertFalse(
                text.contains("ContentUnavailableView"),
                "\(surface) still draws the system empty state instead of the shared one"
            )
        }
    }

    func testEverySurfaceWithAnEmptyStateDrawsTheSharedOne() throws {
        for surface in Self.surfacesWithEmptyStates {
            let text = try source(of: surface)
            XCTAssertTrue(
                text.contains("ClutchEmptyState("),
                "\(surface) has no shared empty state"
            )
        }
    }

    func testEverySurfaceEmptyStateKeepsItsTitleAndSymbol() throws {
        for (surface, titles) in Self.surfaceEmptyStateTitles {
            let text = try source(of: surface)
            for title in titles {
                XCTAssertTrue(
                    text.contains(".surface(title: \"\(title)\""),
                    "\(surface) no longer shows the \"\(title)\" empty state through the shared component"
                )
            }
        }
    }

    func testEveryInlineEmptyStateKeepsItsLine() throws {
        for (surface, lines) in Self.inlineEmptyStateLines {
            let text = try source(of: surface)
            for line in lines {
                XCTAssertTrue(
                    text.contains(".inline(text: \"\(line)\")"),
                    "\(surface) no longer shows \"\(line)\" through the shared component"
                )
            }
        }
    }

    func testTheSearchEmptyStateIsTheSharedOne() throws {
        let text = try source(of: "App/Views/ThreadProjectsView.swift")
        XCTAssertTrue(text.contains(".search(query: query)"))
    }

    func testNoSurfaceDrawsItsOwnSectionHeader() throws {
        for surface in Self.surfacesWithSectionHeaders {
            let text = try source(of: surface)
            XCTAssertFalse(
                text.contains("Section(\""),
                "\(surface) still draws a section header of its own"
            )
            XCTAssertTrue(
                text.contains("ClutchSectionHeader("),
                "\(surface) has no shared section header"
            )
        }
    }

    func testEverySectionHeaderKeepsItsLabel() throws {
        for (surface, labels) in Self.sectionHeaderLabels {
            let text = try source(of: surface)
            for label in labels {
                XCTAssertTrue(
                    text.contains("ClutchSectionHeader(\"\(label)\""),
                    "\(surface) no longer shows the \"\(label)\" section header through the shared component"
                )
            }
        }
    }

    func testTheRailGroupHeaderIsTheSharedOne() throws {
        let text = try source(of: "App/Views/ThreadSidebar.swift")
        XCTAssertTrue(text.contains("ClutchSectionHeader(group.title.uppercased())"))
    }

    func testEmptyListsReuseNewThreadActionsAndClearOnlyTheirOwnFilter() throws {
        let home = try source(of: "App/Views/SessionsView.swift")
        let sidebar = try source(of: "App/Views/ThreadSidebar.swift")
        XCTAssertTrue(home.contains(#"Button(action: startNewThread)"#))
        XCTAssertTrue(home.contains(#"Button("Start First Thread", action: startNewThread)"#))
        XCTAssertTrue(home.contains(#"Button("Clear Search") { searchText = "" }"#))
        XCTAssertTrue(sidebar.contains(#"Button("Start First Thread", action: onNew)"#))
        XCTAssertTrue(sidebar.contains(#"Button("Clear Filter") { query = "" }"#))
    }

    // MARK: - The copy that must not drift

    func testEveryEmptyStateKeepsTheWordsItShowedBefore() throws {
        for (surface, phrases) in Self.copyThatMustSurvive {
            let text = try source(of: surface)
            for phrase in phrases {
                XCTAssertTrue(
                    text.contains(phrase),
                    "\(surface) no longer says \"\(phrase)\""
                )
            }
        }
    }

    func testTheIdentifiersTheInterfaceTestsQuerySurvive() throws {
        let projects = try source(of: "App/Views/ThreadProjectsView.swift")
        for identifier in ["clutch-project-turn-history", "clutch-project-model-comparison", "clutch-projects-title"] {
            XCTAssertTrue(projects.contains(identifier), "\(identifier) is gone from the projects view")
        }
    }

    func testTheWordsTheInterfaceTestsQuerySurvive() throws {
        let projects = try source(of: "App/Views/ThreadProjectsView.swift")
        XCTAssertTrue(projects.contains("No Recorded Turns In This Selection"))
    }

    // MARK: - The source itself

    /// The surfaces that draw an empty state.
    private static let surfacesWithEmptyStates = [
        "App/Views/ApprovalsView.swift",
        "App/Views/CronsView.swift",
        "App/Views/FilesView.swift",
        "App/Views/SessionsView.swift",
        "App/Views/ThreadProjectsView.swift",
        "App/Views/ThreadSidebar.swift",
        "Mac/MacThreadWindow.swift",
    ]

    /// The surfaces that draw a section header.
    private static let surfacesWithSectionHeaders = [
        "App/Views/ApprovalsView.swift",
        "App/Views/ThreadProjectsView.swift",
    ]

    /// The titles each surface's shared empty states carry.
    private static let surfaceEmptyStateTitles: [String: [String]] = [
        "App/Views/ApprovalsView.swift": ["Nothing Waiting"],
        "App/Views/CronsView.swift": ["Reminders Unavailable", "No Reminders"],
        "App/Views/FilesView.swift": ["Cannot Read the Folder", "Cannot Read the File"],
        "App/Views/SessionsView.swift": ["This Thread Is Not Running", "Pick A Thread"],
        "App/Views/ThreadProjectsView.swift": ["No Paired Hosts", "Host Not Paired", "No Threads Yet"],
        "App/Views/ThreadSidebar.swift": ["No Threads Match", "No Threads Yet"],
        "Mac/MacThreadWindow.swift": ["Host Is Unavailable"],
    ]

    /// The one-line empty states each surface shows.
    private static let inlineEmptyStateLines: [String: [String]] = [
        "App/Views/SessionsView.swift": [
            "No Threads Yet",
            "No Matching Threads",
        ],
        "App/Views/ThreadProjectsView.swift": [
            "Create a project to group threads from different hosts and coding tools.",
            "No threads added yet.",
            "No Recorded Turns In This Selection",
            "No Threads Match These Filters",
            "No threads found for this tool.",
            "No messages in this preview.",
            "No coding tools with saved threads are available on this host.",
            "No threads found for this tool.",
            "No threads match.",
        ],
    ]

    /// The section header labels each surface shows.
    private static let sectionHeaderLabels: [String: [String]] = [
        "App/Views/ApprovalsView.swift": ["Needs You", "Running"],
        "App/Views/ThreadProjectsView.swift": [
            "Pinned",
            "Threads",
            "Filters",
            "Coverage",
            "By Host And Tool",
            "Unavailable Sources",
            "Turn History On This Device",
            "Model Comparison",
            "Recorded Session Totals",
        ],
    ]

    /// The words each surface said before the move, so the move changed the
    /// drawing and not the copy.
    private static let copyThatMustSurvive: [String: [String]] = [
        "App/Views/ApprovalsView.swift": [
            "Nothing Waiting",
            "No approvals are waiting on this host.",
            "Needs You",
            "Running",
        ],
        "App/Views/CronsView.swift": [
            "Reminders Unavailable",
            "No Reminders",
            "Reminders a thread creates for itself will show here.",
            "Try Again",
        ],
        "App/Views/FilesView.swift": [
            "Cannot Read the Folder",
            "Cannot Read the File",
        ],
        "App/Views/ThreadProjectsView.swift": [
            "Create a project to group threads from different hosts and coding tools.",
            "No Paired Hosts",
            "Host Not Paired",
            "This thread belongs to \\(thread.hostName).",
            "No threads added yet.",
            "No Recorded Turns In This Selection",
            "No Threads Match These Filters",
            "No threads found for this tool.",
            "No messages in this preview.",
            "Pinned",
            "Threads",
            "Filters",
            "Coverage",
            "By Host And Tool",
            "Unavailable Sources",
            "Turn History On This Device",
            "Model Comparison",
            "Recorded Session Totals",
        ],
        "App/Views/SessionsView.swift": [
            "No Threads Yet",
            "No Matching Threads",
            "Clear Search",
            "Start First Thread",
        ],
        "App/Views/ThreadSidebar.swift": [
            "No Threads Yet",
            "Start a conversation on this host.",
            "Start First Thread",
            "No Threads Match",
            "Clear Filter",
        ],
        "Mac/MacThreadWindow.swift": [
            "Host Is Unavailable",
            "Pair this host again or open a new thread from the workspace.",
        ],
    ]

    /// The source of one file in the app tree.
    ///
    /// The tree is found from the path this file was compiled from, so the
    /// test reads the file it checks, and a tree that is not there fails the
    /// test rather than passing it quietly.
    private func source(of relativePath: String) throws -> String {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(relativePath)
        let data = try XCTUnwrap(
            FileManager.default.contents(atPath: file.path),
            "\(relativePath) is not reachable from the test bundle"
        )
        return String(decoding: data, as: UTF8.self)
    }
}
