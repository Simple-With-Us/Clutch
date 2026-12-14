import Foundation

/// Whether this device can use the host's native service.
public enum HostStatus: String, Codable, Equatable {
    /// The native service accepted this device's pairing.
    case online
    /// The native service needs a current pairing token.
    case needsPairing
    /// Something answered, but it is not recognizably clutch web.
    case notClutch
    /// No answer (offline, wrong address, or Tailscale not connected).
    case offline
    case unknown

    public var label: String {
        switch self {
        case .online: return "Online"
        case .needsPairing: return "Pair Again"
        case .notClutch: return "Not Clutch"
        case .offline: return "Offline"
        case .unknown: return "Checking"
        }
    }

    public var symbol: String {
        switch self {
        case .online: return "checkmark.circle.fill"
        case .needsPairing: return "key.horizontal"
        case .notClutch: return "exclamationmark.triangle.fill"
        case .offline: return "xmark.circle.fill"
        case .unknown: return "circle.dotted"
        }
    }
}

/// What a paired host actually runs.  A `web` host is the full clutch stack
/// (dsh web plus the chat sidecar); a `codeServer` host runs only the chat
/// sidecar in front of a code engine — `mcode` (MiniMax Code) or `muse`
/// (Muse Code) — typically a Linux server.  Such a host has code threads but
/// no dsh host contract.
public enum HostKind: String, Codable, Equatable, Hashable, Sendable {
    case web
    case codeServer

    /// The kind stored in an archive, mapping the retired `miniMaxCode`
    /// spelling onto a code server so old pairings keep working.
    public static func fromStored(_ raw: String) -> HostKind {
        switch raw {
        case "codeServer", "miniMaxCode": return .codeServer
        default: return .web
        }
    }
}

/// One clutch web deployment the app can show — a Mac over Tailscale, or
/// `127.0.0.1:3180` when running in the Simulator on that Mac.
public struct ClutchHost: Identifiable, Codable, Equatable, Hashable {
    public var id: UUID
    public var name: String
    public var kind: HostKind
    /// `scheme://host[:port]` with no path.
    public var origin: URL
    /// The launch token from the pairing link.
    ///
    /// Kept for the life of the pairing: the dsh host client exchanges it
    /// for a signed cookie on every connect, and that cookie does not
    /// survive an app restart.  It lives in the keychain, not in the
    /// preferences file.
    public var pendingLaunchToken: String?
    /// The chat-bridge auth token (`Bearer` on `/clutch/v1/chat`).  Long-lived
    /// and refreshed on re-pair — unlike the launch token it is kept.  It
    /// lives in the keychain, not in the preferences file.
    public var chatToken: String?
    /// The sidecar's port on the same host.  3181 is the shipped default.
    public var chatPort: Int
    public var status: HostStatus
    public var lastChecked: Date?
    public var lastConfirmedOnlineAt: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        origin: URL,
        kind: HostKind = .web,
        pendingLaunchToken: String? = nil,
        chatToken: String? = nil,
        chatPort: Int = 3181,
        status: HostStatus = .unknown,
        lastChecked: Date? = nil,
        lastConfirmedOnlineAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.origin = origin
        self.pendingLaunchToken = pendingLaunchToken
        self.chatToken = chatToken
        self.chatPort = chatPort
        self.status = status
        self.lastChecked = lastChecked
        self.lastConfirmedOnlineAt = lastConfirmedOnlineAt ?? (status == .online ? lastChecked : nil)
    }

    // MARK: - Codable (chatToken/chatPort decode to defaults from pre-chat archives)

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, origin, pendingLaunchToken, chatToken, chatPort, status, lastChecked
        case lastConfirmedOnlineAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        // Hosts paired before server hosts existed are web hosts; the retired
        // `miniMaxCode` spelling still reads as a code server.
        kind = try c.decodeIfPresent(String.self, forKey: .kind).map(HostKind.fromStored) ?? .web
        origin = try c.decode(URL.self, forKey: .origin)
        pendingLaunchToken = try c.decodeIfPresent(String.self, forKey: .pendingLaunchToken)
        chatToken = try c.decodeIfPresent(String.self, forKey: .chatToken)
        chatPort = try c.decodeIfPresent(Int.self, forKey: .chatPort) ?? 3181
        status = try c.decodeIfPresent(HostStatus.self, forKey: .status) ?? .unknown
        lastChecked = try c.decodeIfPresent(Date.self, forKey: .lastChecked)
        lastConfirmedOnlineAt = try c.decodeIfPresent(Date.self, forKey: .lastConfirmedOnlineAt)
            ?? (status == .online ? lastChecked : nil)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(kind, forKey: .kind)
        try c.encode(origin, forKey: .origin)
        try c.encodeIfPresent(pendingLaunchToken, forKey: .pendingLaunchToken)
        try c.encodeIfPresent(chatToken, forKey: .chatToken)
        try c.encode(chatPort, forKey: .chatPort)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(lastChecked, forKey: .lastChecked)
        try c.encodeIfPresent(lastConfirmedOnlineAt, forKey: .lastConfirmedOnlineAt)
    }

    public init(pairing: PairingPayload) {
        self.init(name: pairing.name, origin: pairing.origin, kind: pairing.kind ?? .web, pendingLaunchToken: pairing.launchToken, chatToken: pairing.chatToken, chatPort: pairing.chatPort ?? 3181)
    }

    /// True for a code server host: code-engine threads only, and no dsh host
    /// contract behind it.
    public var isMiniMaxCodeOnly: Bool { kind == .codeServer }

    /// True when the sidecar runs on this machine, so a sidecar path names
    /// a file this app can open.
    ///
    /// Loopback only: a Tailscale or LAN address is another machine even
    /// when it is reachable without the internet, and treating its paths as
    /// local opens a wrong file or none at all.
    public var isLocal: Bool {
        var host = (origin.host ?? "").lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host == "::1" { return true }
        if host.hasPrefix("::ffff:") {
            let mapped = String(host.dropFirst("::ffff:".count))
            if mapped.contains(".") {
                host = mapped
            } else if mapped.contains(":") {
                // IPv4-mapped in hex form, e.g. ::ffff:7f00:1 — exactly
                // two hex hextets with the high byte 0x7f, nothing looser.
                let hextets = mapped.split(separator: ":", omittingEmptySubsequences: false)
                guard hextets.count == 2, hextets.allSatisfy({ $0.count <= 4 }),
                      let high = UInt16(hextets[0], radix: 16),
                      UInt16(hextets[1], radix: 16) != nil else { return false }
                return high >> 8 == 0x7f
            } else {
                // Or the whole 32-bit address as one hex word.
                guard mapped.count <= 8, let word = UInt32(mapped, radix: 16) else { return false }
                return word >> 24 == 0x7f
            }
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return false }
        return parts[0] == "127"
    }

    /// The identity of a pairing, as the surfaces key their loads by.
    ///
    /// Re-pairing the same host replaces the tokens, and a surface that kept
    /// the old ones would keep asking with a token the sidecar has already
    /// dropped.  Both tokens are part of the key, so a re-pair loads again.
    public var pairingKey: String {
        "\(id.uuidString)#\(chatToken ?? "")#\(pendingLaunchToken ?? "")"
    }

    /// The owner-facing label for the host kind.
    public var kindLabel: String {
        switch kind {
        case .web: return "Clutch Host"
        case .codeServer: return "Code Server"
        }
    }

    /// `host[:port]` for display.
    public var address: String {
        let host = origin.host ?? origin.absoluteString
        if let port = origin.port { return "\(host):\(port)" }
        return host
    }

    public var rootURL: URL {
        URL(string: "/", relativeTo: origin)?.absoluteURL ?? origin
    }

    /// The native endpoint, without pairing credentials or a web port.
    public var nativeServiceURL: URL? {
        var components = URLComponents()
        components.scheme = origin.scheme
        components.host = origin.host
        components.port = chatPort
        return components.url
    }

    /// The URL the web view opens: `/?token=…` while a launch token is
    /// pending, otherwise plain `/` (the cookie authenticates).
    public var launchURL: URL {
        guard let pendingLaunchToken, !pendingLaunchToken.isEmpty,
              var comps = URLComponents(url: rootURL, resolvingAgainstBaseURL: false) else {
            return rootURL
        }
        comps.queryItems = [URLQueryItem(name: "token", value: pendingLaunchToken)]
        return comps.url ?? rootURL
    }

    /// True when `url` is on this host's origin (same scheme, host, and port).
    public func isSameOrigin(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return false }
        return scheme == origin.scheme?.lowercased()
            && host == origin.host?.lowercased()
            && ClutchHost.effectivePort(url) == ClutchHost.effectivePort(origin)
    }

    static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

extension ClutchHost {
    /// What VoiceOver reads for this host in the picker:  the name, then
    /// the status in words.
    ///
    /// The picker draws a status mark beside every host it lists, and the
    /// mark is a picture:  its colour never reaches the ear.  So the
    /// spoken half of the picker names the status in words, the way the
    /// owner reads the word beside the mark.  The status is a parameter
    /// because a surface can know better than the probe does:  the host
    /// the owner is on speaks the state that surface shows.
    public func spokenSummary(status: HostStatus? = nil) -> String {
        "\(name), \((status ?? self.status).label)"
    }
}
