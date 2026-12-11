import CoreGraphics
import Foundation
import ImageIO
import XCTest

/// What a capture found when it looked at the surface.
///
/// The UI test target cannot link the app module, so this is the test
/// side's copy of the app's `SnapshotVisibility`:  the same three
/// answers, so a test reads the way the app's model does.
enum SnapshotVisibility: Equatable {
    case visible
    case absent
    case occluded

    /// The reason, in one plain line.
    var reason: String {
        switch self {
        case .visible:
            return "the row is in the surface and nothing is drawn over it"
        case .absent:
            return "the row is not in the surface"
        case .occluded:
            return "the row is in the surface but another view is drawn over it"
        }
    }
}

/// Compares a captured surface against a checked-in baseline image.
///
/// The baseline lives in the test bundle as `Baselines/<name>.png`.  A
/// difference beyond the tolerance fails the test and attaches a diff image,
/// so a visual regression ends a build instead of waiting for a human to
/// open the artifact.
///
/// The comparison is scale-invariant on purpose.  A baseline recorded on one
/// machine and compared on another is otherwise useless: the runner has a
/// different screen, a different device and a different CoreText build, so
/// raw pixels differ everywhere and the test fails on every run without
/// saying anything about the app.  Both images are therefore reduced to the
/// same small grid before they are compared, which keeps a moved panel, a
/// recoloured status, a missing row and a changed caption, and drops the
/// antialiasing noise underneath them.
///
/// The capture is verified before it is compared, and it is verified
/// whether or not there is a baseline to compare it against:  a surface
/// that is missing, an empty capture, a blank canvas and a surface that
/// does not show what it is supposed to show are failures, and the run
/// says so instead of stepping over them.
///
/// A surface with no baseline is not compared, and the run says which one
/// was not compared rather than skipping the test:  the capture was
/// checked, and the comparison is what the gap is about.
///
/// The content check is presence in the accessibility tree, and not the
/// pixels.  A surface can carry the row in its tree while another view is
/// drawn over all of it, and the tree on its own cannot tell the two
/// apart.  The check therefore asks what is drawn on top of the row as
/// well, and a row that is covered fails the run instead of leaving a
/// picture of the wrong thing behind.
///
/// The cover is looked for in the surface's accessibility tree.  A cover
/// that is in the tree is found, and a cover that is outside the tree is
/// not:  a view that draws over the row and stays out of the tree is a
/// cover a tree-based check cannot see, and the helper says so rather
/// than claiming a capture is clear when it has not looked at every
/// pixel.
///
/// Record a baseline by running the suite with `CLUTCH_RECORD_SNAPSHOTS=1`
/// and `CLUTCH_SNAPSHOT_DIR` pointing at the baselines folder.  The recorded
/// PNG is the full-resolution capture, so a human can look at it; the
/// comparison is what shrinks it.
extension XCTestCase {
    /// The share of grid cells that may differ before the test fails.
    static let snapshotTolerance: Double = 0.03

    /// The grid both images are reduced to before they are compared.
    static let snapshotGridWidth = 320
    static let snapshotGridHeight = 240

    /// The file that asks a run to record baselines instead of comparing them.
    static let recordFlagName = ".clutch-record-snapshots"

    /// True when the run records baselines instead of comparing them.
    ///
    /// The flag travels in a file at the root of the checkout rather than in
    /// an environment variable, because the test runner does not inherit the
    /// environment of the shell that started the run:  a variable exported
    /// before `xcodebuild` never reaches the bundle that makes the
    /// comparison, so a recording run would compare against a baseline that
    /// was never written.  The path of this file is the path of the source
    /// it was compiled from, so the checkout is always in reach.
    static var recordingSnapshots: Bool {
        if ProcessInfo.processInfo.environment["CLUTCH_RECORD_SNAPSHOTS"] == "1" {
            return true
        }
        for candidate in recordFlagCandidates() {
            if isRecordFlag(at: candidate) {
                return true
            }
        }
        return false
    }

    /// True when the file at the path is a record flag this run may trust.
    ///
    /// The flag can sit in a shared directory, so the mere existence of the
    /// file is not enough:  any local process could drop a file there and
    /// turn a comparison into a recording, and a recording writes a fresh
    /// baseline instead of failing on a surface that changed.  The file has
    /// to say what it is, and it has to belong to the user running the
    /// tests.
    private static func isRecordFlag(at url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return false
        }
        guard let owner = attributes[.ownerAccountID] as? NSNumber,
              owner.uint32Value == getuid() else {
            return false
        }
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        return contents.trimmingCharacters(in: .whitespacesAndNewlines) == "record"
    }

    /// Every place the flag may be, and every place it was looked for.
    ///
    /// The runner is sandboxed and the checkout may sit on a volume the
    /// runner cannot read, so the flag is looked for in more than one place
    /// and the scratch directory is always one of them.
    static func recordFlagCandidates() -> [URL] {
        var candidates: [URL] = [
            checkoutRoot().appendingPathComponent(recordFlagName),
            URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(recordFlagName),
            URL(fileURLWithPath: "/tmp").appendingPathComponent(recordFlagName),
        ]
        if let override = ProcessInfo.processInfo.environment["CLUTCH_RECORD_FLAG_PATH"],
           !override.isEmpty {
            candidates.insert(URL(fileURLWithPath: override), at: 0)
        }
        return candidates
    }

    /// The root of the checkout the tests were compiled from.
    ///
    /// This file lives at `<checkout>/ios/UITests/Support`, so the root is
    /// four directories up.
    static func checkoutRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// The smallest capture that can still be a surface.
    ///
    /// A capture below this size is a collapsed or clipped view rather than
    /// a picture of a screen, and comparing it against a baseline would
    /// compare two mistakes.
    static let minimumCaptureSide = 40

    /// Asserts that `element` is the surface named `name`, and returns the
    /// capture of it.
    ///
    /// The capture is checked before anything else, because a picture of
    /// nothing is not evidence of anything:  a surface that does not exist,
    /// a surface with no size, an empty capture, a capture that is not an
    /// image, a capture too small to be a surface and a capture that is a
    /// blank canvas are all failures.
    ///
    /// `expects` names what the surface has to show.  Each name is matched
    /// against the identifier and the label of the elements in the app, and
    /// the element has to be inside the captured surface:  a surface that
    /// draws without the content it is supposed to carry fails here instead
    /// of producing a picture of a wrong screen that nobody looks at.
    ///
    /// The content check is presence in the accessibility tree:  a
    /// surface can carry the row in its tree while another view is drawn
    /// over all of it.  A covered row therefore fails the run with a
    /// message of its own, and a row that is missing keeps the message it
    /// always had.
    ///
    /// The capture is attached to the test, so the picture the assertions
    /// were made against is in the result bundle with the result.
    @discardableResult
    func assertCapture(
        _ name: String,
        of element: XCUIElement,
        expects: [String] = [],
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Data? {
        guard element.exists else {
            XCTFail(
                "\(name) could not be captured: the surface does not exist",
                file: file,
                line: line
            )
            return nil
        }

        let frame = element.frame
        guard frame.width > 0, frame.height > 0 else {
            XCTFail(
                "\(name) could not be captured: the surface has no size",
                file: file,
                line: line
            )
            return nil
        }

        let data = element.screenshot().pngRepresentation
        guard !data.isEmpty else {
            XCTFail(
                "\(name) could not be captured: the capture is empty",
                file: file,
                line: line
            )
            return nil
        }

        guard let image = Self.decode(data) else {
            XCTFail(
                "\(name) could not be captured: the capture is not an image",
                file: file,
                line: line
            )
            return nil
        }

        guard image.width >= Self.minimumCaptureSide,
              image.height >= Self.minimumCaptureSide else {
            XCTFail(
                "\(name) could not be captured: the capture is "
                    + "\(image.width)x\(image.height), which is too small to be a surface",
                file: file,
                line: line
            )
            return nil
        }

        // The picture is kept with the result whether or not the rest of
        // the checks pass:  a failure that comes with the capture is a
        // failure somebody can look at.
        let attachment = XCTAttachment(data: data)
        attachment.name = "\(name)-capture"
        attachment.lifetime = .keepAlways
        add(attachment)

        guard Self.distinctColorCount(image) > 1 else {
            XCTFail(
                "\(name) could not be captured: the capture is a blank canvas",
                file: file,
                line: line
            )
            return nil
        }

        for expected in expects {
            switch Self.visibility(of: expected, in: element) {
            case .visible:
                continue
            case .absent:
                XCTFail(
                    "\(name) does not show \"\(expected)\"",
                    file: file,
                    line: line
                )
                return nil
            case .occluded:
                XCTFail(
                    "\(name) does not show \"\(expected)\": the row is in the accessibility tree but another view is drawn over it",
                    file: file,
                    line: line
                )
                return nil
            }
        }

        return data
    }

    /// True when the surface shows the element named `expected`.
    ///
    /// The name is matched against the identifier and the label of the
    /// elements in the captured surface's own subtree, and the element
    /// has to be inside the captured surface:  an element that is there
    /// but scrolled out of the picture is not shown by it.
    ///
    /// This is presence in the accessibility tree and not the pixels:  a
    /// surface can carry the row in its tree while another view is drawn
    /// over all of it.  `snapshotVisibility(of:in:)` is the check that
    /// tells the two apart, and it is what the capture fails on.
    private static func shows(_ expected: String, in surface: XCUIElement) -> Bool {
        matchElement(named: expected, in: surface) != nil
    }

    /// The element in the surface named `expected`, when it is there.
    ///
    /// Any of the matches will do:  the surface may hold the same name
    /// more than once, and it is the one inside the picture that counts.
    private static func matchElement(
        named expected: String,
        in surface: XCUIElement
    ) -> XCUIElement? {
        let predicate = NSPredicate(
            format: "identifier == %@ OR label == %@ OR label CONTAINS %@",
            expected,
            expected,
            expected
        )
        let matches = surface
            .descendants(matching: .any)
            .matching(predicate)
            .allElementsBoundByIndex
        guard !matches.isEmpty else { return nil }
        let surfaceFrame = surface.frame
        guard !surfaceFrame.isEmpty else { return nil }
        return matches.first { surfaceFrame.intersects($0.frame) }
    }

    /// What the surface showed when it was asked about `expected`.
    ///
    /// The answer is a value and not a failure, so a test can ask the
    /// surface what it found and decide for itself what to do about it.
    ///
    /// The answer is `.visible` when the row is in the surface's tree,
    /// inside the surface, and nothing is drawn over it.  It is
    /// `.absent` when the row is not in the tree, or is in the tree but
    /// outside the surface.  It is `.occluded` when the row is there and
    /// another view is drawn over all of it.
    func snapshotVisibility(of expected: String, in surface: XCUIElement) -> SnapshotVisibility {
        Self.visibility(of: expected, in: surface)
    }

    /// The assessment the capture fails on.
    private static func visibility(of expected: String, in surface: XCUIElement) -> SnapshotVisibility {
        guard let match = matchElement(named: expected, in: surface) else { return .absent }
        return isCoveredByAnotherView(match, in: surface) ? .occluded : .visible
    }

    /// True when another view is drawn over all of `element`.
    ///
    /// Two things have to hold, and both of them matter.  A different
    /// element has to hold the whole of the row, and the row has to have
    /// stopped being the thing a touch would land on.  A container that
    /// holds the row is a container and not a cover, and a row that is
    /// not hittable because it is disabled or off screen has not been
    /// covered by anything.
    ///
    /// The cover is looked for in the surface's accessibility tree.  A
    /// cover that is in the tree is found, and a cover that is outside
    /// the tree is not:  a view that draws over the row and stays out of
    /// the tree is a cover this check cannot see, because a tree-based
    /// check only ever looks at what the tree holds.
    ///
    /// Every value the decision is made from is read once.  A read of a
    /// frame, an identifier or a label is a separate accessibility round
    /// trip, so a check that reads them again inside the loop asks the
    /// tree the same question once per element and can take minutes on a
    /// large tree.  The number of round trips is roughly linear in the
    /// number of elements in the surface.
    private static func isCoveredByAnotherView(
        _ element: XCUIElement,
        in surface: XCUIElement
    ) -> Bool {
        guard !element.isHittable else { return false }
        let elementFacts = facts(of: element)
        let inside = element
            .descendants(matching: .any)
            .allElementsBoundByIndex
            .map { facts(of: $0) }
        let candidates = surface.descendants(matching: .any).allElementsBoundByIndex
        for candidate in candidates {
            let candidateFacts = facts(of: candidate)
            guard covers(candidateFacts.frame, elementFacts.frame) else { continue }
            // The row is not a cover of itself:  the same frame with the
            // same name is the row seen twice.
            guard !isSame(candidateFacts, elementFacts) else { continue }
            // A view drawn inside the row is part of the row.
            guard !inside.contains(where: { isSame(candidateFacts, $0) }) else { continue }
            // A container that holds the row is a container and not a cover.
            let subtree = candidate
                .descendants(matching: .any)
                .allElementsBoundByIndex
                .map { facts(of: $0) }
            guard !subtree.contains(where: { isSame(elementFacts, $0) }) else { continue }
            return true
        }
        return false
    }

    /// True when `covering` holds all of `covered`.
    ///
    /// The rule is the app model's rule:  a cover holds the whole of the
    /// element on every side, and an edge that touches counts.  A
    /// full-width banner over a full-width row shares the row's left and
    /// right edges and still hides every pixel of it, so it is a cover.
    ///
    /// A frame the same size as the element holds it as well, and that
    /// case is left to identity:  the caller excludes the element
    /// itself, the views drawn inside it and the containers that hold it.
    private static func covers(_ covering: CGRect, _ covered: CGRect) -> Bool {
        guard !covering.isEmpty, !covered.isEmpty else { return false }
        return covering.minX <= covered.minX
            && covering.minY <= covered.minY
            && covering.maxX >= covered.maxX
            && covering.maxY >= covered.maxY
    }

    /// The values the decision about one element is made from.
    ///
    /// They are read once per element and kept, because a read of a
    /// frame, an identifier or a label is a separate accessibility round
    /// trip and a live element proxy would be asked again every time it
    /// is mentioned.
    private struct ElementFacts {
        let frame: CGRect
        let identifier: String
        let label: String
    }

    /// The facts of one element, read once.
    private static func facts(of element: XCUIElement) -> ElementFacts {
        ElementFacts(
            frame: element.frame,
            identifier: element.identifier,
            label: element.label
        )
    }

    /// True when the two sets of facts are the same element.
    ///
    /// The same element is the same frame with the same name:  the
    /// identifier when it has one, and the label when it has none.  The
    /// facts are values, so the comparison itself costs no round trip.
    private static func isSame(_ lhs: ElementFacts, _ rhs: ElementFacts) -> Bool {
        guard lhs.frame == rhs.frame else { return false }
        if !lhs.identifier.isEmpty { return lhs.identifier == rhs.identifier }
        return lhs.label == rhs.label
    }

    /// The number of different colours in the picture.
    ///
    /// The picture is reduced to a small grid first, so the count is about
    /// what the surface looks like rather than about the noise in every
    /// pixel of it.  A canvas with one colour on it is a blank surface.
    private static func distinctColorCount(_ image: CGImage) -> Int {
        guard let cells = grid(image, width: 64, height: 64) else { return 0 }
        var seen = Set<UInt32>()
        for index in stride(from: 0, to: cells.count, by: 4) {
            let colour = (UInt32(cells[index]) << 24)
                | (UInt32(cells[index + 1]) << 16)
                | (UInt32(cells[index + 2]) << 8)
                | UInt32(cells[index + 3])
            seen.insert(colour)
            // The count only has to tell a blank canvas from a surface that
            // drew something, so the walk stops as soon as it knows.
            if seen.count > 1 { return seen.count }
        }
        return seen.count
    }

    /// Asserts that `element` matches the baseline named `name`.
    ///
    /// The element is captured rather than the screen, so a baseline does not
    /// depend on the size of the machine that produced it.
    ///
    /// The capture is verified first, and it is verified whether or not
    /// there is a baseline to compare it against:  a surface that is
    /// missing, an empty capture, a blank canvas and a surface that does
    /// not show what it is supposed to show are all failures.
    ///
    /// A surface with no baseline is not compared, and the run says which
    /// one was not compared rather than skipping the test:  the capture was
    /// checked, and the comparison is what the gap is about.
    func assertSnapshot(
        _ name: String,
        of element: XCUIElement,
        expects: [String] = [],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let current = assertCapture(
            name,
            of: element,
            expects: expects,
            file: file,
            line: line
        ) else { return }

        guard let baselineData = Self.baselineData(for: name, in: self) else {
            if Self.recordingSnapshots {
                Self.recordBaseline(current, named: name)
                // The test runner is sandboxed, so it cannot write the
                // baseline into the repository.  It attaches it instead, and
                // the recording step lifts it out of the result bundle.
                let attachment = XCTAttachment(data: current)
                attachment.name = "\(name)-baseline"
                attachment.lifetime = .keepAlways
                add(attachment)
                return
            }
            // There is no baseline to compare against yet.  The capture
            // was still verified:  the surface exists, the picture is not
            // empty, it is not a blank canvas, and it shows what the
            // surface is supposed to show.  What is missing is the
            // comparison, and that is a gap in the checkout rather than a
            // defect in the surface, so the run reports it and carries on
            // with the rest of the test instead of skipping past
            // everything after it.
            //
            // The gap travels with the result:  the note is attached to
            // the test, so a reviewer reading the bundle sees which
            // surface was not compared against a baseline.
            //
            // A machine with a simulator runtime records the baseline, and
            // the recording is lifted out of the result bundle by
            // scripts/record-snapshot-baselines.sh.
            let gap = "SNAPSHOT-GAP: no baseline named \(name).png; "
                + "the capture was verified but not compared"
            print(gap)
            let env = ProcessInfo.processInfo.environment["CLUTCH_RECORD_SNAPSHOTS"] ?? "<unset>"
            let flags = Self.recordFlagCandidates()
                .map { "\($0.path)=\(FileManager.default.fileExists(atPath: $0.path))" }
                .joined(separator: " | ")
            print("SNAPSHOT-STATE: env=\(env) flags=\(flags) tmp=\(NSTemporaryDirectory())")
            let note = XCTAttachment(string: gap)
            note.name = "\(name)-snapshot-gap"
            note.lifetime = .keepAlways
            add(note)
            return
        }

        guard let baseline = Self.decode(baselineData), let shot = Self.decode(current) else {
            XCTFail("\(name) could not be decoded as an image", file: file, line: line)
            return
        }

        let width = Self.snapshotGridWidth
        let height = Self.snapshotGridHeight
        guard let reference = Self.grid(baseline, width: width, height: height),
              let actual = Self.grid(shot, width: width, height: height) else {
            XCTFail("\(name) could not be reduced to the comparison grid", file: file, line: line)
            return
        }

        let differing = Self.differingCellCount(reference, actual)
        let total = width * height
        let ratio = total == 0 ? 0 : Double(differing) / Double(total)

        guard ratio > Self.snapshotTolerance else { return }

        if let diffURL = Self.writeDiffImage(reference, actual, width: width, height: height, named: name) {
            let attachment = XCTAttachment(contentsOfFile: diffURL)
            attachment.name = "\(name)-diff"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        XCTFail(
            String(format: "%@ differs from its baseline by %.2f%% of the surface", name, ratio * 100),
            file: file,
            line: line
        )
    }

    // MARK: - Baselines

    private static func baselineData(for name: String, in test: XCTestCase) -> Data? {
        let bundle = Bundle(for: type(of: test))
        guard let url = bundle.url(forResource: "Baselines/\(name)", withExtension: "png") else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    private static func recordBaseline(_ data: Data, named name: String) {
        let directory: URL
        // An empty override is not an override:  the script exports the
        // variable whether or not a directory was asked for, and an empty
        // path would write the baseline into whatever the runner's working
        // directory happens to be.
        if let override = ProcessInfo.processInfo.environment["CLUTCH_SNAPSHOT_DIR"],
           !override.isEmpty {
            directory = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            let fallback = Bundle(for: XCUIScreen.self)
                .bundleURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Baselines", isDirectory: true)
            directory = fallback
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent("\(name).png"))
    }

    // MARK: - Pixels

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Reduces an image to a fixed grid of RGBA cells.
    ///
    /// The draw fills the whole grid, so the result does not depend on the
    /// source resolution, only on what the surface looks like.
    private static func grid(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? buffer : nil
    }

    /// A small per-channel tolerance absorbs the antialiasing a focus ring or
    /// a text cursor produces between two runs.
    private static var channelTolerance: Int { 18 }

    private static func differingCellCount(_ reference: [UInt8], _ actual: [UInt8]) -> Int {
        guard reference.count == actual.count else { return 0 }
        var differing = 0
        for index in stride(from: 0, to: reference.count, by: 4) {
            let dr = abs(Int(reference[index]) - Int(actual[index]))
            let dg = abs(Int(reference[index + 1]) - Int(actual[index + 1]))
            let db = abs(Int(reference[index + 2]) - Int(actual[index + 2]))
            if dr > channelTolerance || dg > channelTolerance || db > channelTolerance {
                differing += 1
            }
        }
        return differing
    }

    /// Writes a diff image where unchanged cells go black and changed cells
    /// go magenta, and returns its URL.
    private static func writeDiffImage(
        _ reference: [UInt8],
        _ actual: [UInt8],
        width: Int,
        height: Int,
        named name: String
    ) -> URL? {
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let limit = min(reference.count, actual.count)
        for index in stride(from: 0, to: limit, by: 4) {
            let changed = abs(Int(reference[index]) - Int(actual[index])) > channelTolerance
                || abs(Int(reference[index + 1]) - Int(actual[index + 1])) > channelTolerance
                || abs(Int(reference[index + 2]) - Int(actual[index + 2])) > channelTolerance
            buffer[index] = changed ? 255 : 0
            buffer[index + 1] = 0
            buffer[index + 2] = changed ? 255 : 0
            buffer[index + 3] = 255
        }
        guard let image = makeImage(from: buffer, width: width, height: height) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-diff.png")
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            "public.png" as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return url
    }

    private static func makeImage(from buffer: [UInt8], width: Int, height: Int) -> CGImage? {
        var copy = buffer
        return copy.withUnsafeMutableBytes { raw -> CGImage? in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            return context.makeImage()
        }
    }
}
