import Foundation
import SwiftUI
import XCTest
@testable import Clutch

/// The tap target floor, and the controls that have to reach it.
///
/// The floor is a finger target, so it belongs to the iOS app.  The Mac app
/// is driven by a pointer and its compact chrome is sized for one, so the
/// floor is not forced there.  The Mac branch of the modifier keeps the Mac
/// app at its native size, and the last test here is what holds it there.
final class TapTargetTests: XCTestCase {

    // MARK: - The floor

    /// The floor is forty four points, and the modifier that applies it
    /// lives on the design layer beside the token.
    func testTheFloorIsFortyFourPointsAndTheModifierIsOnTheDesignLayer() throws {
        XCTAssertEqual(ClutchMetric.minTapTarget, 44)

        // The modifier is applied here, so this file stops compiling if the
        // design layer ever loses it.
        let floored = Color.clear.clutchTapTarget()
        XCTAssertNotNil(floored as Any?)

        let theme = try XCTUnwrap(
            Self.themeSource(),
            "the design layer is not reachable from the test bundle"
        )
        XCTAssertTrue(
            theme.contains("func clutchTapTarget()"),
            "the design layer no longer carries the tap target modifier"
        )
    }

    /// The Mac branch of the modifier keeps the Mac app at its native size.
    ///
    /// The floor is a finger target.  A pointer finds a small control as
    /// easily as a large one, so forcing the floor on the Mac app would
    /// only make its compact chrome loose.
    func testTheMacBranchOfTheModifierDoesNotImposeTheFloor() throws {
        let theme = try XCTUnwrap(
            Self.themeSource(),
            "the design layer is not reachable from the test bundle"
        )
        let macBranch = try XCTUnwrap(
            Self.macBranch(of: theme),
            "the tap target modifier no longer has a Mac branch"
        )
        for forbidden in ["minTapTarget", "minWidth", "minHeight", "frame("] {
            XCTAssertFalse(
                macBranch.contains(forbidden),
                "the Mac branch must not impose the floor, but it names \(forbidden)"
            )
        }
    }

    // MARK: - The scan

    /// Every glyph only control reaches the floor.
    ///
    /// How the scan tells a target apart from the rest of the picture:
    ///
    /// * A decorative image is not a control.  The scan only looks inside a
    ///   Button, a Menu, a Toggle and a ShareLink, so an Image that merely
    ///   sits in a row is never visited and never flagged.
    /// * A static label is not a control either, for the same reason.  A
    ///   Text beside a button is read, not tapped.
    /// * A control that shows a title has a text sized target, so it is
    ///   left alone.  A button that says "Refresh Threads" is found by
    ///   reading it, not by aiming at a glyph.
    /// * What is left is a control whose whole visible content is one
    ///   symbol.  That is the target a finger has to find, so it has to
    ///   reach the floor: either the modifier, or a frame that is already
    ///   at least as big as the floor.
    ///
    /// The Mac app is driven by a pointer, so the controls only the Mac app
    /// compiles are counted and then left alone.
    func testEveryGlyphOnlyControlReachesTheTapTargetFloor() throws {
        let root = try XCTUnwrap(
            Self.iosSourceRoot(),
            "the ios source tree is not reachable from the test bundle"
        )
        let files = TapTargetScanner.swiftSources(under: root)
        XCTAssertFalse(files.isEmpty, "no Swift sources were found under \(root.path)")

        let sites = TapTargetScanner.scan(under: root)
        let glyphOnly = sites.filter { $0.glyphOnly && !$0.macOnly }
        XCTAssertGreaterThan(
            glyphOnly.count,
            0,
            "the scan found no glyph only controls, so it would pass without looking"
        )
        XCTAssertGreaterThan(
            sites.filter { $0.macOnly }.count,
            0,
            "the scan found no Mac only controls, so the Mac exemption is untested"
        )

        let offenders = glyphOnly.filter { !$0.floored }
        XCTAssertEqual(
            offenders.map { "\($0.file):\($0.line) (\($0.kind))" },
            [],
            "these glyph only controls reach no further than the glyph: "
                + offenders.map { "\($0.file):\($0.line)" }.joined(separator: ", ")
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

    /// The Mac half of the tap target modifier.
    ///
    /// The modifier holds one conditional, so the branch is the text
    /// between the else and the endif that closes it.
    private static func macBranch(of theme: String) -> String? {
        let lines = theme.components(separatedBy: .newlines)
        guard let start = lines.firstIndex(where: { $0.contains("func clutchTapTarget()") }) else {
            return nil
        }
        var level = 0
        var collecting = false
        var body: [String] = []
        for line in lines[(start + 1)...] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if") {
                level += 1
                continue
            }
            if trimmed.hasPrefix("#elseif") {
                continue
            }
            if trimmed.hasPrefix("#else") {
                if level == 1 { collecting = true }
                continue
            }
            if trimmed.hasPrefix("#endif") {
                if level == 1 { return collecting ? body.joined(separator: "\n") : nil }
                level -= 1
                continue
            }
            if level == 1 && collecting {
                body.append(line)
            }
        }
        return nil
    }
}

/// One interactive control the scan found.
private struct TapTargetSite {
    let file: String
    let line: Int
    let kind: String
    /// Whether the control shows a symbol and nothing else.
    let glyphOnly: Bool
    /// Whether the control is one only the Mac app compiles.
    let macOnly: Bool
    /// Whether the control already reaches the floor.
    let floored: Bool
}

/// Walks the Swift sources of the app and finds the interactive controls
/// that show a bare glyph and reach no further than the glyph itself.
private enum TapTargetScanner {

    static let controlKeywords = ["Button", "Toggle", "Menu", "ShareLink"]

    static let quote: Character = "\""
    static let backslash: Character = "\\"
    static let slash: Character = "/"
    static let star: Character = "*"
    static let newline: Character = "\n"
    static let dot: Character = "."
    static let colon: Character = ":"
    static let comma: Character = ","
    static let openParen: Character = "("
    static let closeParen: Character = ")"
    static let openBrace: Character = "{"
    static let closeBrace: Character = "}"

    // MARK: - The tree

    /// Every Swift source that can hold a control.
    ///
    /// The three trees the catalog item names are the ones walked, and the
    /// test folders are skipped so the test code itself is never counted.
    static func swiftSources(under root: URL) -> [URL] {
        let manager = FileManager.default
        let skip = ["Tests", "UITests", "MacUITests"]
        let wanted = ["App/Views", "Mac", "Shared"]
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
            if wanted.contains(where: { relative.hasPrefix($0 + "/") }) {
                files.append(url)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    static func relativePath(of file: URL, under root: URL) -> String {
        let bases = [root.path, root.resolvingSymlinksInPath().path].map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let paths = [file.path, file.resolvingSymlinksInPath().path]
        for path in paths {
            for base in bases where path.hasPrefix(base) {
                return String(path.dropFirst(base.count))
            }
        }
        return file.lastPathComponent
    }

    // MARK: - The scan

    /// Every control the scan looked at.
    static func scan(under root: URL) -> [TapTargetSite] {
        var sites: [TapTargetSite] = []
        for file in swiftSources(under: root) {
            guard let raw = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let chars = Array(raw)
            let masked = mask(chars)
            let macOnly = macOnlyMask(masked)
            let starts = lineStarts(chars)
            let relative = relativePath(of: file, under: root)
            let macOnlyFile = relative.hasPrefix("Mac/")
            for site in controlSites(masked) {
                let label = String(masked[site.labelRange])
                let chain = chainText(masked, from: site.chainStart)
                sites.append(
                    TapTargetSite(
                        file: relative,
                        line: lineNumber(lineStarts: starts, offset: site.offset),
                        kind: site.kind,
                        glyphOnly: isGlyphOnly(
                            label: label,
                            chain: chain,
                            hasVisibleTitle: site.hasVisibleTitle
                        ),
                        macOnly: macOnlyFile || macOnly[site.offset],
                        floored: hasFloor(label: label, chain: chain)
                    )
                )
            }
        }
        return sites
    }

    // MARK: - Masking

    /// Blanks the comments and the contents of the string literals, keeping
    /// every offset and both quotes.
    ///
    /// A word inside a string is text, not code, so masking it keeps the
    /// scan from reading a button name out of a label.  The quotes stay so
    /// a title can still be recognised as a title.
    static func mask(_ chars: [Character]) -> [Character] {
        var out = chars
        let n = chars.count
        var i = 0
        while i < n {
            let c = chars[i]
            if c == quote {
                var j = i + 1
                while j < n {
                    if chars[j] == backslash { j += 2; continue }
                    if chars[j] == quote { break }
                    j += 1
                }
                if j > i + 1 {
                    for k in (i + 1)...min(j, n - 1) { out[k] = " " }
                }
                i = j + 1
                continue
            }
            if c == slash, i + 1 < n, chars[i + 1] == slash {
                var j = i
                while j < n && chars[j] != newline { out[j] = " "; j += 1 }
                i = j
                continue
            }
            if c == slash, i + 1 < n, chars[i + 1] == star {
                var j = i
                while j < n, !(chars[j] == star && j + 1 < n && chars[j + 1] == slash) {
                    if chars[j] != newline { out[j] = " " }
                    j += 1
                }
                if j < n {
                    if chars[j] != newline { out[j] = " " }
                    if j + 1 < n { out[j + 1] = " " }
                }
                i = j + 2
                continue
            }
            i += 1
        }
        return out
    }

    // MARK: - Conditional compilation

    /// Marks every character the Mac app alone compiles.
    ///
    /// The Mac app is driven by a pointer, so the finger floor is not
    /// forced there.  A control inside one of these regions is left alone.
    static func macOnlyMask(_ chars: [Character]) -> [Bool] {
        var mask = [Bool](repeating: false, count: chars.count)
        var stack: [(mac: Bool, platform: Bool)] = []
        var lineStart = 0
        var index = 0
        let n = chars.count
        while index <= n {
            if index == n || chars[index] == newline {
                let lineEnd = index
                let text = String(chars[lineStart..<lineEnd]).trimmingCharacters(in: .whitespaces)
                switch directiveKind(text) {
                case .ifCondition:
                    let condition = String(text.dropFirst(3))
                    stack.append((mac: isMacCondition(condition), platform: isPlatformCondition(condition)))
                case .elseifCondition:
                    if !stack.isEmpty {
                        let condition = String(text.dropFirst(7))
                        stack[stack.count - 1] = (mac: isMacCondition(condition), platform: isPlatformCondition(condition))
                    }
                case .elseBranch:
                    if !stack.isEmpty {
                        if stack[stack.count - 1].platform {
                            stack[stack.count - 1].mac.toggle()
                        } else {
                            stack[stack.count - 1].mac = false
                        }
                    }
                case .endif:
                    if !stack.isEmpty { stack.removeLast() }
                case .none:
                    break
                }
                let mac = !stack.isEmpty && stack.allSatisfy { $0.mac }
                for k in lineStart..<min(lineEnd, n) { mask[k] = mac }
                lineStart = lineEnd + 1
            }
            index += 1
        }
        return mask
    }

    enum Directive {
        case none
        case ifCondition
        case elseifCondition
        case elseBranch
        case endif
    }

    static func directiveKind(_ text: String) -> Directive {
        if text.hasPrefix("#if") { return .ifCondition }
        if text.hasPrefix("#elseif") { return .elseifCondition }
        if text.hasPrefix("#else") { return .elseBranch }
        if text.hasPrefix("#endif") { return .endif }
        return .none
    }

    static func isPlatformCondition(_ condition: String) -> Bool {
        condition.contains("os(") || condition.contains("canImport(")
    }

    static func isMacCondition(_ condition: String) -> Bool {
        if condition.contains("os(macOS)") && !condition.contains("os(iOS)") && !condition.contains("||") {
            return true
        }
        if condition.contains("canImport(AppKit)") && !condition.contains("canImport(UIKit)") {
            return true
        }
        if condition.contains("!os(iOS)") && !condition.contains("os(macOS)") {
            return true
        }
        return false
    }

    // MARK: - Finding the controls

    /// One control, and where its label ends and its own modifiers begin.
    struct ControlSite {
        let kind: String
        let offset: Int
        let labelRange: Range<Int>
        let chainStart: Int
        /// Whether the control shows a title of its own, which makes it a
        /// control with words on it rather than a bare glyph.
        let hasVisibleTitle: Bool
    }

    static func controlSites(_ chars: [Character]) -> [ControlSite] {
        var sites: [ControlSite] = []
        let n = chars.count
        var i = 0
        while i < n {
            var matched = false
            for keyword in controlKeywords where matches(chars, i, keyword) {
                let after = i + keyword.count
                let before = i == 0 || !(isIdentChar(chars[i - 1]) || chars[i - 1] == dot)
                let next = after >= n || !isIdentChar(chars[after])
                if before && next, let site = parseSite(chars, kind: keyword, keywordStart: i, keywordEnd: after) {
                    sites.append(site)
                }
                i = after
                matched = true
                break
            }
            if !matched { i += 1 }
        }
        return sites
    }

    /// Reads one control: where its label ends and where its own modifiers
    /// begin.
    static func parseSite(
        _ chars: [Character],
        kind: String,
        keywordStart: Int,
        keywordEnd: Int
    ) -> ControlSite? {
        let n = chars.count
        let i = skipSpace(chars, keywordEnd)
        guard i < n else { return nil }
        var parenRange: Range<Int>?
        var visibleTitle = false
        var block: Range<Int>?
        if chars[i] == openParen {
            let close = matchPair(chars, i, openParen, closeParen)
            guard close > 0 else { return nil }
            parenRange = (i + 1)..<close
            let firstArgument = skipSpace(chars, i + 1)
            visibleTitle = firstArgument < close && chars[firstArgument] == quote
            let j = skipSpace(chars, close + 1)
            if j < n && chars[j] == openBrace {
                let end = matchPair(chars, j, openBrace, closeBrace)
                guard end > 0 else { return nil }
                block = j..<(end + 1)
            }
        } else if chars[i] == openBrace {
            let end = matchPair(chars, i, openBrace, closeBrace)
            guard end > 0 else { return nil }
            block = i..<(end + 1)
        } else {
            return nil
        }
        // A trailing label closure names the label outright.
        if let block {
            if let label = trailingLabel(chars, after: block.upperBound) {
                return ControlSite(
                    kind: kind,
                    offset: keywordStart,
                    labelRange: label,
                    chainStart: label.upperBound + 1,
                    hasVisibleTitle: false
                )
            }
        }
        if let block {
            // A titled button keeps its title in the parentheses and the
            // block is its action.  A button opened with arguments keeps
            // its label in the block.
            if visibleTitle, let parenRange {
                return ControlSite(
                    kind: kind,
                    offset: keywordStart,
                    labelRange: parenRange,
                    chainStart: block.upperBound,
                    hasVisibleTitle: true
                )
            }
            return ControlSite(
                kind: kind,
                offset: keywordStart,
                labelRange: (block.lowerBound + 1)..<(block.upperBound - 1),
                chainStart: block.upperBound,
                hasVisibleTitle: visibleTitle
            )
        }
        guard let parenRange else { return nil }
        return ControlSite(
            kind: kind,
            offset: keywordStart,
            labelRange: parenRange,
            chainStart: parenRange.upperBound + 1,
            hasVisibleTitle: visibleTitle
        )
    }

    /// The trailing label closure of a control, when it has one.
    static func trailingLabel(_ chars: [Character], after index: Int) -> Range<Int>? {
        let n = chars.count
        let at = skipSpace(chars, index)
        guard matches(chars, at, "label") else { return nil }
        let before = at == 0 || !(isIdentChar(chars[at - 1]) || chars[at - 1] == dot)
        guard before else { return nil }
        let colonIndex = skipSpace(chars, at + 5)
        guard colonIndex < n && chars[colonIndex] == colon else { return nil }
        let open = skipSpace(chars, colonIndex + 1)
        guard open < n && chars[open] == openBrace else { return nil }
        let end = matchPair(chars, open, openBrace, closeBrace)
        guard end > 0 else { return nil }
        return (open + 1)..<end
    }

    /// The control's own modifier chain, up to the next sibling.
    static func chainText(_ chars: [Character], from start: Int) -> String {
        var pieces: [String] = []
        let n = chars.count
        var i = start
        while true {
            var j = i
            while j < n, isSpace(chars[j]) { j += 1 }
            if j >= n || chars[j] != dot { break }
            var k = j
            var depth = 0
            while k < n {
                let ch = chars[k]
                if ch == openParen {
                    depth += 1
                } else if ch == closeParen {
                    depth -= 1
                    if depth == 0 { k += 1; break }
                } else if ch == newline && depth == 0 {
                    break
                }
                k += 1
            }
            let piece = String(chars[j..<k])
            pieces.append(piece)
            if piece.contains(openBrace) && !isBalanced(piece) { break }
            i = k
        }
        return pieces.joined(separator: " ")
    }

    // MARK: - The rules

    /// Whether the control shows a symbol and nothing else.
    ///
    /// A decorative image is an image that is not the whole label of a
    /// control, and a static label is a piece of text beside a control.
    /// Neither is a target the finger has to find, so a control counts only
    /// when its visible content is a glyph.
    static func isGlyphOnly(label: String, chain: String, hasVisibleTitle: Bool) -> Bool {
        let iconOnly = label.contains(".labelStyle(.iconOnly)") || chain.contains(".labelStyle(.iconOnly)")
        if iconOnly { return true }
        if hasVisibleTitle { return false }
        if containsCall(label, "Text") { return false }
        if containsCall(label, "Label") { return false }
        if containsCall(label, "Image") { return true }
        return false
    }

    /// Whether the control already reaches the floor.
    static func hasFloor(label: String, chain: String) -> Bool {
        if chain.contains(".clutchTapTarget()") || label.contains(".clutchTapTarget()") { return true }
        for text in [label, chain] {
            let dimensions = frameDimensions(text)
            let wide = dimensions.contains { ($0.dimension == "width" || $0.dimension == "minWidth") && $0.atFloor }
            let tall = dimensions.contains { ($0.dimension == "height" || $0.dimension == "minHeight") && $0.atFloor }
            if wide && tall { return true }
        }
        return false
    }

    static func frameDimensions(_ text: String) -> [(dimension: String, atFloor: Bool)] {
        let chars = Array(text)
        var found: [(dimension: String, atFloor: Bool)] = []
        var i = 0
        while i < chars.count {
            if chars[i] == dot, matches(chars, i, ".frame") {
                var j = i + 6
                while j < chars.count, chars[j] == " " { j += 1 }
                if j < chars.count, chars[j] == openParen {
                    let close = matchPair(chars, j, openParen, closeParen)
                    if close > 0 {
                        let arguments = String(chars[(j + 1)..<close])
                        for dimension in ["minWidth", "minHeight", "width", "height"] {
                            if let value = argumentValue(arguments, dimension) {
                                found.append((dimension, isFloorValue(value)))
                            }
                        }
                        i = close + 1
                        continue
                    }
                }
            }
            i += 1
        }
        return found
    }

    static func argumentValue(_ arguments: String, _ name: String) -> String? {
        let chars = Array(arguments)
        var i = 0
        while i < chars.count {
            if matches(chars, i, name) {
                var j = i + name.count
                while j < chars.count, chars[j] == " " { j += 1 }
                if j < chars.count, chars[j] == colon {
                    var k = j + 1
                    while k < chars.count, chars[k] == " " { k += 1 }
                    var value = ""
                    while k < chars.count, chars[k] != comma && chars[k] != closeParen {
                        value.append(chars[k])
                        k += 1
                    }
                    return value.trimmingCharacters(in: .whitespaces)
                }
            }
            i += 1
        }
        return nil
    }

    static func isFloorValue(_ value: String) -> Bool {
        if value.contains("minTapTarget") { return true }
        if let number = Double(value) { return number >= 44 }
        return false
    }

    // MARK: - Small helpers

    static func matches(_ chars: [Character], _ index: Int, _ text: String) -> Bool {
        let target = Array(text)
        guard index >= 0, index + target.count <= chars.count else { return false }
        for offset in 0..<target.count where chars[index + offset] != target[offset] {
            return false
        }
        return true
    }

    static func isIdentChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }

    static func isSpace(_ c: Character) -> Bool {
        c == " " || c == "\t" || c == newline || c == "\r"
    }

    static func skipSpace(_ chars: [Character], _ index: Int) -> Int {
        var j = index
        while j < chars.count, isSpace(chars[j]) { j += 1 }
        return j
    }

    static func matchPair(_ chars: [Character], _ open: Int, _ o: Character, _ c: Character) -> Int {
        var depth = 0
        var i = open
        while i < chars.count {
            if chars[i] == o {
                depth += 1
            } else if chars[i] == c {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return -1
    }

    static func isBalanced(_ text: String) -> Bool {
        text.filter { $0 == openBrace }.count == text.filter { $0 == closeBrace }.count
    }

    static func containsCall(_ text: String, _ name: String) -> Bool {
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if matches(chars, i, name) {
                let before = i == 0 || !(isIdentChar(chars[i - 1]) || chars[i - 1] == dot)
                var j = i + name.count
                while j < chars.count, chars[j] == " " { j += 1 }
                if before && j < chars.count && chars[j] == openParen {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    /// The offset every line starts at.
    static func lineStarts(_ chars: [Character]) -> [Int] {
        var starts = [0]
        for (index, char) in chars.enumerated() where char == newline {
            starts.append(index + 1)
        }
        return starts
    }

    /// The line a character offset falls on.
    static func lineNumber(lineStarts starts: [Int], offset: Int) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low + 1
    }
}
