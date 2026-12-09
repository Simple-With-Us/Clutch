import CoreGraphics
import Foundation

/// What a capture found when it looked at the surface it was told to expect.
///
/// The three answers are the three things that can go wrong with a
/// picture of a screen:  the row is not there at all, the row is there
/// and something is drawn over it, or the row is there and visible.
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

/// True when `coveringFrame` covers `elementFrame` completely.
///
/// Coverage is strict.  A frame the same size as the element is the
/// element seen twice and not a cover, and a frame that overlaps part
/// of the element is a neighbour and not a cover.  Only a frame that
/// holds the element on every side counts, because only that frame can
/// hide every pixel of it.
///
/// An empty frame covers nothing:  a row with no size is not on the
/// screen to be hidden.
func isCovered(elementFrame: CGRect, by coveringFrame: CGRect) -> Bool {
    guard !elementFrame.isEmpty, !coveringFrame.isEmpty else { return false }
    return coveringFrame.minX < elementFrame.minX
        && coveringFrame.minY < elementFrame.minY
        && coveringFrame.maxX > elementFrame.maxX
        && coveringFrame.maxY > elementFrame.maxY
}
