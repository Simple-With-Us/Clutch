import Foundation

/// Whether a failed turn certainly never reached the sidecar, or may have.
///
/// The transcript offers a retry on the turn that failed.  A failure
/// that certainly happened before the request was delivered can be
/// sent again, because the sidecar never took the turn.  A failure
/// that leaves the outcome unknown cannot: the sidecar may have taken
/// the turn and be running it now, and a second send would run the
/// same prompt twice.
public enum FailedTurnDelivery: Equatable {
    /// The host refused the turn, or the prompt certainly never left the
    /// device: a retry sends it for the first time.
    case certain
    /// The host may have taken the turn and be running it now: a retry
    /// would send the same prompt twice.
    case uncertain
}

/// Classifies a transport error by what it says about delivery.
///
/// The taxonomy is the one SteerFailure already uses for a steer, so
/// the two agree about what a failure means.  A turn differs from a
/// steer in one place: a turn the host refused outright never reached
/// the sidecar, so a retry of it is safe.
public enum TurnFailureDelivery {
    /// Classifies how a turn failed by what it says about delivery.
    ///
    /// A refusal the host named is certain:  the host took the turn
    /// and then stopped on an error, or the stream ended before the
    /// host said anything at all, and both leave the outcome unknown.
    /// The sidecar may have taken the turn and be running it now.
    public static func delivery(for outcome: TurnFailureOutcome) -> FailedTurnDelivery {
        switch outcome {
        case .refused:
            // The host named the refusal, so the turn never ran.
            return .certain
        case .endedEarly, .silent:
            // The host took the turn and stopped on an error, or the
            // stream ended before it said anything:  the sidecar may
            // have taken the turn and be running it now.
            return .uncertain
        }
    }

    /// Classifies a transport error by what it says about delivery.
    ///
    /// The failures that leave the outcome unknown are a timeout, a lost
    /// connection, a cancelled request, an answer that is not an HTTP
    /// response, a response that could not be read, and any error the
    /// client does not recognise.  Only the failures that establish that
    /// the request never left the device are certain:  no host, no
    /// route, no network, no TLS and no request to send, plus a refusal
    /// the host names before it took the turn.
    public static func delivery(for error: Error) -> FailedTurnDelivery {
        if let clientError = error as? ChatClientError {
            switch clientError {
            case .missingToken, .badHost:
                // The request never left the device: there is no host
                // to send it to, or no token to send it with.
                return .certain
            case .http(let code):
                // The host answered and refused the turn, so it never
                // took it: a retry sends the prompt for the first time.
                // Any other status leaves the outcome unknown, because
                // nothing says what the sidecar did with the request.
                return code == 409 ? .certain : .uncertain
            case .steerRejected:
                // The refusal names a steering request and not this
                // turn, so it says nothing about what the sidecar did
                // with this turn.
                return .uncertain
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
                 .notConnectedToInternet, .secureConnectionFailed, .badURL,
                 .unsupportedURL, .internationalRoamingOff, .dataNotAllowed:
                // These failures establish that the request never left the
                // device:  no host, no route, no network, no TLS, and no
                // request to send in the first place.
                return .certain
            default:
                // Every other URL failure may have happened after the
                // sidecar took the request.  A timeout, a lost connection,
                // a cancelled request and an answer that could not be
                // read all say the same thing:  nothing says the turn
                // never ran.
                return .uncertain
            }
        }
        // An error the client does not recognise may have come from the
        // sidecar rather than from the code that built the request, so
        // nothing says the turn never ran.  The owner is sent to the
        // thread instead of being handed a second send.
        return .uncertain
    }
}

/// How a turn failed, as the host reported it.
public enum TurnFailureOutcome: Equatable {
    /// The host named a refusal, so the turn never ran.
    case refused(String)
    /// The host took the turn and then ended it without completing:
    /// an error stop reason, or a failure after the host had already
    /// produced output.
    case endedEarly(String)
    /// The stream ended without the host saying anything about how
    /// the turn went:  no event is not proof of no send.
    case silent
}

/// What a check of the thread found about a turn whose delivery was
/// uncertain.
public enum ThreadCheckOutcome: Equatable {
    /// The host's history shows this attempt:  a prompt with the
    /// attempt's own words arrived after the attempt was made, so the
    /// host took the turn and the failure is over.
    case hostTookTheTurn
    /// The host's history arrived and does not show this attempt:  the
    /// words are not there, or they were already there before the
    /// attempt was made.  Neither says the host refused the turn, and
    /// the host may have taken it and not shown it yet, so the turn
    /// stays uncertain.
    case hostHasNotShownTheTurn
    /// The history cannot hold every turn, so it cannot say.
    case historyTooShortToTell
    /// The history never arrived, so the check has nothing to read.
    case historyUnavailable
}

/// Reads what a check of the thread found.
///
/// The check reloads the transcript from the host.  The host's history
/// carries no prompt id, so a prompt with the turn's words proves
/// nothing on its own:  the same words may have been sent before, and a
/// turn that was never taken would then be read as a turn that was.
/// What tells one attempt from another is a prompt that arrived after
/// this attempt was made, so the check counts the prompts with those
/// words before the attempt and after it.
///
/// The count tells the host took the turn.  It cannot tell the host
/// never took it:  a turn the host accepted may not be in its history
/// yet, so a check that finds no new prompt says the host has not shown
/// the turn and nothing more.  The turn stays uncertain and the owner is
/// sent to the host.
///
/// A history too short to hold every turn cannot say anything either
/// way.  A check that never got the history has nothing to read:  the
/// transcript still on screen is the one that holds the words of the turn
/// that failed, so it cannot be read as the host's truth in either
/// direction:  it would claim the host took a turn it never saw, or offer
/// a second copy of words the host already has.
public enum ThreadCheck {
    /// The outcome of a check.
    ///
    /// The attempt's own answer is given, not a guess:  the caller
    /// counts the prompts with the attempt's words before the attempt
    /// and after it, and says whether the host showed one more.
    public static func outcome(
        attemptWasAccepted: Bool,
        historyMayBeTruncated: Bool,
        historyLoaded: Bool
    ) -> ThreadCheckOutcome {
        if !historyLoaded { return .historyUnavailable }
        if attemptWasAccepted { return .hostTookTheTurn }
        if historyMayBeTruncated { return .historyTooShortToTell }
        return .hostHasNotShownTheTurn
    }

    /// Counts the prompts that carry the attempt's words.
    ///
    /// The words are compared the way the transcript compares them, with
    /// the spaces at the ends taken off, so a prompt that was sent with
    /// a trailing space counts as the same words.
    public static func matchingPromptCount(in prompts: [String], text: String) -> Int {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return prompts.filter { $0.trimmingCharacters(in: .whitespacesAndNewlines) == wanted }.count
    }
}
