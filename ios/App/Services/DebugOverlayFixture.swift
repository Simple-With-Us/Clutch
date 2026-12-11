import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The opaque rectangle a UI test draws over the app.
///
/// The fixture exists so a capture can be checked against a covered
/// surface.  The rectangle is drawn over the app rather than in place
/// of it, so the row underneath stays in the accessibility tree:  a
/// capture that only looks for the row in the tree passes, and a
/// capture that also asks what is drawn on top of it fails, which is
/// the difference the fixture is here to make.
///
/// The cover is deliberately in the accessibility tree, with an
/// identifier of its own, so the detection path the capture uses is
/// the one a real cover takes.  A cover outside the tree is a case a
/// tree-based check cannot see, and the fixture does not stand in for
/// that case.
///
/// It is a debug-only fixture.  A shipped build reads no launch
/// argument, so the rectangle is never drawn there.
struct DebugOverlayFixture: View {
    /// The rectangle the fixture covers, in screen points.
    ///
    /// It is nil in a shipped build and in a run that did not ask for
    /// the fixture, and the view then draws nothing at all.
    let rectangle: CGRect?

    var body: some View {
        #if os(iOS)
        if let rectangle {
            DebugOverlayFixtureLayer(rectangle: rectangle)
        }
        #else
        if let rectangle {
            // The Mac app draws the fixture in its own coordinates:  the
            // Mac UI suite has no screen-point fixture to place, so this
            // is here for the shape of it and not for a test.
            GeometryReader { proxy in
                Color.black
                    .frame(width: rectangle.width, height: rectangle.height)
                    .position(
                        x: rectangle.minX + rectangle.width / 2,
                        y: rectangle.minY + rectangle.height / 2
                    )
            }
        }
        #endif
    }
}

#if os(iOS)
/// The rectangle, drawn as a view of its own over the app.
///
/// The rectangle is given in screen points, and the screen is not the
/// space the app draws in:  the root view sits inside the safe area,
/// and the status bar is above it.  A layer that knows where the
/// window is can place the rectangle exactly, instead of guessing how
/// far down the safe area starts.
private struct DebugOverlayFixtureLayer: UIViewRepresentable {
    let rectangle: CGRect

    func makeUIView(context: Context) -> DebugOverlayCover {
        // The cover is a plain view, so it is made with a frame and the
        // rectangle is set on it afterwards.
        let cover = DebugOverlayCover(frame: .zero)
        cover.rectangle = rectangle
        return cover
    }

    func updateUIView(_ view: DebugOverlayCover, context: Context) {
        view.rectangle = rectangle
    }
}

/// The view that carries the rectangle over the app.
private final class DebugOverlayCover: UIView {
    /// The rectangle, in screen points.
    var rectangle: CGRect = .zero {
        didSet { setNeedsLayout() }
    }

    /// The black rectangle itself.
    private var cover: UIView = {
        let view = UIView(frame: .zero)
        view.backgroundColor = .black
        view.isUserInteractionEnabled = true
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "snapshot-overlay-fixture"
        view.accessibilityLabel = "Snapshot Overlay Fixture"
        return view
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(cover)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        addSubview(cover)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The screen is the coordinate space the rectangle is given in,
        // and this view is somewhere inside the window, so the rectangle
        // is converted rather than assumed.
        cover.frame = convert(rectangle, from: nil)
    }

    /// Only the rectangle takes a touch.
    ///
    /// The layer covers the whole surface so it can be drawn over
    /// everything, and a layer that swallowed every touch would stop the
    /// app from being used at all.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        cover.point(inside: convert(point, to: cover), with: event)
    }
}
#endif
