import SwiftUI

#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// The design-token layer for both native apps.
///
/// Every colour, type role, spacing, radius, and status treatment the apps
/// draw comes from here, so the same concept renders the same way on iOS
/// and macOS and follows the user's text size and appearance.  The layer
/// is behaviour-preserving for surfaces that keep their current values;
/// call sites migrate to it one file at a time.
///
/// Design literals (`cornerRadius: 8`, `.system(size: 10)`) belong nowhere
/// outside this file once a surface has migrated.
///
// MARK: - Dynamic colour

extension Color {
    /// A colour that resolves per appearance, with the platform branch in
    /// exactly one place.  `UIColor(dynamicProvider:)` and
    /// `NSColor(name:dynamicProvider:)` are the two constructors that exist
    /// on both platforms.
    static func clutchDynamic(
        light: (r: Double, g: Double, b: Double),
        dark: (r: Double, g: Double, b: Double)
    ) -> Color {
        #if canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.r, green: c.g, blue: c.b, alpha: 1)
        })
        #else
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
        })
        #endif
    }
}

/// Colour roles.  Surfaces keep the values the apps already draw, so a
/// migrated call site is behaviour-preserving; the semantic status colours
/// are tuned to clear contrast on `surface` in both appearances, which the
/// bare system greens and oranges the apps used before do not.
public enum ClutchColor {
    /// The window canvas behind everything.
    public static let canvas = Color.clutchBackground
    /// Cards, rails, and strips that sit on the canvas.
    public static let surface = Color.clutchSecondaryBackground
    /// Wells and input fields that sit inside a card.
    public static let surfaceSunken = Color.clutchDynamic(
        light: (r: 0.949, g: 0.949, b: 0.969),
        dark: (r: 0.110, g: 0.110, b: 0.118)
    )

    public static let textPrimary = Color.primary
    public static let textSecondary = Color.secondary
    #if canImport(UIKit)
    public static let textTertiary = Color(uiColor: .tertiaryLabel)
    #else
    public static let textTertiary = Color(nsColor: .tertiaryLabelColor)
    #endif

    public static let accent = Color.accentColor
    /// A light wash of the accent behind content that belongs to it.
    public static let accentWash = Color.accentColor.opacity(0.14)

    /// Status colours.  Light values are dark enough, and dark values light
    /// enough, to read at small sizes on `surface`.
    public static let success = Color.clutchDynamic(
        light: (r: 0.000, g: 0.478, b: 0.271),
        dark: (r: 0.290, g: 0.870, b: 0.502)
    )
    public static let warning = Color.clutchDynamic(
        light: (r: 0.620, g: 0.360, b: 0.000),
        dark: (r: 1.000, g: 0.720, b: 0.300)
    )
    public static let danger = Color.clutchDynamic(
        light: (r: 0.729, g: 0.106, b: 0.106),
        dark: (r: 1.000, g: 0.420, b: 0.420)
    )
    public static let info = Color.clutchDynamic(
        light: (r: 0.000, g: 0.400, b: 0.700),
        dark: (r: 0.400, g: 0.700, b: 1.000)
    )

    /// The wash behind a warning surface, as used by the permission card.
    public static let warningWash = warning.opacity(0.12)
    /// The wash behind an error surface.
    public static let dangerWash = danger.opacity(0.12)
    /// The wash behind an informational surface.
    public static let infoWash = info.opacity(0.12)
}

// MARK: - Type

/// Type roles.  Every token is a semantic text style, so it tracks Dynamic
/// Type; nothing here freezes a point size.  The fixed sizes the apps used
/// before map onto these roles:  13 pt to `footnote`, 12 pt to `caption`,
/// 11 pt and below to `caption2`, body prose to `body`.
public enum ClutchFont {
    public static let display = Font.largeTitle.weight(.bold)
    public static let title = Font.title2.weight(.bold)
    public static let headline = Font.headline
    public static let body = Font.body
    public static let bodyStrong = Font.body.weight(.semibold)
    public static let callout = Font.callout
    public static let footnote = Font.footnote
    public static let caption = Font.caption
    public static let captionStrong = Font.caption.weight(.semibold)

    /// The dense chrome scale for labels, badges, and section markers.
    public static let micro = Font.caption2
    public static let microStrong = Font.caption2.weight(.semibold)
    public static let sectionLabel = Font.caption2.weight(.bold)

    /// Monospaced roles for tool input, paths, and code.
    public static let mono = Font.footnote.monospaced()
    public static let monoMicro = Font.caption2.monospaced()
    public static let monoBody = Font.body.monospaced()
}

// MARK: - Spacing

/// Spacing on a 4 pt-derived scale.  `gutter` is the horizontal inset every
/// strip and card uses; `snug` and `base` are the stack gaps.
public enum ClutchSpacing {
    public static let hair: CGFloat = 2
    public static let tight: CGFloat = 4
    public static let snug: CGFloat = 6
    public static let base: CGFloat = 8
    public static let cozy: CGFloat = 10
    public static let gutter: CGFloat = 12
    public static let section: CGFloat = 16
    public static let screen: CGFloat = 24
}

// MARK: - Radius

/// Corner radius roles.  A chip, a control, a card, a transcript bubble,
/// the composer, and a sheet each have exactly one radius.
public enum ClutchRadius {
    public static let chip: CGFloat = 6
    public static let control: CGFloat = 8
    public static let card: CGFloat = 10
    public static let bubble: CGFloat = 12
    public static let composer: CGFloat = 14
    public static let sheet: CGFloat = 16
}

// MARK: - Metrics

/// Shared layout metrics.
public enum ClutchMetric {
    /// The smallest tappable control edge, per the accessibility baseline.
    public static let minTapTarget: CGFloat = 44
    /// The widest line of transcript prose before it wraps.
    public static let readableWidth: CGFloat = 720
    /// The thread rail's default and drag bounds.
    public static let railWidth: CGFloat = 248
    public static let railMin: CGFloat = 180
    public static let railMax: CGFloat = 460
}

/// The reading measure for transcript prose.
///
/// A line of prose much wider than a page is hard to read: the eye
/// loses the start of the next line on the way back.  So the transcript
/// caps its column at the measure and centres it in whatever width the
/// pane has left.  A phone is narrower than the measure, so the column
/// takes the whole width there and nothing moves.
public enum ClutchReadingColumn {
    /// The widest the column ever gets.
    public static let maximumWidth: CGFloat = ClutchMetric.readableWidth
    /// The width the column takes inside an available width.
    public static func width(in availableWidth: CGFloat) -> CGFloat {
        min(max(availableWidth, 0), maximumWidth)
    }
    /// The space left on each side of the column, so it sits in the
    /// middle of the pane rather than against its edge.
    public static func inset(in availableWidth: CGFloat) -> CGFloat {
        max(0, (availableWidth - width(in: availableWidth)) / 2)
    }
}

// MARK: - Motion

/// Motion durations.  `stream` is the near-instant tick a streaming
/// transcript uses; the others are collapse and reveal transitions.
public enum ClutchMotion {
    public static let quick = Animation.easeInOut(duration: 0.15)
    public static let standard = Animation.easeInOut(duration: 0.2)
    public static let stream = Animation.linear(duration: 0.12)
}

/// Animates `value` unless the user asked for reduced motion, which the
/// apps must honour everywhere they animate.
private struct ClutchAnimationModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: V

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

extension View {
    /// Applies `animation` to changes of `value` unless Reduce Motion is on.
    public func clutchAnimation<V: Equatable>(
        _ animation: Animation,
        value: V
    ) -> some View {
        modifier(ClutchAnimationModifier(animation: animation, value: value))
    }
}

/// The one card treatment: padded surface, `card` radius, continuous
/// corners.  Replaces the hand-rolled variants per surface.
public struct ClutchCardStyle: ViewModifier {
    let padding: CGFloat

    public func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                ClutchColor.surface,
                in: RoundedRectangle(cornerRadius: ClutchRadius.card, style: .continuous)
            )
    }
}

extension View {
    public func clutchCard(padding: CGFloat = ClutchSpacing.gutter) -> some View {
        modifier(ClutchCardStyle(padding: padding))
    }

    /// Grows an icon-only control to the minimum tap target so the whole
    /// padded box is hit-testable.
    ///
    /// The 44 point floor is a finger target.  The Mac app is driven by a
    /// pointer and its compact rail header is sized for one, so the floor
    /// applies on iOS and the Mac keeps its native size.  The hit-test shape
    /// is rectangular on both, so the padding is tappable either way.
    public func clutchTapTarget() -> some View {
        #if os(iOS)
        frame(
            minWidth: ClutchMetric.minTapTarget,
            minHeight: ClutchMetric.minTapTarget
        )
        .contentShape(Rectangle())
        #else
        contentShape(Rectangle())
        #endif
    }
}

// MARK: - Status

/// Where something stands, carrying its colour, symbol, and spoken label
/// together, so status is never colour alone and never re-derived per
/// surface with a different answer.
public enum ClutchStatus {
    case success
    case warning
    case danger
    case running
    case idle

    public var color: Color {
        switch self {
        case .success: return ClutchColor.success
        case .warning: return ClutchColor.warning
        case .danger: return ClutchColor.danger
        case .running: return ClutchColor.info
        case .idle: return ClutchColor.textTertiary
        }
    }

    public var symbol: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .danger: return "xmark.octagon.fill"
        case .running: return "arrow.triangle.2.circlepath"
        case .idle: return "circle.dashed"
        }
    }

    public var label: String {
        switch self {
        case .success: return "Complete"
        case .warning: return "Needs Attention"
        case .danger: return "Failed"
        case .running: return "Running"
        case .idle: return "Unknown"
        }
    }

    /// Maps a tool call's status word to a status.  A completed call is a
    /// success, a failed call is a danger, and everything else is running.
    public init(toolStatus: String) {
        switch toolStatus {
        case "completed": self = .success
        case "failed": self = .danger
        // A call the engine parked or withdrew is not running: show it as
        // neutral instead of a live spinner, which is what the generic
        // default used to draw for pending and cancelled calls.
        case "pending": self = .idle
        case "cancelled", "canceled": self = .idle
        default: self = .running
        }
    }

    /// The word the tool card shows for where a call stands.
    public var toolStatusLabel: String {
        switch self {
        case .success: return "Done"
        case .danger: return "Failed"
        case .idle: return "Pending"
        case .running: return "Running"
        case .warning: return "Needs Attention"
        }
    }

    /// The label for a raw engine status word.  Pending and cancelled both
    /// draw the idle mark but read their own words: a withdrawn call is not
    /// queued.  Everything else asks the vocabulary entry its status maps
    /// to, so the card never carries label rules of its own.
    public static func toolStatusLabel(forStatus status: String) -> String {
        switch status {
        case "cancelled", "canceled": return "Cancelled"
        default: return ClutchStatus(toolStatus: status).toolStatusLabel
        }
    }
}

// MARK: - Focus ring

/// The ring a keyboard user sees on a control that draws no ring of its own.
///
/// A plain-styled button draws no bezel, so nothing on the screen says
/// where the keyboard focus is.  The ring is the accent colour at the
/// control's own radius, so it reads as focus rather than as decoration,
/// and it is invisible until the control actually holds focus.
public enum ClutchFocusRing {
    /// The stroke width of the ring.
    public static let width: CGFloat = 2
    /// The ring's corner radius, matching the control it wraps.
    public static let radius: CGFloat = ClutchRadius.control
    /// The ring's colour: the accent, so it reads as focus.
    public static var color: Color { ClutchColor.accent }

    /// How visible the ring is for a control in a given state.
    ///
    /// The ring belongs to focus and nothing else, so a control that does
    /// not hold focus draws none of it.
    public static func opacity(isFocused: Bool) -> Double {
        isFocused ? 1 : 0
    }

    /// The ring's animation, or none at all when the user asked for less
    /// motion.
    ///
    /// A focus ring that fades in is a courtesy, not information, so the
    /// reduced-motion setting takes it away rather than shortening it.
    public static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : ClutchMotion.quick
    }
}

/// Draws the focus ring on a control that draws no ring of its own.
///
/// The ring follows the control's keyboard focus, so a keyboard user can
/// see where the focus is, and it follows Reduce Motion, so a user who
/// asked for less motion gets the ring without the fade.
public struct ClutchFocusRingModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool

    public func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .overlay {
                RoundedRectangle(cornerRadius: ClutchFocusRing.radius, style: .continuous)
                    .stroke(ClutchFocusRing.color, lineWidth: ClutchFocusRing.width)
                    .opacity(ClutchFocusRing.opacity(isFocused: isFocused))
                    .allowsHitTesting(false)
            }
            .animation(ClutchFocusRing.animation(reduceMotion: reduceMotion), value: isFocused)
    }
}

extension View {
    /// Shows the focus ring while the control holds keyboard focus.
    ///
    /// Every plain-styled control in the apps carries this, so the ring is
    /// the same everywhere a keyboard user meets one.
    public func clutchFocusRing() -> some View {
        modifier(ClutchFocusRingModifier())
    }
}

// MARK: - Empty state

/// The one empty state.
///
/// A surface with nothing to show says it the same way everywhere: the
/// same symbol, the same title, and the same explanation.  The copy comes
/// from the caller and is shown exactly as it was written, so two surfaces
/// never drift into saying the same thing differently.
/// What the empty state shows.
///
/// The vocabulary lives outside the view so it can be named on its own: a
/// surface with nothing on it, one line in a list, or a search that matched
/// nothing.
public enum ClutchEmptyStateContent: Equatable {
    /// A whole surface with nothing on show: a symbol, a title, and a description.
    case surface(title: String, systemImage: String, description: String?)
    /// One line inside a list that has nothing to show.
    case inline(text: String)
    /// A search that matched nothing.
    case search(query: String)
}

public struct ClutchEmptyState<Actions: View>: View {
    /// What the empty state shows.
    public let content: ClutchEmptyStateContent
    /// The identifier the empty state carries, when it has one.
    public let accessibilityIdentifier: String?
    /// What the trailing action does.
    private let actions: Actions

    public init(
        _ content: ClutchEmptyStateContent,
        accessibilityIdentifier: String? = nil,
        @ViewBuilder actions: () -> Actions
    ) {
        self.content = content
        self.accessibilityIdentifier = accessibilityIdentifier
        self.actions = actions()
    }

    public var body: some View {
        switch content {
        case .surface(let title, let systemImage, let description):
            surface(title: title, systemImage: systemImage, description: description)
        case .inline(let text):
            Text(text)
                .font(ClutchFont.body)
                .foregroundStyle(ClutchColor.textSecondary)
                .modifier(ClutchIdentifier(identifier: accessibilityIdentifier))
        case .search(let query):
            ContentUnavailableView.search(text: query)
                .modifier(ClutchIdentifier(identifier: accessibilityIdentifier))
        }
    }

    @ViewBuilder
    private func surface(title: String, systemImage: String, description: String?) -> some View {
        if let description {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                Text(description)
            } actions: {
                actions
            }
        } else {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                EmptyView()
            } actions: {
                actions
            }
        }
    }
}

extension ClutchEmptyState where Actions == EmptyView {
    /// An empty state with no trailing action.
    public init(_ content: ClutchEmptyStateContent, accessibilityIdentifier: String? = nil) {
        self.init(content, accessibilityIdentifier: accessibilityIdentifier, actions: { EmptyView() })
    }
}

// MARK: - Section header

/// The one section header.
///
/// A section header is drawn the same way wherever it appears: the dense
/// section-label type, in the secondary colour, and marked as a header so
/// a screen reader announces it as one.
public struct ClutchSectionHeader: View {
    /// The label the header shows.
    public let title: String
    /// The identifier the header carries, when it has one.
    public let accessibilityIdentifier: String?

    public init(_ title: String, accessibilityIdentifier: String? = nil) {
        self.title = title
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    public var body: some View {
        Text(title)
            .font(ClutchFont.sectionLabel)
            .foregroundStyle(ClutchColor.textSecondary)
            .accessibilityAddTraits(.isHeader)
            .modifier(ClutchIdentifier(identifier: accessibilityIdentifier))
    }
}

/// Carries an accessibility identifier only when there is one.
private struct ClutchIdentifier: ViewModifier {
    let identifier: String?

    func body(content: Content) -> some View {
        if let identifier {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}
