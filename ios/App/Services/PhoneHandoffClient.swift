import Foundation

/// The transport that carries a handoff to another device.
///
/// The host is the only always-on channel the Mac and the phone share, so
/// the handoff rides the same authenticated sidecar API the chat and the
/// session calls use.  The credential is the chat token, and it never
/// leaves the device.
public enum PhoneHandoffClient {
    /// The route the handoffs travel on.
    public static let path = "/clutch/v1/handoff"

    /// Hands a conversation to the host, for the phone to take.
    ///
    /// The answer says whether the phone has been heard from, so the
    /// sender can report a handoff that has not reached the phone rather
    /// than passing for one that has.
    public static func send(
        _ payload: PhoneHandoffPayload,
        to host: ClutchHost,
        timeout: TimeInterval = 10
    ) async throws -> PhoneHandoffDelivery {
        guard let token = host.chatToken, !token.isEmpty else { throw ChatClientError.missingToken }
        guard let url = endpoint(for: host) else { throw ChatClientError.badHost }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        request.httpBody = try encoder.encode(payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            throw ChatClientError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try decodeDelivery(data)
    }

    /// The conversation waiting for the phone, when there is one.
    ///
    /// Looking does not take the handoff off the host:  it stays there
    /// until the phone acknowledges it by the id in the inbox, once it
    /// has routed the thread.
    public static func pending(host: ClutchHost, timeout: TimeInterval = 10) async throws -> PhoneHandoffInbox? {
        guard let token = host.chatToken, !token.isEmpty else { throw ChatClientError.missingToken }
        guard let url = endpoint(for: host) else { throw ChatClientError.badHost }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            throw ChatClientError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try decodeInbox(data)
    }

    /// The host's answer about a handoff it took.
    ///
    /// The host says when the phone last asked, and whether that was
    /// lately enough to call the phone reachable.
    static func decodeDelivery(_ data: Data) throws -> PhoneHandoffDelivery {
        struct Body: Decodable {
            var id: String
            var phoneSeenAt: Double?
            var phoneReachable: Bool?
        }
        let body = try JSONDecoder().decode(Body.self, from: data)
        let seen = body.phoneSeenAt.map { Date(timeIntervalSince1970: $0 / 1_000) }
        return PhoneHandoffDelivery(
            id: body.id,
            phoneSeenAt: seen,
            phoneReachable: body.phoneReachable ?? false
        )
    }

    /// Tells the host the phone has the handoff, so it can come off the shelf.
    ///
    /// The acknowledgement names the handoff by the id the host gave it,
    /// so a late acknowledgement for a handoff that has been replaced
    /// takes nothing off the shelf.
    public static func acknowledge(pendingId: String, on host: ClutchHost, timeout: TimeInterval = 10) async throws {
        guard let token = host.chatToken, !token.isEmpty else { throw ChatClientError.missingToken }
        guard let url = endpoint(for: host) else { throw ChatClientError.badHost }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        request.httpBody = try JSONEncoder().encode(["pendingId": pendingId])
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            throw ChatClientError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    /// The conversation the host is holding, when it is holding one.
    static func decodeInbox(_ data: Data) throws -> PhoneHandoffInbox? {
        struct Body: Decodable {
            var payload: PhoneHandoffPayload?
            var pendingId: String?
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .phoneHandoff
        let body = try decoder.decode(Body.self, from: data)
        guard let payload = body.payload else { return nil }
        return PhoneHandoffInbox(payload: payload, pendingId: body.pendingId)
    }

    /// What a failed handoff says, in the words the owner reads.
    public static func failureMessage(_ error: Error) -> String {
        switch error {
        case ChatClientError.missingToken:
            return "This host is not paired on this device."
        case ChatClientError.badHost:
            return "This host has no usable address."
        case ChatClientError.http(let code):
            return "The host answered \(code)."
        default:
            return "The host could not be reached."
        }
    }

    /// Why the last request failed, without saying what it touched.
    public static func failureReason(_ error: Error) -> String {
        switch error {
        case ChatClientError.missingToken: return "no credential"
        case ChatClientError.badHost: return "no address"
        case ChatClientError.http(let code): return "status=\(code)"
        default: return "transport"
        }
    }

    /// The route on one host.
    private static func endpoint(for host: ClutchHost) -> URL? {
        var components = URLComponents()
        components.scheme = host.origin.scheme
        components.host = host.origin.host
        components.port = host.chatPort
        components.path = path
        return components.url
    }

    /// The host writes the handoff time in ISO 8601, with or without a fraction.
    static let iso8601 = ISO8601DateFormatter()

    /// The same scale, with the fraction a host that uses milliseconds writes.
    static let iso8601Fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

extension JSONDecoder.DateDecodingStrategy {
    /// Reads the handoff time, in either of the two shapes a host writes.
    static let phoneHandoff = JSONDecoder.DateDecodingStrategy.custom { decoder in
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        if let date = PhoneHandoffClient.iso8601.date(from: text) { return date }
        if let date = PhoneHandoffClient.iso8601Fractional.date(from: text) { return date }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "the handoff time is not an ISO 8601 date"
        )
    }
}
