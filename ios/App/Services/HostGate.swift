import Foundation

/// How the active host stands with this device, as the native apps can see it.
///
/// The web canvas used to answer this by asking the web origin for its auth
/// wall.  The native apps never speak to the web origin, so they ask the
/// sidecar's own health route instead: the same gate the session list passes,
/// so the answer is the one the surfaces will actually meet.
public enum HostGateState: Equatable, Sendable {
    /// The sidecar answered and accepted this device.
    case ready
    /// The sidecar is there, but it does not accept this device's token.
    case needsPairing
    /// The sidecar could not be reached at all.
    case unreachable(String)
    /// The sidecar did not answer in time.
    ///
    /// This is not the same as a host that is gone.  A sleeping or busy Mac
    /// looks exactly like this: the health check asked and nothing came back
    /// inside the timeout.  The thread the owner is in the middle of, and
    /// the draft in it, are worth more than a card that says the host is
    /// gone, so a timeout degrades in place instead of replacing the
    /// surface.
    case timedOut(String)

    public var isReady: Bool { self == .ready }

    /// Whether the host only failed to answer in time.
    public var isDegraded: Bool {
        if case .timedOut = self { return true }
        return false
    }

    /// The card that replaces the surface, when there is one.
    ///
    /// A degraded state carries no card.  The card is for the states that
    /// really stop the surface from working, and a host that merely did not
    /// answer in time is not one of them.
    public var card: HostGateCardState? {
        switch self {
        case .ready, .timedOut: return nil
        case .needsPairing: return .needsPairing
        case .unreachable(let reason): return .unreachable(reason)
        }
    }

    /// Whether the gate state stops the surface from being used.
    public var blocksSurface: Bool { card != nil }

    /// What the degraded state says, when it has something to say.
    public var degradedReason: String? {
        if case .timedOut(let reason) = self { return reason }
        return nil
    }

    /// The host state the picker shows, when the gate knows better than the
    /// probe does.
    ///
    /// Both checks use the native service; the gate has the active surface's
    /// most recent answer, which takes precedence over a saved result.
    public var pickerStatus: HostStatus? {
        switch self {
        case .ready: return .online
        case .timedOut: return .unknown
        case .needsPairing, .unreachable: return card?.pickerStatus
        }
    }
}

/// The gate states that replace the surface with the card.
///
/// The card is its own type so a degraded state cannot be drawn as one: the
/// surface of a host that merely failed to answer in time stays on screen.
public enum HostGateCardState: Equatable, Sendable {
    /// The sidecar is there, but it does not accept this device's token.
    case needsPairing
    /// The sidecar could not be reached at all.
    case unreachable(String)

    /// The host state the picker shows beside the card.
    public var pickerStatus: HostStatus? {
        switch self {
        case .needsPairing: return .needsPairing
        case .unreachable: return .offline
        }
    }
}

/// The gate check, kept apart from the view so it can be tested on its own.
public enum HostGate {
    /// Classifies the sidecar's health answer.
    ///
    /// A `401` means the sidecar is running and refused this device's token,
    /// which is a pairing problem and not a reachability problem.  A `5xx`
    /// means the sidecar spoke but is broken, so the gate says so in one
    /// place instead of showing green here and failing on every surface.
    /// Other statuses indicate an incorrect address or unsupported service.
    public static func classify(status: Int) -> HostGateState {
        switch status {
        case 200: return .ready
        case 401: return .needsPairing
        case 403: return .unreachable("The native service refused this host address.\u{00A0} Check the host's trusted address and routing configuration.")
        case 500...599: return .unreachable("The host answered \(status).")
        default: return .unreachable("The native health check answered \(status).\u{00A0} Check the host's native service address and port.")
        }
    }

    /// Classifies a transport failure.
    ///
    /// A timeout is its own state rather than a failure like any other: the
    /// health check asked and nothing came back inside the timeout, which is
    /// what a sleeping or busy Mac looks like.  Every other transport
    /// failure is left alone here, so the caller keeps treating it as a
    /// host that cannot be reached.
    public static func classify(error: Error, timeout: TimeInterval) -> HostGateState? {
        guard isTimeout(error) else { return nil }
        return .timedOut(timeoutReason(seconds: timeout))
    }

    /// Whether the failure is the request running out of time.
    public static func isTimeout(_ error: Error) -> Bool {
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain, failure.code == NSURLErrorTimedOut {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return true
        }
        return false
    }

    /// What a timeout says, in the words the owner reads.
    private static func timeoutReason(seconds: TimeInterval) -> String {
        let rounded = seconds.rounded()
        let count = rounded == seconds ? "\(Int(rounded))" : "\(seconds)"
        // The unit follows the number that is printed, so a fractional
        // timeout reads "0.5 seconds" rather than "0.5 second".
        let unit = seconds == 1 ? "second" : "seconds"
        return "The host did not answer within \(count) \(unit)."
    }

    /// Asks the sidecar's health route how it stands with this device.
    ///
    /// A device with no token cannot ask, and it cannot be answered either,
    /// so it needs pairing.
    public static func check(host: ClutchHost, timeout: TimeInterval = 10) async -> HostGateState {
        await check(host: host, timeout: timeout, session: .shared)
    }

    /// The same check, over a session the caller hands over.
    ///
    /// The session is a parameter so a test can give the gate a transport
    /// that fails the way a slow host fails, instead of needing a host
    /// that is really not there.
    static func check(
        host: ClutchHost,
        timeout: TimeInterval,
        session: URLSession
    ) async -> HostGateState {
        guard let token = host.chatToken, !token.isEmpty else { return .needsPairing }
        guard let url = host.nativeServiceURL?.appendingPathComponent("clutch/v1/health") else {
            return .unreachable("This host has no usable chat address.")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status != 0 else {
                ClutchLog.host.notice("gate unreachable (no answer)")
                return .unreachable("The host did not answer.")
            }
            let state = classify(status: status)
            if state == .needsPairing {
                guard let failure = try? JSONDecoder().decode(NativeFailure.self, from: data),
                      failure.error == "unauthorized" else {
                    return .unreachable("This address returned a different sign-in service.\u{00A0} Check the host's native service address and port.")
                }
            }
            if state == .ready {
                guard let health = try? JSONDecoder().decode(NativeHealth.self, from: data), health.ok else {
                    return .unreachable("This address did not return a Clutch native health response.\u{00A0} Check the host's native service address and port.")
                }
            }
            switch state {
            case .ready: ClutchLog.host.debug("gate ready")
            case .needsPairing: ClutchLog.host.notice("gate needs pairing")
            case .unreachable: ClutchLog.host.error("gate unreachable status=\(status, privacy: .public)")
            case .timedOut: ClutchLog.host.notice("gate timed out")
            }
            return state
        } catch {
            // A timeout is not a host that is gone, so it gets its own
            // state: the surface stays up for it, and the owner keeps the
            // thread and the draft they were working on.
            if let state = classify(error: error, timeout: timeout) {
                ClutchLog.host.notice("gate timed out")
                return state
            }
            ClutchLog.host.error("gate unreachable (transport)")
            return .unreachable(error.localizedDescription)
        }
    }

    private struct NativeHealth: Decodable {
        let ok: Bool
        let engines: [String]
    }

    private struct NativeFailure: Decodable {
        let error: String
    }
}


/// The health probe that is running, so one press means one probe.
///
/// The host that just failed to answer is the one the owner taps "Try
/// Again" on, and every tap used to open a fresh 10-second connection to
/// that same host.  This keeps the probe that is running and hands it
/// back, so a second tap waits for the probe already in flight instead of
/// opening another one against a host that just failed to answer.
final class HostGateProbe: @unchecked Sendable {
    /// A probe that is running.
    struct Running: Sendable {
        /// The probe's own number, so the probe that answered can be
        /// recognized and forgotten.
        let id: Int
        let task: Task<HostGateState, Never>
    }

    /// The check the probe runs, so a test can hand it a slow host
    /// instead of a host on the far end of a real network.
    private let check: @Sendable (ClutchHost) async -> HostGateState

    private let lock = NSLock()
    private var task: Task<HostGateState, Never>?
    private var target: WorkspaceHostIdentity?
    private var nextID = 0

    init(check: @escaping @Sendable (ClutchHost) async -> HostGateState = { await HostGate.check(host: $0) }) {
        self.check = check
    }

    /// The probe for this host, started if there is not one already.
    func probe(for host: ClutchHost, target: WorkspaceHostIdentity) -> Running {
        lock.lock()
        defer { lock.unlock() }
        if let running = task, self.target == target {
            return Running(id: nextID, task: running)
        }
        nextID += 1
        let fresh = Task { await check(host) }
        task = fresh
        self.target = target
        return Running(id: nextID, task: fresh)
    }

    /// Forgets the probe that has answered, so the next tap starts a
    /// fresh one.
    func forget(id: Int, target: WorkspaceHostIdentity) {
        lock.lock()
        defer { lock.unlock() }
        guard self.target == target, nextID == id else { return }
        task = nil
        self.target = nil
    }
}
