import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// The moments the app can mark with a haptic.
///
/// The list is the app's own vocabulary:  a surface says what happened and
/// the shared layer decides how it feels.  Nothing here knows about a view,
/// so the mapping can be tested without a device.
enum ClutchHapticEvent: String, CaseIterable, Sendable {
    /// The owner sent a turn.
    case messageSent
    /// The owner stopped a running turn.
    case turnStopped
    /// The engine is waiting on an answer.
    case permissionArrived
    /// The turn finished on its own.
    case turnCompleted
    /// The turn could not be sent.
    case sendFailed
    /// The owner picked a row in the home list.
    case threadSelected
    /// The event asks for silence.
    case none
}

/// The feel an event carries.
enum ClutchHapticKind: String, CaseIterable, Sendable {
    /// A turn finished.
    case success
    /// Something is waiting on the owner.
    case warning
    /// Something went wrong.
    case error
    /// A light tap, for an everyday action.
    case impactLight
    /// A firmer tap, for an action the owner means.
    case impactMedium
    /// A tick, for moving through a list.
    case selection
    /// No haptic at all.
    case none
}

/// The one place the app plays haptics.
///
/// Every surface routes its events here, so a send feels the same in the
/// thread view, in the chat view and on the Mac.  A Mac has no feedback to
/// give, so the firing layer is a no-op there.
enum ClutchHaptics {
    /// The kind an event carries.
    ///
    /// The mapping is pure:  the same event always answers with the same
    /// kind, and it answers with one kind and not a list of them.
    static func kind(for event: ClutchHapticEvent) -> ClutchHapticKind {
        switch event {
        case .messageSent: return .impactLight
        case .turnStopped: return .impactMedium
        case .permissionArrived: return .warning
        case .turnCompleted: return .success
        case .sendFailed: return .error
        case .threadSelected: return .selection
        case .none: return .none
        }
    }

    /// Plays the haptic an event carries.
    ///
    /// A platform without haptic generators plays nothing:  the Mac app
    /// shares this code, and a Mac has nothing to feel.
    static func play(_ event: ClutchHapticEvent) {
        playKind(kind(for: event))
    }

    /// Plays one kind of haptic.
    static func playKind(_ kind: ClutchHapticKind) {
        #if canImport(UIKit)
        // The feedback generators are main-actor objects, and every
        // surface that plays one is already on the main thread.
        MainActor.assumeIsolated {
            switch kind {
            case .none:
                return
            case .success:
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            case .warning:
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case .error:
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            case .impactLight:
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            case .impactMedium:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            case .selection:
                UISelectionFeedbackGenerator().selectionChanged()
            }
        }
        #endif
    }
}
