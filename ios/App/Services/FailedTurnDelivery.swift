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
///
/// The host's history carries no id for a prompt, so a prompt with the
/// attempt's words cannot be tied to this attempt:  another client may
/// have sent the same words.  A check that read such a prompt as the
/// attempt would clear a turn that may still be running, so no outcome
/// here claims the host took the turn.
public enum ThreadCheckOutcome: Equatable {
    /// The host's history carries a prompt with the attempt's words, but
    /// nothing ties that prompt to this attempt:  another client may
    /// have sent the same words.  The turn may still be running, so it
    /// stays uncertain.
    case hostHasTheWordsButNotThisTurn
    /// The host's history arrived and carries no prompt with the
    /// attempt's words:  the host may have taken the turn and not shown
    /// it yet, so the turn stays uncertain.
    case hostHasNotShownTheTurn
    /// The history cannot hold every turn, so it cannot say.
    case historyTooShortToTell
    /// The history never arrived, so the check has nothing to read.
    case historyUnavailable
}

/// Reads what a check of the thread found.
///
/// The check reloads the transcript from the host.  The host's history
/// carries no id for a prompt, so the words of an attempt cannot be
/// told from the words of another turn that carried the same text:  a
/// client on another device may have sent the same words while the
/// check was running.  So the check never says the host took the turn.
/// What it can say is what the host's history carries:  the words of the
/// attempt, or none of them.
///
/// The count of the prompts with those words cannot say which attempt
/// they are, so it is not read as one.  A history that carries one more
/// prompt with those words than the transcript showed may carry another
/// client's prompt, and a check that read it as this attempt would clear
/// a turn that may still be running.
///
/// A history too short to hold every turn cannot say anything either
/// way.  A check that never got the history has nothing to read:  the
/// transcript still on screen is the one that holds the words of the
/// turn that failed, so it cannot be read as the host's truth in either
/// direction:  it would claim the host took a turn it never saw, or offer
/// a second copy of words the host already has.
public enum ThreadCheck {
    /// The outcome of a check.
    ///
    /// The caller says what the host's history carries:  the attempt's
    /// words, or none of them.  It never says the host took the turn,
    /// because nothing in the history can be tied to the attempt.
    public static func outcome(
        hostHasTheWords: Bool,
        historyMayBeTruncated: Bool,
        historyLoaded: Bool
    ) -> ThreadCheckOutcome {
        if !historyLoaded { return .historyUnavailable }
        // The history is a tail of the thread, so the newest prompts are
        // the ones it holds:  a slice too short to hold every turn still
        // says the host has these words.
        if hostHasTheWords { return .hostHasTheWordsButNotThisTurn }
        if historyMayBeTruncated { return .historyTooShortToTell }
        return .hostHasNotShownTheTurn
    }

    /// Whether the host's history carries the attempt's words.
    ///
    /// The words are compared the way the transcript compares them, with
    /// the spaces at the ends taken off, so a prompt that was sent with
    /// a trailing space counts as the same words.
    ///
    /// The words are not the attempt:  the host's history carries no id
    /// for a prompt, so a prompt with these words may be another
    /// client's.
    public static func hasTheWords(in prompts: [String], text: String) -> Bool {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return prompts.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == wanted }
    }
}
