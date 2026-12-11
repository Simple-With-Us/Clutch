import ImageIO
import SwiftUI
import XCTest
import UIKit
@testable import Clutch

/// The design token layer's golden image.
///
/// The tokens are one file, and nothing looked at them until a person
/// opened the app and noticed that a radius had moved.  This draws the
/// tokens and compares the drawing against a checked-in picture, so a
/// change to a radius, a colour or a spacing step ends a build instead of
/// waiting for a person to notice.
///
/// Three rules shape the comparison, and each one is there for a reason:
///
///  - A missing baseline is a failure here.  The shared snapshot helper
///    reports a surface with no baseline as a gap, because five other
///    callers depend on that;  a golden image that is not there compares
///    nothing, which is the exact failure this file exists to end.
///  - The comparison is per region.  One budget for the whole picture would
///    let a single swatch that changed hide behind a picture that did not,
///    so every token carries its own region and its own budget.
///  - Only the tokens whose values the token file fixes are compared as
///    pixels.  The system accent and the system label colours belong to the
///    OS, so they are pinned by resolving them against the system colours
///    they name, which is the same comparison on every OS and the same
///    answer on every machine.
@MainActor
final class ClutchTokenGalleryGoldenTests: XCTestCase {
    /// The name of the baseline, without its extension.
    private static let baselineName = "ios-token-gallery"

    /// How far a channel may move before the pixel counts as different.
    ///
    /// The comparison is between two renderings of the same geometry, so
    /// the only thing that should ever differ by more than a rounding step
    /// is a token that moved.
    private static let channelTolerance = 6

    /// The share of a region that may differ before the region fails.
    ///
    /// The floor keeps a small region meaningful:  a bar two pixels wide
    /// has no share to spend, and one pixel of it moving is the whole
    /// token moving.
    private static let regionBudgetShare = 0.0025
    private static let regionBudgetFloor = 4

    // MARK: - The golden image

    func testTheTokenGalleryMatchesItsGoldenImage() throws {
        let rendered = try XCTUnwrap(
            ClutchTokenGallery.render(),
            "the token gallery did not render"
        )
        XCTAssertEqual(
            rendered.width,
            Int(ClutchTokenGallery.canvas.width),
            "the gallery rendered at the wrong width"
        )
        XCTAssertEqual(
            rendered.height,
            Int(ClutchTokenGallery.canvas.height),
            "the gallery rendered at the wrong height"
        )

        if isRecording {
            // The runner cannot write into the checkout, so the picture is
            // attached to the result and the recording step lifts it out.
            let picture = try XCTUnwrap(
                pngData(from: rendered),
                "the token gallery did not encode as a picture"
            )
            let attachment = XCTAttachment(data: picture)
            attachment.name = "\(Self.baselineName)-baseline"
            attachment.lifetime = .keepAlways
            add(attachment)
            return
        }

        let baseline = try XCTUnwrap(
            baselineImage(),
            """
            no baseline named \(Self.baselineName).png is in the checkout, so the \
            token gallery was rendered and not compared.  Record one with \
            CLUTCH_TOKEN_RECORD=1 and lift it out of the result bundle with \
            scripts/record-snapshot-baselines.sh.
            """
        )
        let expected = try XCTUnwrap(
            pixels(of: baseline),
            "the baseline is not a picture"
        )
        let actual = try XCTUnwrap(
            pixels(of: rendered),
            "the rendered gallery is not a picture"
        )

        for difference in compare(current: actual, against: expected) {
            XCTFail(difference)
        }
    }

    /// Compares the rendered gallery against the baseline, region by region.
    private func compare(current: [UInt8], against expected: [UInt8]) -> [String] {
        var differences: [String] = []
        for region in ClutchTokenGallery.regions {
            let differing = differingPixels(in: region.rect, expected, current)
            let budget = max(
                Self.regionBudgetFloor,
                Int(Double(region.pixelCount) * Self.regionBudgetShare)
            )
            guard differing > budget else { continue }
            let share = Double(differing) / Double(max(1, region.pixelCount)) * 100
            differences.append(
                String(
                    format: "the %@ token changed: %.2f%% of its region differs from the baseline (%d pixels, the budget is %d)",
                    region.name,
                    share,
                    differing,
                    budget
                )
            )
        }
        return differences
    }

    /// The number of pixels in the rectangle that differ by more than the
    /// channel tolerance.
    private func differingPixels(
        in rect: CGRect,
        _ expected: [UInt8],
        _ actual: [UInt8]
    ) -> Int {
        let width = Int(ClutchTokenGallery.canvas.width)
        var differing = 0
        for row in Int(rect.minY)..<Int(rect.maxY) {
            for column in Int(rect.minX)..<Int(rect.maxX) {
                guard row >= 0, row < Int(ClutchTokenGallery.canvas.height),
                      column >= 0, column < width else { continue }
                let offset = (row * width + column) * 4
                let dr = abs(Int(expected[offset]) - Int(actual[offset]))
                let dg = abs(Int(expected[offset + 1]) - Int(actual[offset + 1]))
                let db = abs(Int(expected[offset + 2]) - Int(actual[offset + 2]))
                if dr > Self.channelTolerance || dg > Self.channelTolerance || db > Self.channelTolerance {
                    differing += 1
                }
            }
        }
        return differing
    }

    // MARK: - The tokens the OS owns

    /// The colour tokens that name a system colour still name it.
    ///
    /// A recorded picture of these would be a picture of the OS's colour
    /// rather than of the token, so they are compared by resolving both
    /// sides against the same system colour on the machine running the
    /// test.  A token that moved stops resolving to the colour it names,
    /// and the test says so.
    func testTheSystemColourTokensStillNameTheSystemColours() {
        assertSameColour(ClutchColor.canvas, Color.clutchBackground, "canvas")
        assertSameColour(ClutchColor.surface, Color.clutchSecondaryBackground, "surface")
        assertSameColour(ClutchColor.textPrimary, Color.primary, "textPrimary")
        assertSameColour(ClutchColor.textSecondary, Color.secondary, "textSecondary")
        assertSameColour(ClutchColor.textTertiary, Color(uiColor: .tertiaryLabel), "textTertiary")
        assertSameColour(ClutchColor.accent, Color.accentColor, "accent")
        assertSameColour(ClutchColor.accentWash, Color.accentColor.opacity(0.14), "accentWash")
    }

    /// The type roles are the system text styles they claim to be.
    ///
    /// The type roles are text, and text is rasterised by the OS, so a
    /// recorded picture of them would be a picture of the OS's fonts.  The
    /// role a token names is what the golden image would have been for.
    func testTheTypeRolesAreTheSystemTextStyles() {
        XCTAssertEqual(ClutchFont.display, Font.largeTitle.weight(.bold))
        XCTAssertEqual(ClutchFont.title, Font.title2.weight(.bold))
        XCTAssertEqual(ClutchFont.headline, Font.headline)
        XCTAssertEqual(ClutchFont.body, Font.body)
        XCTAssertEqual(ClutchFont.bodyStrong, Font.body.weight(.semibold))
        XCTAssertEqual(ClutchFont.callout, Font.callout)
        XCTAssertEqual(ClutchFont.footnote, Font.footnote)
        XCTAssertEqual(ClutchFont.caption, Font.caption)
        XCTAssertEqual(ClutchFont.captionStrong, Font.caption.weight(.semibold))
        XCTAssertEqual(ClutchFont.micro, Font.caption2)
        XCTAssertEqual(ClutchFont.microStrong, Font.caption2.weight(.semibold))
        XCTAssertEqual(ClutchFont.sectionLabel, Font.caption2.weight(.bold))
        XCTAssertEqual(ClutchFont.mono, Font.footnote.monospaced())
        XCTAssertEqual(ClutchFont.monoMicro, Font.caption2.monospaced())
        XCTAssertEqual(ClutchFont.monoBody, Font.body.monospaced())
    }

    /// Asserts that two colours resolve to the same colour.
    private func assertSameColour(
        _ token: Color,
        _ expected: Color,
        _ name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let resolved = components(of: token)
        let wanted = components(of: expected)
        guard let resolved, let wanted else {
            XCTFail("the \(name) token did not resolve to a colour", file: file, line: line)
            return
        }
        let distance = max(
            abs(resolved.r - wanted.r),
            abs(resolved.g - wanted.g),
            abs(resolved.b - wanted.b)
        )
        XCTAssertLessThan(
            distance,
            0.01,
            "the \(name) token no longer resolves to the system colour it names",
            file: file,
            line: line
        )
    }

    /// The colour's components, resolved for the light appearance.
    private func components(of color: Color) -> (r: Double, g: Double, b: Double)? {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        let resolved = UIColor(color).resolvedColor(
            with: UITraitCollection(userInterfaceStyle: .light)
        )
        if resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            return (Double(red), Double(green), Double(blue))
        }
        var white: CGFloat = 0
        guard resolved.getWhite(&white, alpha: &alpha) else { return nil }
        return (Double(white), Double(white), Double(white))
    }

    // MARK: - Pictures

    /// The baseline, from the test bundle.
    private func baselineImage() -> CGImage? {
        let bundle = Bundle(for: type(of: self))
        guard let url = bundle.url(
            forResource: "Baselines/\(Self.baselineName)",
            withExtension: "png"
        ) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return Self.decode(data)
    }

    /// The picture's pixels, as red, green, blue and alpha bytes.
    private func pixels(of image: CGImage) -> [UInt8]? {
        let width = Int(ClutchTokenGallery.canvas.width)
        let height = Int(ClutchTokenGallery.canvas.height)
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
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? buffer : nil
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func pngData(from image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            "public.png" as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: - Recording

    /// True when the run records the baseline instead of comparing it.
    ///
    /// The ask travels in an environment variable, because the runner does
    /// not inherit the shell that started the run, and in a file at the
    /// root of the checkout, because the runner is sandboxed and may not be
    /// able to read the environment it was handed.
    private var isRecording: Bool {
        if ProcessInfo.processInfo.environment["CLUTCH_TOKEN_RECORD"] == "1" { return true }
        let flag = Self.checkoutRoot().appendingPathComponent(".clutch-record-snapshots")
        guard let contents = try? String(contentsOf: flag, encoding: .utf8) else { return false }
        return contents.trimmingCharacters(in: .whitespacesAndNewlines) == "record"
    }

    /// The root of the checkout the test was compiled from.
    ///
    /// This file lives at `<checkout>/ios/Tests`, so the root is three
    /// directories up.
    private static func checkoutRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
