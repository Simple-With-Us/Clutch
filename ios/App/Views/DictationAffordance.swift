import SwiftUI

/// What the composer is doing with dictation, and what it says about it.
///
/// The state is derived from the controller's published values, so the
/// phone thread, the phone chat, and the Mac chat all speak one language
/// about dictation: a banner that says a recording is happening, a banner
/// that names the permission the owner has to grant, and a plain error
/// when the recogniser fails for any other reason.
public enum DictationAffordanceState: Equatable {
    /// Dictation is off.
    case idle
    /// The microphone is open and the transcript is still arriving.
    case listening(transcript: String)
    /// A permission was refused.  The owner has to change a setting.
    case denied(message: String)
    /// Dictation failed for a reason no setting fixes.
    case error(message: String)

    /// Whether the banner belongs on screen.
    public var isVisible: Bool { self != .idle }

    /// Whether the microphone is open right now.
    public var isRecording: Bool {
        if case .listening = self { return true }
        return false
    }

    /// Whether this state is a failure the owner has to act on.
    public var isError: Bool {
        switch self {
        case .denied, .error: return true
        case .idle, .listening: return false
        }
    }

    /// The headline of the banner.  It is a status, so it reads in
    /// sentence case.
    public var title: String? {
        switch self {
        case .idle: return nil
        case .listening: return "Listening\u{2026}"
        case .denied: return "Dictation blocked."
        case .error: return "Dictation failed."
        }
    }

    /// The body of the banner: the live partial transcript while the
    /// microphone is open, and the controller's own message when dictation
    /// failed.  The failure message is the controller's words, not a
    /// paraphrase, so the owner reads what the app actually said.
    public var detail: String? {
        switch self {
        case .idle:
            return nil
        case .listening(let transcript):
            let spoken = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            return spoken.isEmpty ? DictationAffordance.stopHint : spoken
        case .denied(let message), .error(let message):
            return message
        }
    }

    /// The label the banner publishes for this state.
    ///
    /// It names the state and carries the partial transcript, so a screen
    /// reader hears what is being dictated.
    public var accessibilityLabel: String {
        switch self {
        case .idle:
            return "Dictation is off."
        case .listening(let transcript):
            let spoken = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty else { return "Dictation is listening." }
            return Copy.gap("Dictation is listening.", spoken)
        case .denied(let message):
            return Copy.gap("Dictation blocked.", message)
        case .error(let message):
            return Copy.gap("Dictation failed.", message)
        }
    }
}

/// The dictation affordance every composer shares.
///
/// The mapping is a pure function of the controller's published values, so
/// a test can assert what the composer says without a microphone.
public enum DictationAffordance {
    /// The state the composer shows for the values a controller publishes.
    ///
    /// A recording wins over a message: the microphone is open now, and
    /// that is what the owner has to know.  A refused permission is a
    /// denial the owner can fix in Settings, and anything else is a plain
    /// failure.
    public static func state(
        isRecording: Bool,
        transcript: String,
        errorText: String?,
        isPermissionDenied: Bool
    ) -> DictationAffordanceState {
        if isRecording {
            return .listening(transcript: transcript)
        }
        if let errorText, !errorText.isEmpty {
            return isPermissionDenied ? .denied(message: errorText) : .error(message: errorText)
        }
        return .idle
    }

    /// The state the composer shows for a controller, read on the main
    /// actor where the controller lives.
    @MainActor
    public static func state(of controller: DictationController) -> DictationAffordanceState {
        state(
            isRecording: controller.isRecording,
            transcript: controller.transcript,
            errorText: controller.errorText,
            isPermissionDenied: controller.isPermissionDenied
        )
    }

    /// The labels the banner publishes for a state.
    ///
    /// There is exactly one: the banner is a single accessibility element,
    /// so the label carries the state and the partial transcript together
    /// and changes in place.  A screen reader hears the transcript as it
    /// arrives instead of a queue of separate announcements.
    public static func accessibilityLabels(for state: DictationAffordanceState) -> [String] {
        [state.accessibilityLabel]
    }

    /// How the owner stops a recording from the banner.  The Mac and the
    /// phone name the same control differently.
    static var stopHint: String {
        #if os(iOS)
        return "Tap the mic again to stop."
        #else
        return "Click the mic again to stop."
        #endif
    }
}

/// The banner a composer shows while dictation is happening.
///
/// It is one accessibility element: the strip reads as a single label
/// that names the state and carries the partial transcript, and the label
/// changes as the transcript arrives instead of stacking a queue of
/// announcements.
public struct DictationAffordanceBanner: View {
    private let state: DictationAffordanceState
    private let horizontalInset: CGFloat

    /// - Parameters:
    ///   - state: What the composer is doing with dictation right now.
    ///   - horizontalInset: The inset the strip's text takes from its
    ///     own edges.  A composer that already insets its content passes
    ///     zero, so the wash reaches the composer's own edge.
    public init(state: DictationAffordanceState, horizontalInset: CGFloat = ClutchSpacing.gutter) {
        self.state = state
        self.horizontalInset = horizontalInset
    }

    public var body: some View {
        if state.isVisible {
            HStack(alignment: .top, spacing: ClutchSpacing.base) {
                indicator
                    .padding(.top, ClutchSpacing.hair)
                VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                    if let title = state.title {
                        Text(title)
                            .font(ClutchFont.captionStrong)
                            .foregroundStyle(tint)
                    }
                    if let detail = state.detail {
                        Text(detail)
                            .font(ClutchFont.caption)
                            .foregroundStyle(state.isError ? ClutchColor.textPrimary : ClutchColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .lineLimit(detailLineLimit)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, horizontalInset)
            .padding(.vertical, ClutchSpacing.snug)
            .background(background)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(state.accessibilityLabel)
        }
    }

    /// The mark that says what the microphone is doing.
    @ViewBuilder
    private var indicator: some View {
        switch state {
        case .idle:
            EmptyView()
        case .listening:
            ProgressView()
                .scaleEffect(0.8)
        case .denied:
            Image(systemName: "mic.slash")
                .font(ClutchFont.caption)
                .foregroundStyle(tint)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(ClutchFont.caption)
                .foregroundStyle(tint)
        }
    }

    private var tint: Color {
        state.isError ? ClutchColor.danger : ClutchColor.accent
    }

    private var background: Color {
        state.isError ? ClutchColor.dangerWash : ClutchColor.accentWash
    }

    /// The transcript is a running line, so it stays short.  A failure
    /// message is never cut: the owner has to read what to do about it.
    private var detailLineLimit: Int? {
        switch state {
        case .listening: return 2
        case .idle, .denied, .error: return nil
        }
    }
}
