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
/// Coverage holds the element on every side, and an edge that touches
/// counts.  A banner, a sheet or an alert that spans the width of a
/// full-width row shares that row's left and right edges, and it still
/// hides every pixel of the row, so it is a cover.  A frame that
/// overlaps only part of the element is a neighbour and not a cover.
///
/// A frame the same size as the element holds it as well.  Whether that
/// is the element seen twice or a different view drawn exactly over it
/// is a question of identity, and this function works on frames alone:
/// it cannot know it, so the caller excludes the element itself, the
/// views drawn inside it and the containers that hold it.
///
/// An empty frame covers nothing:  a row with no size is not on the
/// screen to be hidden.
func isCovered(elementFrame: CGRect, by coveringFrame: CGRect) -> Bool {
    guard !elementFrame.isEmpty, !coveringFrame.isEmpty else { return false }
    return coveringFrame.minX <= elementFrame.minX
        && coveringFrame.minY <= elementFrame.minY
        && coveringFrame.maxX >= elementFrame.maxX
        && coveringFrame.maxY >= elementFrame.maxY
}
