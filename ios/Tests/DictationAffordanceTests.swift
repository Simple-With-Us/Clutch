import XCTest
@testable import Clutch

/// E6: the dictation affordance every composer shares.
///
/// The composer has three things to say about dictation: it is listening,
/// the microphone is not allowed, or the recogniser failed for some other
/// reason.  The mapping from the controller's published values to those
/// states is a pure function, so it is asserted here without a microphone.
final class DictationAffordanceTests: XCTestCase {
    /// A recording reads as listening.
    func testARecordingReadsAsListening() {
        let state = DictationAffordance.state(
            isRecording: true,
            transcript: "run the tests",
            errorText: nil,
            isPermissionDenied: false
        )
        XCTAssertEqual(state, .listening(transcript: "run the tests"))
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.isRecording)
        XCTAssertFalse(state.isError)
    }

    /// A refused permission reads as denied and not as a plain failure,
    /// because it is the one failure the owner can fix in Settings.
    func testARefusedPermissionReadsAsDenied() {
        let state = DictationAffordance.state(
            isRecording: false,
            transcript: "",
            errorText: DictationMessage.speechPermissionDenied,
            isPermissionDenied: true
        )
        XCTAssertEqual(state, .denied(message: DictationMessage.speechPermissionDenied))
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.isError)
        XCTAssertFalse(state.isRecording)
    }

    /// The microphone permission is denied the same way.
    func testARefusedMicrophoneReadsAsDenied() {
        let state = DictationAffordance.state(
            isRecording: false,
            transcript: "",
            errorText: DictationMessage.microphonePermissionDenied,
            isPermissionDenied: true
        )
        XCTAssertEqual(state, .denied(message: DictationMessage.microphonePermissionDenied))
    }

    /// Any other failure reads as a plain error.
    func testAnotherFailureReadsAsAnError() {
        let message = "The speech recognizer stopped."
        let state = DictationAffordance.state(
            isRecording: false,
            transcript: "",
            errorText: message,
            isPermissionDenied: false
        )
        XCTAssertEqual(state, .error(message: message))
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.isError)
        XCTAssertFalse(state.isRecording)
    }

    /// No microphone and no message means there is nothing to say.
    func testIdleDictationSaysNothing() {
        let state = DictationAffordance.state(
            isRecording: false,
            transcript: "",
            errorText: nil,
            isPermissionDenied: false
        )
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(state.isVisible)
        XCTAssertNil(state.title)
        XCTAssertNil(state.detail)
    }

    /// A recording wins over a message that is still on screen: the
    /// microphone is open now, and that is what the owner has to know.
    func testARecordingWinsOverALeftoverMessage() {
        let state = DictationAffordance.state(
            isRecording: true,
            transcript: "hello",
            errorText: DictationMessage.speechPermissionDenied,
            isPermissionDenied: true
        )
        XCTAssertEqual(state, .listening(transcript: "hello"))
    }

    /// The denied label carries the controller's own words, so the owner
    /// reads what the app actually said.
    func testTheDeniedLabelCarriesTheControllersOwnMessage() {
        let state = DictationAffordance.state(
            isRecording: false,
            transcript: "",
            errorText: DictationMessage.speechPermissionDenied,
            isPermissionDenied: true
        )
        let label = state.accessibilityLabel
        XCTAssertTrue(label.contains(DictationMessage.speechPermissionDenied))
        XCTAssertTrue(label.contains("Speech recognition is not allowed."))
    }

    /// The listening label says it is listening, and it never reads as a
    /// failure.
    func testTheListeningLabelSaysItIsListeningAndNotThatItFailed() {
        let state = DictationAffordance.state(
            isRecording: true,
            transcript: "run the tests",
            errorText: nil,
            isPermissionDenied: false
        )
        let label = state.accessibilityLabel
        XCTAssertTrue(label.contains("listening"))
        XCTAssertFalse(label.lowercased().contains("failed"))
        XCTAssertFalse(label.lowercased().contains("error"))
        XCTAssertFalse(label.lowercased().contains("blocked"))
        XCTAssertFalse(state.isError)
    }

    /// The label carries the partial transcript, and it changes as the
    /// transcript arrives.
    func testTheListeningLabelCarriesThePartialTranscript() {
        let first = DictationAffordance.state(
            isRecording: true,
            transcript: "run the",
            errorText: nil,
            isPermissionDenied: false
        )
        let second = DictationAffordance.state(
            isRecording: true,
            transcript: "run the tests",
            errorText: nil,
            isPermissionDenied: false
        )
        XCTAssertTrue(first.accessibilityLabel.contains("run the"))
        XCTAssertTrue(second.accessibilityLabel.contains("run the tests"))
        XCTAssertNotEqual(first.accessibilityLabel, second.accessibilityLabel)
    }

    /// One label, and it is never empty: the banner is a single
    /// accessibility element, so the state and the transcript travel in
    /// one string that changes in place.
    func testTheAffordancePublishesExactlyOneLabelInEveryState() {
        let states: [DictationAffordanceState] = [
            .idle,
            .listening(transcript: "run the tests"),
            .denied(message: DictationMessage.speechPermissionDenied),
            .error(message: "The speech recognizer stopped.")
        ]
        for state in states {
            let labels = DictationAffordance.accessibilityLabels(for: state)
            XCTAssertEqual(labels.count, 1)
            XCTAssertFalse(labels[0].isEmpty)
            XCTAssertEqual(labels[0], state.accessibilityLabel)
        }
    }
}
