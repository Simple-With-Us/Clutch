import Foundation

/// Checks the same authenticated native endpoint the app uses for threads.
public enum HostProbe {
    public static func probe(_ host: ClutchHost, timeout: TimeInterval = 5) async -> HostStatus {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return await probe(host, timeout: timeout, session: session)
    }

    static func probe(_ host: ClutchHost, timeout: TimeInterval, session: URLSession) async -> HostStatus {
        switch await HostGate.check(host: host, timeout: timeout, session: session) {
        case .ready: return .online
        case .needsPairing: return .needsPairing
        case .unreachable, .timedOut: return .offline
        }
    }
}
