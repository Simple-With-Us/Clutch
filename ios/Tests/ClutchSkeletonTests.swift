import XCTest
import SwiftUI
@testable import Clutch

/// J7: loading skeletons instead of a blank surface.
///
/// A skeleton draws the shape of the content that is coming, in the tokens
/// that content uses, so a surface holds its layout while it loads.  The
/// tests below hold the shape, the token fidelity, the Reduce Motion gate,
/// the Dynamic Type rule, and the surfaces that draw them.
final class ClutchSkeletonTests: XCTestCase {

    // MARK: - The shared layer

    /// One placeholder row per item that is coming, and never a negative
    /// number of them.
    func testThePlaceholderHoldsOneRowPerItemThatIsComing() {
        XCTAssertEqual(ClutchSkeleton.rowCount(for: 6), 6)
        XCTAssertEqual(ClutchSkeleton.rowCount(for: 1), 1)
        XCTAssertEqual(ClutchSkeleton.rowCount(for: 0), 0)
        XCTAssertEqual(ClutchSkeleton.rowCount(for: -4), 0)
    }

    /// The pulse takes its animation away under Reduce Motion.
    ///
    /// The pulse is a courtesy, not information, so the setting removes it
    /// outright instead of making it faster.
    func testThePulseTakesItsAnimationAwayUnderReduceMotion() {
        XCTAssertNil(ClutchSkeleton.animation(reduceMotion: true))
        XCTAssertNotNil(ClutchSkeleton.animation(reduceMotion: false))
    }

    /// The placeholder holds still under Reduce Motion.
    ///
    /// Every phase draws the same opacity, so a surface that is loading
    /// does not shimmer for a reader who asked for no motion.
    func testThePlaceholderHoldsStillUnderReduceMotion() {
        for phase in [0.0, 0.25, 0.5, 0.75, 1.0] {
            XCTAssertEqual(
                ClutchSkeleton.opacity(phase: phase, reduceMotion: true),
                ClutchSkeleton.restingOpacity,
                "the placeholder moved on phase \(phase) under Reduce Motion"
            )
        }
    }

    /// The pulse runs between the two opacities the layer names.
    func testThePlaceholderPulsesBetweenItsOwnOpacities() {
        XCTAssertEqual(ClutchSkeleton.opacity(phase: 0, reduceMotion: false), ClutchSkeleton.restingOpacity)
        XCTAssertEqual(ClutchSkeleton.opacity(phase: 1, reduceMotion: false), ClutchSkeleton.peakOpacity)
        XCTAssertEqual(
            ClutchSkeleton.opacity(phase: 0.5, reduceMotion: false),
            (ClutchSkeleton.restingOpacity + ClutchSkeleton.peakOpacity) / 2,
            accuracy: 0.0001
        )
    }

    /// The pulse never runs past its own range.
    func testThePlaceholderNeverRunsPastItsOwnRange() {
        XCTAssertEqual(ClutchSkeleton.opacity(phase: -1, reduceMotion: false), ClutchSkeleton.restingOpacity)
        XCTAssertEqual(ClutchSkeleton.opacity(phase: 4, reduceMotion: false), ClutchSkeleton.peakOpacity)
    }

    /// The line takes a share of the room the row has.
    func testThePlaceholderLineTakesAShareOfTheRoomItHas() {
        XCTAssertEqual(ClutchSkeleton.lineWidth(available: 200, share: 0.5), 100, accuracy: 0.001)
        XCTAssertEqual(ClutchSkeleton.lineWidth(available: 200, share: 0), 0, accuracy: 0.001)
        XCTAssertEqual(ClutchSkeleton.lineWidth(available: 0, share: 0.5), 0, accuracy: 0.001)
    }

    /// The line never draws wider than the reading measure, so a
    /// placeholder in a wide window is not wider than the text that
    /// replaces it.
    func testThePlaceholderLineNeverDrawsWiderThanTheReadingMeasure() {
        XCTAssertEqual(
            ClutchSkeleton.lineWidth(available: 2_000, share: 1),
            ClutchReadingColumn.maximumWidth,
            accuracy: 0.001
        )
    }

    /// The placeholder draws with the tokens the content it stands in for
    /// draws with:  the same radius, the same gaps.
    func testThePlaceholderUsesTheContentTokens() {
        XCTAssertEqual(ClutchSkeleton.radius, ClutchRadius.control)
        XCTAssertEqual(ClutchSkeleton.bubbleRadius, ClutchRadius.bubble)
        XCTAssertEqual(ClutchSkeleton.rowGap, ClutchSpacing.hair)
        XCTAssertEqual(ClutchSkeleton.listGap, ClutchSpacing.base)
    }

    // MARK: - The design layer

    func testTheDesignLayerHoldsTheSkeleton() throws {
        let theme = try source(of: "App/Design/ClutchTheme.swift")
        XCTAssertTrue(theme.contains("public enum ClutchSkeleton"))
        XCTAssertTrue(theme.contains("public struct ClutchSkeletonLine"))
        XCTAssertTrue(theme.contains("public struct ClutchSkeletonRow"))
        XCTAssertTrue(theme.contains("public struct ClutchSkeletonList"))
        XCTAssertTrue(theme.contains("public struct ClutchSkeletonBubble"))
        XCTAssertTrue(theme.contains("public struct ClutchSkeletonTranscript"))
        XCTAssertTrue(theme.contains("public struct ClutchSkeletonPlan"))
        XCTAssertTrue(theme.contains("public struct ClutchSkeletonPlanStep"))
    }

    /// The skeleton holds no fixed size of its own.
    ///
    /// A fixed point size would freeze the placeholder:  the text it
    /// stands in for grows with the reader's text size, and the
    /// placeholder has to grow with it.
    func testTheSkeletonSectionHoldsNoFixedSizeOfItsOwn() throws {
        let block = try skeletonSection()
        for pattern in ["\\.system\\(\\s*size:\\s*[0-9]", "cornerRadius:\\s*[0-9]"] {
            let regex = try NSRegularExpression(pattern: pattern)
            XCTAssertEqual(
                regex.numberOfMatches(in: block, range: NSRange(block.startIndex..., in: block)),
                0,
                "the skeleton draws with a fixed size of its own: \(pattern)"
            )
        }
    }

    /// The height of a placeholder line comes from the type role.
    ///
    /// The line is drawn as a text in the role it stands in for, and the
    /// role's own metrics are the height, which is what makes the
    /// placeholder track Dynamic Type.
    func testThePlaceholderTakesItsHeightFromTheTypeRole() throws {
        let block = try skeletonSection()
        XCTAssertTrue(block.contains(".font(role)"))
        XCTAssertTrue(block.contains("Text(\"Ag\")"))
    }

    /// The pulse reads Reduce Motion in the layer that draws it.
    ///
    /// The gate belongs to the layer, the way the focus ring's fade does,
    /// so a call site has nothing of its own to gate.
    func testThePulseReadsReduceMotionInTheDesignLayer() throws {
        let block = try skeletonSection()
        XCTAssertTrue(block.contains("@Environment(\\.accessibilityReduceMotion)"))
        XCTAssertTrue(block.contains("PhaseAnimator"))
    }

    /// The placeholder is decorative:  it carries one label and hides its
    /// blocks, so VoiceOver hears a loading state rather than an empty
    /// list.
    func testThePlaceholderIsLabelledAndItsBlocksAreHidden() throws {
        let block = try skeletonSection()
        XCTAssertTrue(block.contains(".accessibilityElement(children: .ignore)"))
        XCTAssertTrue(block.contains(".accessibilityLabel(label)"))
        XCTAssertTrue(block.contains(".accessibilityHidden(true)"))
    }

    // MARK: - The surfaces

    /// Every loading surface draws the shared skeleton.
    func testEveryLoadingSurfaceDrawsTheSharedSkeleton() throws {
        for surface in Self.skeletonSurfaces {
            let text = try source(of: surface.path)
            XCTAssertTrue(
                text.contains(surface.marker),
                "\(surface.path) does not draw the shared skeleton"
            )
        }
    }

    /// The spinners these surfaces used to draw are gone.
    ///
    /// A spinner says that something is happening and nothing about what
    /// is coming, so the surface jumps when the content lands.
    func testNoLoadingSurfaceDrawsABareSpinnerAnyMore() throws {
        for spinner in Self.spinnersThatAreGone {
            let text = try source(of: spinner.path)
            XCTAssertFalse(
                text.contains(spinner.marker),
                "\(spinner.path) still draws \(spinner.marker)"
            )
        }
    }

    /// Each placeholder names the surface it is standing in for.
    func testEachPlaceholderNamesItsSurface() throws {
        for surface in Self.skeletonSurfaces {
            let text = try source(of: surface.path)
            XCTAssertTrue(
                text.contains("label: \""),
                "\(surface.path) does not name the surface it is loading"
            )
        }
    }

    /// A list that stands in for rows draws those rows in their own roles.
    ///
    /// The rows in these lists are a title and a line under it, and the
    /// roles differ from list to list, so the placeholder takes the roles
    /// the rows use rather than one fixed size.
    func testTheListPlaceholdersTakeTheRolesOfTheRowsTheyStandInFor() throws {
        for surface in Self.listsThatNameTheirRoles {
            let text = try source(of: surface.path)
            XCTAssertTrue(
                text.contains("titleRole: ClutchFont.\(surface.titleRole)"),
                "\(surface.path) does not draw its placeholder title in \(surface.titleRole)"
            )
            XCTAssertTrue(
                text.contains("metaRole: ClutchFont.\(surface.metaRole)"),
                "\(surface.path) does not draw its placeholder meta line in \(surface.metaRole)"
            )
        }
    }

    /// The thread rail's rows keep the roles the layer defaults to.
    func testTheThreadRailPlaceholderUsesTheThreadRowRoles() throws {
        let block = try skeletonSection()
        XCTAssertTrue(block.contains("titleRole: Font = ClutchFont.caption"))
        XCTAssertTrue(block.contains("metaRole: Font = ClutchFont.micro"))
    }

    /// The plan placeholder draws the plan's own step, and the empty state
    /// still says what it said when there is no plan.
    func testThePlanPlaceholderStandsInForThePlanSteps() throws {
        let block = try skeletonSection()
        XCTAssertTrue(block.contains("ClutchSkeletonLine(role: ClutchFont.caption, share: share)"))

        let inspector = try source(of: "Mac/MacInspector.swift")
        XCTAssertTrue(inspector.contains("ClutchSkeletonPlan(label: \"Loading Plan\")"))
        XCTAssertTrue(inspector.contains("empty(\"The engine has not reported a plan.\")"))
        XCTAssertTrue(inspector.contains("if isLoading {"))
    }

    /// The Mac inspector is told when the thread is still loading.
    func testTheInspectorIsToldWhenTheThreadIsLoading() throws {
        let mac = try source(of: "Mac/ChatViewMac.swift")
        XCTAssertTrue(mac.contains("isLoading: phase == .loading"))
    }

    // MARK: - The sources

    /// The surfaces that draw a skeleton, and the call they make.
    private static let skeletonSurfaces: [(path: String, marker: String)] = [
        ("App/Views/ThreadSidebar.swift", "ClutchSkeletonList(label: \"Loading Threads\", gap: ClutchSpacing.hair)"),
        ("App/Views/SessionsView.swift", "ClutchSkeletonList("),
        ("App/Views/ThreadProjectsView.swift", "ClutchSkeletonList("),
        ("App/Views/SessionThreadView.swift", "ClutchSkeletonTranscript(label: \"Loading Thread\")"),
        ("Mac/ChatViewMac.swift", "ClutchSkeletonTranscript(label: \"Loading Thread\")"),
        ("Mac/MacInspector.swift", "ClutchSkeletonPlan(label: \"Loading Plan\")"),
    ]

    /// The spinners the skeleton replaced.
    private static let spinnersThatAreGone: [(path: String, marker: String)] = [
        ("App/Views/ThreadSidebar.swift", "ProgressView(\"Loading Threads…\")"),
        ("Mac/ChatViewMac.swift", "ProgressView(\"Loading thread…\")"),
    ]

    /// The lists whose rows name their own roles, and the roles they use.
    private static let listsThatNameTheirRoles: [(path: String, titleRole: String, metaRole: String)] = [
        ("App/Views/SessionsView.swift", "body", "caption"),
        ("App/Views/ThreadProjectsView.swift", "body", "caption"),
        ("Mac/ChatViewMac.swift", "body", "caption"),
    ]

    /// The skeleton section of the design layer.
    private func skeletonSection() throws -> String {
        let theme = try source(of: "App/Design/ClutchTheme.swift")
        let parts = theme.components(separatedBy: "// MARK: - Skeleton")
        let block = try XCTUnwrap(parts.last, "the theme has no skeleton section")
        XCTAssertGreaterThan(block.count, 500, "the skeleton section is empty")
        return block
    }

    /// The source of one file in the app tree.
    ///
    /// The tree is found from the path this file was compiled from, so the
    /// test reads the file it checks, and a tree that is not there fails
    /// the test rather than passing it quietly.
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
