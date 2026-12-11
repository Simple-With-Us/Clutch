import Foundation
import SwiftUI
import XCTest
@testable import Clutch

/// Reduce Motion, honoured everywhere the apps animate.
///
/// I3: the apps animate in a handful of places, and every one of them has
/// to read the Reduce Motion setting.  The shared helpers take the
/// animation away when the setting is on, the root view gates its card
/// transition on it, and the sweep below holds the whole tree to the same
/// rule so a new animation site cannot land ungated.
final class ReduceMotionTests: XCTestCase {

    // MARK: - The shared helpers

    /// The focus ring takes its animation away rather than shortening it.
    ///
    /// The ring belongs to focus and nothing else, so the setting removes
    /// it outright instead of making it faster.
    func testTheSharedHelperTakesTheAnimationAway() {
        XCTAssertNil(ClutchFocusRing.animation(reduceMotion: true))
        XCTAssertNotNil(ClutchFocusRing.animation(reduceMotion: false))
    }

    /// The shared view modifier reads the setting, so every surface that
    /// animates through it inherits the same rule.
    func testTheSharedModifierReadsTheSetting() throws {
        let theme = try XCTUnwrap(
            Self.themeSource(),
            "the design layer is not reachable from the test bundle"
        )
        XCTAssertTrue(
            theme.contains("@Environment(\\.accessibilityReduceMotion)"),
            "the design layer no longer reads the Reduce Motion setting"
        )
        XCTAssertTrue(
            theme.contains("content.animation(reduceMotion ? nil : animation"),
            "the shared modifier no longer takes the animation away under Reduce Motion"
        )
    }

    // MARK: - The root view

    /// The root view reads the setting and gates its transition on it.
    ///
    /// The gate card fades in over the surface it covers, and a fade is
    /// motion, so the transition is removed when the setting is on.
    func testTheRootViewGatesItsTransition() throws {
        let root = try XCTUnwrap(
            Self.iosSourceRoot(),
            "the ios source tree is not reachable from the test bundle"
        )
        let view = root.appendingPathComponent("App/Views/RootView.swift")
        let source = try String(contentsOf: view, encoding: .utf8)

        XCTAssertTrue(
            source.contains("@Environment(\\.accessibilityReduceMotion)"),
            "RootView.swift does not read the Reduce Motion setting"
        )

        let transitions = source
            .components(separatedBy: .newlines)
            .filter { $0.contains(".transition(") }
        XCTAssertFalse(transitions.isEmpty, "RootView.swift no longer carries a transition")
        for line in transitions {
            XCTAssertTrue(
                line.contains("reduceMotion"),
                "the transition in RootView.swift does not honour Reduce Motion: "
                    + line.trimmingCharacters(in: .whitespaces)
            )
        }
    }

    // MARK: - The sweep

    /// Every animation site in the tree honours the setting.
    ///
    /// How the sweep tells an animation site from the rest of the picture:
    ///
    /// * A site is a line that animates, transitions, or reaches for the
    ///   shared animation helper.  The helper is one, because it is the
    ///   animation a surface asks for by name.
    /// * A site passes when the site itself honours the setting:  the line
    ///   names it, or the line reaches for a helper that reads it, or the
    ///   expression the site is part of names either one.  A file that
    ///   reads the setting once is not enough:  an unrelated read in the
    ///   file would let a new ungated animation sit beside it and pass.
    /// * The focus ring is not counted on its own.  The ring fades with the
    ///   focus, and the fade is gated inside the modifier that draws it, so
    ///   the call site has nothing of its own to gate.
    /// * The design layer is left out too, because it owns the helpers the
    ///   rule leans on: it is where the setting is read, not where it is
    ///   applied.
    func testEveryAnimationSiteHonoursReduceMotion() throws {
        let root = try XCTUnwrap(
            Self.iosSourceRoot(),
            "the ios source tree is not reachable from the test bundle"
        )
        let files = Self.animationSources(under: root)
        XCTAssertFalse(files.isEmpty, "no Swift sources were found under \(root.path)")

        var sites = 0
        var ungated: [String] = []
        for file in files {
            let contents = try String(contentsOf: file, encoding: .utf8)
            let relative = Self.relativePath(of: file, under: root)
            let lines = contents.components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                guard Self.isAnimationSite(line) else { continue }
                sites += 1
                if Self.honoursTheSetting(lines, at: index) { continue }
                ungated.append("\(relative):\(index + 1)")
            }
        }

        XCTAssertGreaterThan(
            sites,
            0,
            "the sweep found no animation sites, so it would pass without looking"
        )
        XCTAssertEqual(
            ungated,
            [],
            "these animation sites do not honour Reduce Motion: "
                + ungated.joined(separator: ", ")
        )
    }

    // MARK: - The shared helper

    /// The shared helper is on the design layer, and a surface uses it.
    ///
    /// The helper carries the setting for the surfaces that do not need a
    /// transition of their own, so the design layer has to keep it and at
    /// least one call site has to reach for it.  The helper is generic over
    /// the value it watches, so the name is followed by the parameter list
    /// rather than by a parenthesis.
    func testTheSharedHelperExistsAndIsUsed() throws {
        let root = try XCTUnwrap(
            Self.iosSourceRoot(),
            "the ios source tree is not reachable from the test bundle"
        )
        let theme = try String(
            contentsOf: root.appendingPathComponent("App/Design/ClutchTheme.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            theme.contains("func clutchAnimation"),
            "the design layer no longer carries the shared animation helper"
        )

        let panel = try String(
            contentsOf: root.appendingPathComponent("App/Views/PlanPanel.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            panel.contains("clutchAnimation(ClutchMotion"),
            "the shared animation helper is no longer used at a call site"
        )
    }

    // MARK: - The sources

    /// The design layer, read from the checkout the tests were built from.
    private static func themeSource() -> String? {
        guard let iosFolder = iosSourceRoot() else { return nil }
        let theme = iosFolder.appendingPathComponent("App/Design/ClutchTheme.swift")
        return try? String(contentsOf: theme, encoding: .utf8)
    }

    /// The ios source tree, found from the path this file was compiled
    /// from.  Returns nil when the tree is not reachable, which is the case
    /// when the tests run somewhere other than the checkout.
    private static func iosSourceRoot() -> URL? {
        let manager = FileManager.default
        let testsFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for folder in [testsFolder, testsFolder.resolvingSymlinksInPath()] {
            let iosFolder = folder.deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            let appFolder = iosFolder.appendingPathComponent("App")
            if manager.fileExists(atPath: appFolder.path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return iosFolder
            }
        }
        return nil
    }

    /// Every Swift source that can hold an animation site.
    ///
    /// The app tree and the Mac tree are the ones walked, and the test
    /// folders are skipped so the test code itself is never counted.
    private static func animationSources(under root: URL) -> [URL] {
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
            guard url.pathExtension == "swift" else { continue }
            let relative = relativePath(of: url, under: root)
            let wanted = relative.hasPrefix("App/") || relative.hasPrefix("Mac/")
            // The design layer owns the helpers the rule leans on, so it is
            // where the setting is read rather than where it is applied.
            let excluded = relative == "App/Design/ClutchTheme.swift"
            if wanted && !excluded {
                files.append(url)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    /// The path of a file relative to the tree it was found in.
    private static func relativePath(of file: URL, under root: URL) -> String {
        let bases = [root.path, root.resolvingSymlinksInPath().path].map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let paths = [file.path, file.resolvingSymlinksInPath().path]
        for path in paths {
            for base in bases where path.hasPrefix(base) {
                return String(path.dropFirst(base.count))
            }
        }
        return file.lastPathComponent
    }

    /// Whether a line animates, transitions, or reaches for the shared
    /// animation helper.
    private static func isAnimationSite(_ line: String) -> Bool {
        for marker in ["withAnimation(", ".animation(", ".transition(", ".clutchAnimation("] {
            if line.contains(marker) { return true }
        }
        return false
    }

    /// Whether a line names the setting or one of the helpers that read it.
    ///
    /// The shared helper counts, because it reads the setting itself: a
    /// surface that animates through it is already gated, whatever
    /// animation it asks the helper for.
    private static func namesTheSetting(_ line: String) -> Bool {
        return line.contains("reduceMotion")
            || line.contains("ClutchMotion")
            || line.contains("ClutchFocusRing")
            || line.contains("clutchAnimation")
    }

    /// How many lines around a site the site's own expression can span.
    ///
    /// A site is a call, and a call is usually written across more than one
    /// line:  the animation is named on one line and the setting that
    /// takes it away on the next.
    private static let expressionReach = 3

    /// Whether the animation at `index` honours Reduce Motion.
    ///
    /// The site is judged on its own expression and not on the file it
    /// lives in.  A file that reads the setting once is a file that knows
    /// about it, but it says nothing about the animation next to it:  a
    /// new animation that does not honour the setting has to fail here,
    /// even in a file that already honours it somewhere else.
    ///
    /// The site's own lines are read, so an expression written across
    /// several lines is judged whole.  A helper counts as well, because a
    /// helper that reads the setting is the gate:  a surface that animates
    /// through it is gated whatever animation it asks for.
    private static func honoursTheSetting(_ lines: [String], at index: Int) -> Bool {
        let last = min(index + expressionReach, lines.count - 1)
        guard index <= last else { return false }
        for line in lines[index...last] {
            if Self.namesTheSetting(line) { return true }
        }
        return false
    }
}
