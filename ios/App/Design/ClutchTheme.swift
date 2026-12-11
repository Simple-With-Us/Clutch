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
/// transcript uses; `skeleton` is the slow pulse a loading placeholder
/// runs; the others are collapse and reveal transitions.
public enum ClutchMotion {
    public static let quick = Animation.easeInOut(duration: 0.15)
    public static let standard = Animation.easeInOut(duration: 0.2)
    public static let stream = Animation.linear(duration: 0.12)
    /// The pulse a loading placeholder runs.
    public static let skeleton = Animation.easeInOut(duration: 1.1)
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
///
/// The inset a card carries is part of the treatment, so a surface whose
/// padding is not the same on every side asks for that inset and the shape
/// still comes from here.  One card, one radius, one corner style.
public struct ClutchCardStyle: ViewModifier {
    let insets: EdgeInsets

    public func body(content: Content) -> some View {
        content
            .padding(insets)
            .background(
                ClutchColor.surface,
                in: RoundedRectangle(cornerRadius: ClutchRadius.card, style: .continuous)
            )
    }
}

extension View {
    /// The card, inset the same amount on every side.
    public func clutchCard(padding: CGFloat = ClutchSpacing.gutter) -> some View {
        clutchCard(insets: EdgeInsets(top: padding, leading: padding, bottom: padding, trailing: padding))
    }

    /// The card, inset the way the surface needs it.
    public func clutchCard(insets: EdgeInsets) -> some View {
        modifier(ClutchCardStyle(insets: insets))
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

// MARK: - Skeleton

/// The placeholder a surface draws while the content it will hold arrives.
///
/// A spinner says only that something is happening.  It does not say how
/// much is coming or what shape it has, so the surface jumps when the
/// content lands and the reader loses their place.  A skeleton draws the
/// content's own shape in the content's own tokens, so the surface holds
/// its layout and the content arrives into a place that already exists.
///
/// The skeleton is decorative.  It carries one accessibility label that
/// names the surface as loading, so VoiceOver hears a loading state
/// rather than an empty list, and the placeholder blocks themselves are
/// hidden from it.
public enum ClutchSkeleton {
    /// The number of placeholder rows a loading list draws by default.
    public static let defaultRowCount = 6

    /// The number of placeholder steps a loading plan draws by default.
    public static let defaultStepCount = 3

    /// The fill a placeholder block is drawn in.
    ///
    /// Its own colour, a step away from the surface it stands on, so the
    /// placeholder reads as an absence rather than as content, and it
    /// follows the appearance.
    public static let fill = Color.clutchDynamic(
        light: (r: 0.855, g: 0.855, b: 0.878),
        dark: (r: 0.216, g: 0.216, b: 0.231)
    )

    /// The corner radius of a placeholder line.
    public static var radius: CGFloat { ClutchRadius.control }

    /// The corner radius of a placeholder bubble, which is a bubble.
    public static var bubbleRadius: CGFloat { ClutchRadius.bubble }

    /// The gap between a row's two lines, which is the row's own gap.
    public static var rowGap: CGFloat { ClutchSpacing.hair }

    /// The gap between two placeholder rows.
    public static var listGap: CGFloat { ClutchSpacing.base }

    /// The share of the row a title line takes.
    public static let titleShare: CGFloat = 0.55

    /// The share of the row the line under the title takes.
    public static let metaShare: CGFloat = 0.32

    /// The share of the row a plan step's line takes.
    public static let stepShare: CGFloat = 0.8

    /// The shares of the reading column the placeholder bubbles take, in
    /// the order they are drawn:  the agent's, the owner's, the agent's.
    public static let bubbleShares: [CGFloat] = [0.62, 0.38, 0.48]

    /// The edge of a placeholder mark, which is a picture and keeps its
    /// own size.
    public static let markSize: CGFloat = 12

    /// The opacity a placeholder holds at while the pulse is at its dimmest.
    public static let restingOpacity: Double = 0.55

    /// The opacity a placeholder pulses up to.
    public static let peakOpacity: Double = 1.0

    /// The number of placeholder rows a loading list of `count` items draws.
    ///
    /// One row per item that is coming, and never a negative number of them.
    public static func rowCount(for count: Int) -> Int {
        max(count, 0)
    }

    /// The width a placeholder line takes inside an available width.
    ///
    /// The line takes a share of the room the row has and never more than
    /// the reading measure, so a placeholder in a wide window does not draw
    /// a bar wider than the text that will replace it.
    public static func lineWidth(available: CGFloat, share: CGFloat) -> CGFloat {
        max(0, ClutchReadingColumn.width(in: available) * share)
    }

    /// The opacity a placeholder draws at on a phase of the pulse.
    ///
    /// The pulse says the surface is working.  Reduce Motion takes it
    /// away:  the placeholder holds at the resting opacity instead of
    /// moving, so a surface that is loading does not shimmer for a reader
    /// who asked for no motion.
    public static func opacity(phase: Double, reduceMotion: Bool) -> Double {
        guard !reduceMotion else { return restingOpacity }
        let clamped = min(max(phase, 0), 1)
        return restingOpacity + (peakOpacity - restingOpacity) * clamped
    }

    /// The animation of the pulse, or none at all when the reader asked for
    /// less motion.
    public static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : ClutchMotion.skeleton
    }
}

/// One placeholder line:  the shape a line of text will take.
///
/// The height comes from the type role the line stands in for and not from
/// a number, so a reader who turns the text size up gets a taller
/// placeholder, exactly as the text that replaces it gets taller.  The
/// width is a share of the room the row has, so the placeholder holds the
/// same proportion on a phone and in a Mac window.
public struct ClutchSkeletonLine: View {
    private let role: Font
    private let share: CGFloat
    private let alignment: Alignment

    public init(role: Font, share: CGFloat, alignment: Alignment = .leading) {
        self.role = role
        self.share = share
        self.alignment = alignment
    }

    public var body: some View {
        // The text is the ruler:  it carries the role's own metrics and
        // nothing else, so the placeholder is exactly as tall as the words
        // that will land in it.
        Text("Ag")
            .font(role)
            .lineLimit(1)
            .opacity(0)
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                GeometryReader { proxy in
                    RoundedRectangle(cornerRadius: ClutchSkeleton.radius, style: .continuous)
                        .fill(ClutchSkeleton.fill)
                        .frame(
                            width: ClutchSkeleton.lineWidth(available: proxy.size.width, share: share),
                            height: proxy.size.height
                        )
                        .frame(maxWidth: .infinity, alignment: alignment)
                }
            }
    }
}

/// The placeholder row a loading list draws.
///
/// A thread row is a title and a line under it, and the placeholder draws
/// those two lines in the roles the row itself uses, with the row's own
/// gap and padding, so the content that arrives drops into a row that is
/// already there.
public struct ClutchSkeletonRow: View {
    private let titleRole: Font
    private let metaRole: Font
    private let gap: CGFloat

    public init(
        titleRole: Font = ClutchFont.caption,
        metaRole: Font = ClutchFont.micro,
        gap: CGFloat = ClutchSkeleton.rowGap
    ) {
        self.titleRole = titleRole
        self.metaRole = metaRole
        self.gap = gap
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: gap) {
            ClutchSkeletonLine(role: titleRole, share: ClutchSkeleton.titleShare)
            ClutchSkeletonLine(role: metaRole, share: ClutchSkeleton.metaShare)
        }
        .padding(.horizontal, ClutchSpacing.base)
        .padding(.vertical, ClutchSpacing.snug)
    }
}

/// The placeholder list a loading list surface draws.
///
/// The list draws one row per item that is coming, so the surface holds
/// the height the content will take and the reader sees the shape of what
/// is on its way.  It carries an accessibility label that names the
/// surface as loading, because a decorative placeholder must not read to
/// VoiceOver as an empty list.
public struct ClutchSkeletonList: View {
    private let rows: Int
    private let label: String
    private let titleRole: Font
    private let metaRole: Font
    private let gap: CGFloat

    public init(
        rows: Int = ClutchSkeleton.defaultRowCount,
        label: String,
        titleRole: Font = ClutchFont.caption,
        metaRole: Font = ClutchFont.micro,
        gap: CGFloat = ClutchSkeleton.listGap
    ) {
        self.rows = ClutchSkeleton.rowCount(for: rows)
        self.label = label
        self.titleRole = titleRole
        self.metaRole = metaRole
        self.gap = gap
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: gap) {
            ForEach(0..<rows, id: \.self) { _ in
                ClutchSkeletonRow(titleRole: titleRole, metaRole: metaRole)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .clutchSkeletonPulse()
    }
}

/// One placeholder bubble:  the shape a message will take.
///
/// A message is a bubble, and the placeholder draws a bubble:  the same
/// corner radius, the same padding inside it, and the same height as the
/// text that will fill it.  The owner's own messages sit on the trailing
/// edge and the agent's on the leading edge, as they do in the thread.
public struct ClutchSkeletonBubble: View {
    private let share: CGFloat
    private let isFromOwner: Bool

    public init(share: CGFloat, isFromOwner: Bool) {
        self.share = share
        self.isFromOwner = isFromOwner
    }

    public var body: some View {
        Text("Ag")
            .font(ClutchFont.body)
            .lineLimit(1)
            .opacity(0)
            .accessibilityHidden(true)
            .padding(.horizontal, ClutchSpacing.base)
            .padding(.vertical, ClutchSpacing.snug)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                GeometryReader { proxy in
                    // The bubble sits in the reading column, the way the
                    // transcript does, so the placeholder and the thread
                    // that replaces it start in the same place.
                    let available = proxy.size.width - 2 * ClutchSpacing.gutter
                    let edge = ClutchSpacing.gutter + ClutchReadingColumn.inset(in: available)
                    RoundedRectangle(cornerRadius: ClutchSkeleton.bubbleRadius, style: .continuous)
                        .fill(ClutchSkeleton.fill)
                        .frame(
                            width: ClutchSkeleton.lineWidth(available: available, share: share),
                            height: proxy.size.height
                        )
                        .frame(maxWidth: .infinity, alignment: isFromOwner ? .trailing : .leading)
                        .offset(x: isFromOwner ? -edge : edge)
                }
            }
    }
}

/// The placeholder transcript a loading thread draws.
///
/// The thread's messages are bubbles, and the placeholder draws bubbles:
/// the agent's on the leading edge, the owner's on the trailing edge.
public struct ClutchSkeletonTranscript: View {
    private let label: String

    public init(label: String) {
        self.label = label
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.cozy) {
            ForEach(Array(ClutchSkeleton.bubbleShares.enumerated()), id: \.offset) { index, share in
                ClutchSkeletonBubble(share: share, isFromOwner: !index.isMultiple(of: 2))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .clutchSkeletonPulse()
    }
}

/// One placeholder plan step:  the shape a step of the plan will take.
///
/// A step is a mark and a line of text, and the placeholder draws a mark
/// and a line of text in the roles the plan itself uses.
public struct ClutchSkeletonPlanStep: View {
    private let share: CGFloat

    public init(share: CGFloat = ClutchSkeleton.stepShare) {
        self.share = share
    }

    public var body: some View {
        HStack(alignment: .top, spacing: ClutchSpacing.tight) {
            // The mark a step carries is a picture, and a picture keeps
            // its own size.
            RoundedRectangle(cornerRadius: ClutchSkeleton.radius, style: .continuous)
                .fill(ClutchSkeleton.fill)
                .frame(width: ClutchSkeleton.markSize, height: ClutchSkeleton.markSize)
            ClutchSkeletonLine(role: ClutchFont.caption, share: share)
        }
    }
}

/// The placeholder plan a loading thread draws.
///
/// The plan is a list of steps, and the placeholder draws steps, so the
/// section the plan will fill holds its shape while the engine reports it.
public struct ClutchSkeletonPlan: View {
    private let label: String
    private let steps: Int

    public init(label: String, steps: Int = ClutchSkeleton.defaultStepCount) {
        self.label = label
        self.steps = ClutchSkeleton.rowCount(for: steps)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.base) {
            ForEach(0..<steps, id: \.self) { _ in
                ClutchSkeletonPlanStep()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .clutchSkeletonPulse()
    }
}

/// The pulse a skeleton runs, so a surface that is loading says so.
///
/// The pulse is a change of opacity, and a change of opacity is motion.
/// Reduce Motion takes it away:  the placeholder holds at its resting
/// opacity and does not move at all.
public struct ClutchSkeletonPulseModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public func body(content: Content) -> some View {
        if reduceMotion {
            content.opacity(ClutchSkeleton.opacity(phase: 0, reduceMotion: true))
        } else {
            PhaseAnimator([0.0, 1.0]) { phase in
                content
                    .opacity(ClutchSkeleton.opacity(phase: phase, reduceMotion: reduceMotion))
            } animation: { _ in
                ClutchSkeleton.animation(reduceMotion: reduceMotion)
            }
        }
    }
}

extension View {
    /// Runs the loading placeholder's pulse, unless Reduce Motion is on.
    ///
    /// The pulse is gated inside the modifier that draws it, the way the
    /// focus ring's fade is, so a call site has nothing of its own to
    /// gate.
    public func clutchSkeletonPulse() -> some View {
        modifier(ClutchSkeletonPulseModifier())
    }
}
