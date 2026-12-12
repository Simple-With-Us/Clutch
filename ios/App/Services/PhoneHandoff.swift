import Foundation

/// A conversation handed to another device.
///
/// The payload names the thread the way the app already names a thread:
/// the session id on the host that owns it, and the engine that numbered
/// it.  Every engine numbers its own sessions, so the engine rides with
/// the id, and a thread id means nothing without the host it lives on.
///
/// The host is named by its origin and not by its host id.  A host id is
/// minted by the device that paired the host, so the same host wears a
/// different id on the Mac and on the phone, and the origin is the one
/// name both devices agree on.  The receiving device resolves the origin
/// to the host it has paired itself, and the link it builds carries that
/// device's own host id.
public struct PhoneHandoffPayload: Codable, Equatable, Sendable {
    /// `scheme://host[:port]` of the host that owns the thread.
    public var hostOrigin: String
    /// The engine the thread runs on.
    public var engine: String
    /// The thread's session id, on that host and that engine.
    public var sessionId: String
    /// The thread's title, when it has one.
    public var title: String?
    /// When the handoff was made.
    public var createdAt: Date

    public init(
        hostOrigin: String,
        engine: String,
        sessionId: String,
        title: String? = nil,
        createdAt: Date = Date()
    ) {
        self.hostOrigin = hostOrigin
        self.engine = engine
        self.sessionId = sessionId
        self.title = title
        self.createdAt = createdAt
    }

    /// The origin the payload names, when it names one the app can read.
    public var origin: URL? { URL(string: hostOrigin) }

    /// The thread this payload names, on a device that has the host paired.
    public func threadLink(hostID: UUID?) -> ThreadLink {
        ThreadLink(sessionId: sessionId, hostId: hostID, engine: engine)
    }

    /// The deep link that opens this thread, in the shape the app reads.
    ///
    /// The link is the same one a shared link would be, so a handoff
    /// lands on the phone exactly as a tapped link lands.
    public func threadURL(hostID: UUID?) -> URL? {
        ThreadLink.url(sessionId: sessionId, hostId: hostID, engine: engine)
    }
}

/// What the host said about a handoff it took.
public struct PhoneHandoffDelivery: Equatable, Sendable {
    /// The id the host gave the handoff.
    public var id: String
    /// When the phone last asked the host for a handoff, when it ever has.
    public var phoneSeenAt: Date?
    /// Whether the phone has been heard from lately.
    public var phoneReachable: Bool

    public init(id: String, phoneSeenAt: Date? = nil, phoneReachable: Bool = false) {
        self.id = id
        self.phoneSeenAt = phoneSeenAt
        self.phoneReachable = phoneReachable
    }
}

/// What the host is holding for this phone, and the name it goes by.
///
/// The id is the shelf's own name for the handoff:  the phone gives it
/// back once it has routed the thread, and only then does the host take
/// the handoff off the shelf.
public struct PhoneHandoffInbox: Equatable, Sendable {
    /// The conversation the host is holding.
    public var payload: PhoneHandoffPayload
    /// The id the host gave the handoff, when it gave one.
    public var pendingId: String?

    public init(payload: PhoneHandoffPayload, pendingId: String? = nil) {
        self.payload = payload
        self.pendingId = pendingId
    }
}
