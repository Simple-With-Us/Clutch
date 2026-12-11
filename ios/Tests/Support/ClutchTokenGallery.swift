import SwiftUI
import UIKit
@testable import Clutch

/// The design tokens, drawn on one fixed canvas.
///
/// This is a test fixture, not a surface a person can reach.  It exists so
/// that a golden image of it changes when a token changes, which turns a
/// change to a radius, a colour or a spacing step into a failing test rather
/// than into something a person notices weeks later.
///
/// Three rules keep the picture the same on every machine, and each one
/// matters more than it looks:
///
///  - The canvas is a fixed size and it is rendered at scale one, so the
///    picture is the same number of pixels on every device and on every
///    runtime.
///  - Only the tokens whose values the token file fixes are drawn, and they
///    are drawn as geometry rather than as text.  A token the OS owns (the
///    system accent, the system label colours) is not drawn here:  a
///    recorded picture of one would be a picture of that OS's colour rather
///    than of the token, so the golden image would fail every time the OS
///    moved its own palette, and it would say nothing about the token.
///    Those tokens are pinned by resolving them against the system colours
///    they name, which is the same comparison on every OS.
///  - The backdrop and the ink are literals rather than tokens.  The
///    geometry regions have to move when a radius or a spacing step moves,
///    and nothing else may move them.
///
/// The washes are the one place a colour token meets the backdrop, and they
/// are drawn over the literal backdrop so that what the picture holds is the
/// token's value and not the OS's.
@MainActor
enum ClutchTokenGallery {
    /// The canvas the gallery is drawn on, in points.
    static let canvas = CGSize(width: 640, height: 560)

    /// The ink the geometry is drawn in.
    static let ink = Color(red: 0.11, green: 0.11, blue: 0.13)

    /// The backdrop the washes are drawn over.
    static let backdrop = Color.white

    /// The colour tokens whose values the token file fixes.
    ///
    /// The order is the order they are drawn in, and the list is the whole
    /// promise:  a token that is missing from it is a token nothing
    /// compares.
    static let colours: [(name: String, colour: Color)] = [
        ("surfaceSunken", ClutchColor.surfaceSunken),
        ("success", ClutchColor.success),
        ("warning", ClutchColor.warning),
        ("danger", ClutchColor.danger),
        ("info", ClutchColor.info),
        ("warningWash", ClutchColor.warningWash),
        ("dangerWash", ClutchColor.dangerWash),
        ("infoWash", ClutchColor.infoWash),
    ]

    /// The spacing steps, in scale order.
    static let spacing: [(name: String, value: CGFloat)] = [
        ("hair", ClutchSpacing.hair),
        ("tight", ClutchSpacing.tight),
        ("snug", ClutchSpacing.snug),
        ("base", ClutchSpacing.base),
        ("cozy", ClutchSpacing.cozy),
        ("gutter", ClutchSpacing.gutter),
        ("section", ClutchSpacing.section),
        ("screen", ClutchSpacing.screen),
    ]

    /// The radius steps, in scale order.
    static let radius: [(name: String, value: CGFloat)] = [
        ("chip", ClutchRadius.chip),
        ("control", ClutchRadius.control),
        ("card", ClutchRadius.card),
        ("bubble", ClutchRadius.bubble),
        ("composer", ClutchRadius.composer),
        ("sheet", ClutchRadius.sheet),
    ]

    // MARK: - Layout

    /// A swatch is a square, and the grid is four across and two down.
    private static let swatchSide: CGFloat = 96
    private static let swatchCellWidth: CGFloat = 160
    private static let swatchCellHeight: CGFloat = 160
    private static let swatchInset: CGFloat = 32

    /// A spacing bar is as wide as its step and as tall as a thumb.
    private static let barHeight: CGFloat = 40
    private static let barTop: CGFloat = 360
    private static let barStartX: CGFloat = 32
    private static let barGap: CGFloat = 28

    /// A radius square is a square with one corner radius on it.
    private static let radiusSide: CGFloat = 80
    private static let radiusTop: CGFloat = 460
    private static let radiusStartX: CGFloat = 32
    private static let radiusGap: CGFloat = 24

    /// The rectangle a swatch is drawn in.
    private static func swatchRect(at index: Int) -> CGRect {
        let column = CGFloat(index % 4)
        let row = CGFloat(index / 4)
        return CGRect(
            x: column * swatchCellWidth + swatchInset,
            y: row * swatchCellHeight + swatchInset,
            width: swatchSide,
            height: swatchSide
        )
    }

    /// The rectangle a spacing bar is drawn in.
    private static func barRect(at index: Int) -> CGRect {
        var x = barStartX
        for earlier in spacing.prefix(index) {
            x += earlier.value + barGap
        }
        return CGRect(x: x, y: barTop, width: spacing[index].value, height: barHeight)
    }

    /// The rectangle a radius square is drawn in.
    private static func radiusRect(at index: Int) -> CGRect {
        CGRect(
            x: radiusStartX + CGFloat(index) * (radiusSide + radiusGap),
            y: radiusTop,
            width: radiusSide,
            height: radiusSide
        )
    }

    // MARK: - Regions

    /// One part of the canvas the golden image compares.
    struct Region: Equatable {
        /// The token the region belongs to.
        let name: String
        /// The rectangle that is compared, in canvas points.
        let rect: CGRect
        /// How many pixels the region holds.
        var pixelCount: Int {
            Int(rect.width) * Int(rect.height)
        }
    }

    /// The regions the golden image compares, in a fixed order.
    ///
    /// A colour swatch is compared by its interior rather than by its whole
    /// square:  the edge of a filled shape is the one place antialiasing
    /// reaches, and an interior has none of it, so a colour that did not
    /// move cannot fail the comparison because of a rounding difference.
    static var regions: [Region] {
        var regions: [Region] = []
        for (index, entry) in colours.enumerated() {
            let rect = swatchRect(at: index)
            regions.append(Region(name: entry.name, rect: rect.insetBy(dx: 2, dy: 2)))
        }
        for (index, entry) in spacing.enumerated() {
            regions.append(Region(name: entry.name, rect: barRect(at: index)))
        }
        for (index, entry) in radius.enumerated() {
            regions.append(Region(name: entry.name, rect: radiusRect(at: index)))
        }
        return regions
    }

    // MARK: - Drawing

    /// The gallery, drawn.
    static var view: some View {
        ZStack(alignment: .topLeading) {
            backdrop
            ForEach(Array(colours.enumerated()), id: \.offset) { index, entry in
                Rectangle()
                    .fill(entry.colour)
                    .frame(width: swatchSide, height: swatchSide)
                    .offset(x: swatchRect(at: index).minX, y: swatchRect(at: index).minY)
            }
            ForEach(Array(spacing.enumerated()), id: \.offset) { index, _ in
                Rectangle()
                    .fill(ink)
                    .frame(width: barRect(at: index).width, height: barHeight)
                    .offset(x: barRect(at: index).minX, y: barTop)
            }
            ForEach(Array(radius.enumerated()), id: \.offset) { index, _ in
                RoundedRectangle(cornerRadius: radius[index].value, style: .continuous)
                    .fill(ink)
                    .frame(width: radiusSide, height: radiusSide)
                    .offset(x: radiusRect(at: index).minX, y: radiusTop)
            }
        }
        .frame(width: canvas.width, height: canvas.height)
        .environment(\.colorScheme, .light)
    }

    /// The gallery, rendered to a picture of exactly the canvas in pixels.
    ///
    /// The renderer draws at scale one, so the picture is the canvas size on
    /// every device:  a golden image only means something when both pictures
    /// have the same shape.
    static func render() -> CGImage? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(width: canvas.width, height: canvas.height)
        renderer.isOpaque = true
        return renderer.cgImage
    }
}
