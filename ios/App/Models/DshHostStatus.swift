import Foundation

/// What the host status screen shows about one host.
///
/// The screen is assembled from what the app already knows about the host,
/// so the facts go in and the rows come out:  the view draws them, and the
/// tests read them without a host on the far end and without a device.
///
/// Nothing here invents a value.  Every row is either something the app
/// holds about the host, or something the host itself answered, and a
/// value the app has no source for is left out rather than guessed at.
public struct DshHostStatus: Equatable, Sendable {

    /// How the Clutch sidecar on that host stands with this device.
    ///
    /// The sidecar is a process of its own on its own port, so it can
    /// answer while the dsh host does not, and the owner has to know which
    /// of the two went away.
    public enum Sidecar: Equatable, Sendable {
        /// The sidecar has not been asked yet.
        case unknown
        /// The sidecar answered and accepted this device.
        case healthy
        /// The sidecar could not be reached.
        case unreachable(String)
        /// This device holds no token for the sidecar, so it cannot ask.
        case notPaired
    }

    /// One row of the status section.
    public struct Row: Equatable, Identifiable, Sendable {
        public let id: String
        public let label: String
        public let value: String

        public init(id: String, label: String, value: String) {
            self.id = id
            self.label = label
            self.value = value
        }
    }

    /// The host's name.
    public var name: String
    /// The host's address.
    public var address: String
    /// Where the dsh host client stands with this host.
    public var state: DshHostClient.State
    /// How the sidecar on this host stands with this device.
    public var sidecar: Sidecar
    /// The engines the host offers, or nil when its catalog has not been read.
    public var engines: [String]?
    /// When the app last heard from the host.
    public var lastContact: Date?
    /// When the app last confirmed the host online.
    public var lastConfirmedOnline: Date?
    /// Whether a call or a connection is in flight.
    public var isBusy: Bool

    public init(
        name: String,
        address: String,
        state: DshHostClient.State,
        sidecar: Sidecar = .unknown,
        engines: [String]? = nil,
        lastContact: Date? = nil,
        lastConfirmedOnline: Date? = nil,
        isBusy: Bool = false
    ) {
        self.name = name
        self.address = address
        self.state = state
        self.sidecar = sidecar
        self.engines = engines
        self.lastContact = lastContact
        self.lastConfirmedOnline = lastConfirmedOnline
        self.isBusy = isBusy
    }

    // MARK: - The rows

    /// The rows the status section draws, in the order it draws them.
    public var rows: [Row] {
        [
            Row(id: "host", label: "Host", value: name),
            Row(id: "address", label: "Address", value: address),
            Row(id: "state", label: "Host Status", value: stateLabel),
            Row(id: "sidecar", label: "Sidecar", value: sidecarLabel),
            Row(id: "lastContact", label: "Last Contact", value: lastContactText),
            Row(id: "lastConfirmed", label: "Last Confirmed Online", value: lastConfirmedOnlineText),
            Row(id: "engines", label: "Engines", value: enginesText),
        ]
    }

    /// What the dsh host client says, in the words of the surface.
    private var stateLabel: String {
        switch state {
        case .connected: return "Reachable"
        case .connecting: return "Connecting"
        case .disconnected: return "Not Connected"
        case .failed: return "Unreachable"
        }
    }

    /// What the sidecar says, in the words of the surface.
    private var sidecarLabel: String {
        switch sidecar {
        case .unknown: return "Not Checked"
        case .healthy: return "Reachable"
        case .unreachable: return "Unreachable"
        case .notPaired: return "Not Paired"
        }
    }

    /// When the app last heard from the host.
    private var lastContactText: String {
        guard let lastContact else { return "Never Contacted" }
        return lastContact.formatted(Self.timeFormat)
    }

    /// When the app last confirmed the host online.
    ///
    /// The host list writes the same record the same way, so the two
    /// surfaces never disagree about when a host was last seen.
    private var lastConfirmedOnlineText: String {
        guard let lastConfirmedOnline else { return "No Online Check Recorded" }
        return lastConfirmedOnline.formatted(Self.timeFormat)
    }

    /// The engines the host offers.
    ///
    /// An empty list is a host that offers none, and a list that was never
    /// read is a host the app does not know yet:  the two are different
    /// answers, so they read differently.
    private var enginesText: String {
        guard let engines else { return "Unknown" }
        guard !engines.isEmpty else { return "None Available" }
        return engines.joined(separator: ", ")
    }

    // MARK: - The guidance

    /// What the owner can do about a host that is not reachable.
    ///
    /// The words are the ones the unreachable card and the degraded strip
    /// already use, so the surfaces cannot tell the owner two different
    /// things about the same host.
    public var guidance: String? {
        if case .failed(let reason) = state {
            return Copy.gap(Self.unreachableGuidance, reason)
        }
        switch sidecar {
        case .unreachable(let reason):
            return Copy.gap(Self.unreachableGuidance, reason)
        case .notPaired:
            return Copy.gap(
                "\(name) needs a fresh pairing code.",
                "On the Mac, run \(Copy.pairCommand) and scan the code, or paste the link it copies."
            )
        case .unknown, .healthy:
            return nil
        }
    }

    /// What to check when the host does not answer.
    ///
    /// The same sentence the unreachable card carries, word for word.
    public static let unreachableGuidance = "Make sure Tailscale is connected on this device and clutch is running on the Mac."

    // MARK: - The times

    /// How a time is written on the status screen.
    ///
    /// The zone is fixed, so the screen does not change what it says when
    /// the device's clock does, and the host list writes its times this
    /// way too.
    private static let timeFormat = Date.FormatStyle(
        locale: Locale(identifier: "en_US"),
        timeZone: TimeZone(identifier: "America/Chicago") ?? .current
    )
    .month(.abbreviated).day().year().hour(.defaultDigits(amPM: .abbreviated)).minute()
}
