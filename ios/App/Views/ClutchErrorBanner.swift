import SwiftUI

/// How badly a failure went, and how every surface draws it.
///
/// The severity carries the symbol, the colours, and the word a screen
/// reader says before the message, so the surfaces that show a failure all
/// say the same thing about it.  The message itself is never touched: the
/// caller hands over the words and the banner shows exactly those.
public enum ClutchErrorSeverity: String, CaseIterable {
    case error
    case warning
    case info

    /// The symbol that leads the message.
    public var symbol: String {
        switch self {
        case .error: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    /// The colour the symbol and the message wear.
    public var color: Color {
        switch self {
        case .error: return ClutchColor.danger
        case .warning: return ClutchColor.warning
        case .info: return ClutchColor.info
        }
    }

    /// The wash the banner sits on.
    public var wash: Color {
        switch self {
        case .error: return ClutchColor.dangerWash
        case .warning: return ClutchColor.warningWash
        case .info: return ClutchColor.infoWash
        }
    }

    /// The word the accessibility label names the severity with.
    public var spokenName: String {
        switch self {
        case .error: return "Error"
        case .warning: return "Warning"
        case .info: return "Information"
        }
    }
}

/// What a failure banner shows, as data.
///
/// The state is data rather than a view so that what the banner says can
/// be read without a device: the severity, the message exactly as the
/// caller wrote it, and the optional action and dismiss affordances.
public struct ClutchErrorBannerState: Equatable {
    /// How badly it went.
    public var severity: ClutchErrorSeverity
    /// The message, verbatim.
    public var message: String
    /// The title of the trailing action, when the banner offers one.
    public var actionTitle: String?
    /// Whether the banner offers a dismiss control.
    public var isDismissable: Bool
    /// The longest the message runs before it truncates; nil lets it run.
    public var lineLimit: Int?
    /// The identifier the message carries for the UI tests.
    public var accessibilityIdentifier: String?

    public init(
        severity: ClutchErrorSeverity,
        message: String,
        actionTitle: String? = nil,
        isDismissable: Bool = false,
        lineLimit: Int? = nil,
        accessibilityIdentifier: String? = nil
    ) {
        self.severity = severity
        self.message = message
        self.actionTitle = actionTitle
        self.isDismissable = isDismissable
        self.lineLimit = lineLimit
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    /// What a screen reader says: the severity first, then the message.
    public var accessibilityLabel: String {
        Copy.gap("\(severity.spokenName).", message)
    }
}

/// The banner's layout, taken from the token layer.
///
/// Every measurement the banner draws with comes from here, so a surface
/// that shows a failure draws it the same way as every other one.
public enum ClutchErrorBannerMetrics {
    /// The inset between the wash and the message.
    public static let horizontalPadding = ClutchSpacing.gutter
    /// The inset between the wash and the top and bottom edges.
    public static let verticalPadding = ClutchSpacing.snug
    /// The gap between the symbol, the message, and the action.
    public static let contentSpacing = ClutchSpacing.snug
    /// The corner the wash rounds to.
    public static let cornerRadius = ClutchRadius.card
    /// The size the message is drawn at.
    public static let messageFont = ClutchFont.caption
    /// The size the trailing action is drawn at.
    public static let actionFont = ClutchFont.captionStrong
}

/// The one banner every failure surface shows.
///
/// A failure reads the same wherever it appears: the same severity, the
/// same symbol, the same colours, and the message exactly as the caller
/// wrote it.  The message is one accessibility element whose label names
/// the severity before the words, and the banner takes no focus when it
/// appears, so a failure never steals the place the owner was reading.
struct ClutchErrorBanner: View {
    /// What the banner shows.
    let state: ClutchErrorBannerState
    /// What the trailing action does.
    var onAction: (() -> Void)?
    /// What the dismiss control does.
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: ClutchErrorBannerMetrics.contentSpacing) {
            Image(systemName: state.severity.symbol)
                .foregroundStyle(state.severity.color)
                .accessibilityHidden(true)
            message
            Spacer(minLength: 0)
            if let actionTitle = state.actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.plain)
                    .clutchFocusRing()
                    .font(ClutchErrorBannerMetrics.actionFont)
            }
            if state.isDismissable, let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(ClutchErrorBannerMetrics.actionFont)
                }
                .buttonStyle(.plain)
                .clutchFocusRing()
                .clutchTapTarget()
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.horizontal, ClutchErrorBannerMetrics.horizontalPadding)
        .padding(.vertical, ClutchErrorBannerMetrics.verticalPadding)
        .background(
            state.severity.wash,
            in: RoundedRectangle(
                cornerRadius: ClutchErrorBannerMetrics.cornerRadius,
                style: .continuous
            )
        )
    }

    /// The message, as the one element that names the severity and then
    /// the words.
    private var message: some View {
        Text(state.message)
            .font(ClutchErrorBannerMetrics.messageFont)
            .foregroundStyle(state.severity.color)
            .fixedSize(horizontal: false, vertical: true)
            .lineLimit(state.lineLimit)
            .clutchTooltip(state.message, whenTruncated: state.lineLimit != nil)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(state.accessibilityLabel)
            .clutchAccessibilityIdentifier(state.accessibilityIdentifier)
    }
}

private extension View {
    /// Adds a tooltip, but only where the message is one that truncates.
    @ViewBuilder
    func clutchTooltip(_ text: String, whenTruncated truncated: Bool) -> some View {
        if truncated {
            self.help(text)
        } else {
            self
        }
    }

    /// Carries an identifier only when there is one.
    @ViewBuilder
    func clutchAccessibilityIdentifier(_ identifier: String?) -> some View {
        if let identifier {
            self.accessibilityIdentifier(identifier)
        } else {
            self
        }
    }
}
