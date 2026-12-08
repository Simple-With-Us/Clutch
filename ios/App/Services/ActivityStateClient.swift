#if canImport(ActivityKit) && !os(macOS)
import Foundation

/// The host's own answer about what the engines are doing.
///
/// The route is the sidecar's (GET /clutch/v1/activity), reached over the
/// same authenticated channel the chat and the session calls use, and it
/// answers with the same shape the host pushes to a backgrounded phone:
/// the waiting and running counts, up to three threads with their status,
/// and when the state was written.
///
/// The timestamp is on Apple's reference-date scale — seconds since
/// 2001-01-01 — because that is the scale the host writes its pushed
/// content-state on, so one number means the same moment in both places.
/// The decoder names that scale instead of taking a default one, because a
/// default is a scale nobody chose.
enum ActivityStateClient {
    /// The route the host's activity state lives on.
    static let path = "/clutch/v1/activity"

    /// Seconds between the Unix epoch and Apple's default Date reference.
    ///
    /// The host writes its timestamps on that scale (see
    /// APPLE_REFERENCE_DATE_OFFSET_SECONDS in src/web/activityPushRelay.ts),
    /// and the phone reads them on it.
    static let appleReferenceDateOffsetSeconds: Double = 978_307_200

    /// Reads the host's activity state.
    ///
    /// The chat token is the credential, the same one the session calls
    /// use, and it never leaves the device.
    static func state(
        host: ClutchHost,
        timeout: TimeInterval = 10
    ) async throws -> ClutchActivityAttributes.ContentState {
        guard let token = host.chatToken, !token.isEmpty else { throw ChatClientError.missingToken }
        var components = URLComponents()
        components.scheme = host.origin.scheme
        components.host = host.origin.host
        components.port = host.chatPort
        components.path = path
        guard let url = components.url else { throw ChatClientError.badHost }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatClientError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try decode(data)
    }

    /// Why the last request failed, without saying what it touched.
    ///
    /// A transport error carries the address it tried, so only the kind of
    /// failure is named:  a status, a missing credential, a body the host
    /// changed or a transport that did not answer.
    static func failureReason(_ error: Error) -> String {
        if error is DecodingError { return "shape" }
        switch error {
        case ChatClientError.http(let status):
            return "status=\(status)"
        case ChatClientError.missingToken:
            return "no credential"
        case ChatClientError.badHost:
            return "no address"
        default:
            return "transport"
        }
    }

    /// The body the host sends, read.
    ///
    /// The timestamp is seconds since 2001-01-01, the scale the host
    /// writes its pushed content-state on, so a number read on any other
    /// scale would be a moment that never happened.
    static func decode(_ data: Data) throws -> ClutchActivityAttributes.ContentState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let seconds = try decoder.singleValueContainer().decode(Double.self)
            return Date(timeIntervalSince1970: seconds + appleReferenceDateOffsetSeconds)
        }
        return try decoder.decode(ClutchActivityAttributes.ContentState.self, from: data)
    }
}
#endif
