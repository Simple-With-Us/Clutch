import Foundation
import Observation

/// Identifies an independent Mac workspace window and its optional starting thread.
public struct MacThreadWindowRequest: Codable, Hashable, Sendable {
    public var windowID: UUID
    public var hostID: UUID
    public var engineID: String
    public var sessionID: String?
    public var cwd: String?
    public var title: String?

    public init(windowID: UUID = UUID(), hostID: UUID, engineID: String, sessionID: String? = nil, cwd: String? = nil, title: String? = nil) {
        self.windowID = windowID
        self.hostID = hostID
        self.engineID = engineID
        self.sessionID = sessionID
        self.cwd = cwd
        self.title = title
    }
}

enum MacThreadPreviewWorkspace {
    static func cwd(
        previewCwd: String?,
        previewSessionID: String,
        targetSessionID: String?,
        targetCwd: String?
    ) -> String? {
        if let previewCwd, !previewCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return previewCwd
        }
        guard targetSessionID == previewSessionID,
              let targetCwd,
              !targetCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return targetCwd
    }
}

public enum MacThreadFolderScope {
    public static let pageSize = 100
    public static let maximumThreads = 1000

    public static func folderOptions(from folders: Set<String>) -> [String] {
        var options = Set<String>()
        for path in folders {
            var current = URL(fileURLWithPath: path).standardizedFileURL.path
            while !current.isEmpty && current != "/" {
                options.insert(current)
                let parent = (current as NSString).deletingLastPathComponent
                guard parent != current else { break }
                current = parent
            }
        }
        return options.sorted()
    }

    public static func nextLimit(after current: Int) -> Int? {
        guard current < maximumThreads else { return nil }
        return min(maximumThreads, max(pageSize, current) + pageSize)
    }
}

/// Process-local guard against resuming one remote session in two windows.
@MainActor
@Observable
public final class MacRunningSessionRegistry {
    public static let shared = MacRunningSessionRegistry()

    private var ownersBySession: [String: UUID] = [:]

    public init() {}

    public func isRunning(hostID: UUID, engineID: String, sessionID: String) -> Bool {
        ownersBySession[key(hostID: hostID, engineID: engineID, sessionID: sessionID)] != nil
    }

    public func claim(hostID: UUID, engineID: String, sessionID: String, owner: UUID) -> Bool {
        let key = key(hostID: hostID, engineID: engineID, sessionID: sessionID)
        guard ownersBySession[key] == nil || ownersBySession[key] == owner else { return false }
        ownersBySession[key] = owner
        return true
    }

    public func release(owner: UUID) {
        ownersBySession = ownersBySession.filter { $0.value != owner }
    }

    private func key(hostID: UUID, engineID: String, sessionID: String) -> String {
        "\(hostID.uuidString)|\(engineID)|\(sessionID)"
    }
}

// The Mac surface's live view of the host it is talking to.
//
// The Mac rail and the host's header used to be a snapshot taken when the
// window opened:  a thread that started or finished elsewhere never
// appeared in the rail, and a host that had gone away still looked
// reachable.  The surface asks the host again, and holds the answer it gets.
public enum MacHostHealth: Equatable, Sendable {
    /// The surface has not heard from the host yet.
    case unknown
    /// The host answered and is serving this device.
    case reachable
    /// The native service requires a current pairing for this device.
    case needsPairing
    /// The host answered, but it is not serving this device.
    case notServing
    /// The host did not answer.
    case unreachable

    /// The status the host picker draws for this health.
    ///
    /// An unknown health reads as the picker's own unknown, which is drawn
    /// in the tertiary grey:  the surface has not heard from the host, so it
    /// says so rather than drawing a colour it has not earned.
    public var pickerStatus: HostStatus {
        switch self {
        case .unknown: return .unknown
        case .reachable: return .online
        case .needsPairing: return .needsPairing
        case .notServing: return .notClutch
        case .unreachable: return .offline
        }
    }
}

/// What a probe of the host's chat bridge answered.
public enum MacHostProbe: Equatable, Sendable {
    /// The bridge answered and is serving this device.
    case serving
    /// The bridge refused or has no pairing token for this device.
    case needsPairing
    /// The bridge answered, but it is not serving this device.
    case notServing
    /// Nothing answered.
    case silent
    /// The surface had no token for the host, so it never asked.
    case notAsked
}

extension MacHostHealth {
    /// The health a probe answered.
    ///
    /// A surface with no token for the host never asked, so it knows nothing
    /// about it:  the host reads as grey rather than as one that has gone
    /// away.
    public init(probe: MacHostProbe) {
        switch probe {
        case .serving: self = .reachable
        case .needsPairing: self = .needsPairing
        case .notServing: self = .notServing
        case .silent: self = .unreachable
        case .notAsked: self = .unknown
        }
    }
}

/// What the Mac surface knows about the host, and when it looks again.
///
/// The health is asked on a timer, so a host that came back or went away is
/// noticed without the owner doing anything, and a host that failed is asked
/// again sooner, because a sidecar that is restarting answers in seconds
/// rather than minutes.
public struct MacHostWatch: Equatable, Sendable {
    /// How long the surface waits between probes of a host that answered.
    public static let healthyInterval: TimeInterval = 30
    /// How long the surface waits between probes of a host that has not
    /// answered.
    public static let failingInterval: TimeInterval = 5
    /// The shortest gap between two reads of the host's current state.
    ///
    /// The app comes forward often enough that the reads are gated:  two
    /// reads inside this window are one read, because the host has not had
    /// time to change in between.
    public static let refreshInterval: TimeInterval = 2

    /// The host this watch describes.
    public private(set) var hostID: UUID?
    /// The health that host last reported.
    public private(set) var health: MacHostHealth
    /// When the host last answered a probe.
    public private(set) var lastProbe: Date?
    /// When the host's current state was last read.
    public private(set) var lastRefresh: Date?

    public init(
        hostID: UUID? = nil,
        health: MacHostHealth = .unknown,
        lastProbe: Date? = nil,
        lastRefresh: Date? = nil
    ) {
        self.hostID = hostID
        self.health = health
        self.lastProbe = lastProbe
        self.lastRefresh = lastRefresh
    }

    /// The watch with the answer of a probe recorded.
    public func recording(_ health: MacHostHealth, for hostID: UUID, at date: Date) -> MacHostWatch {
        MacHostWatch(hostID: hostID, health: health, lastProbe: date, lastRefresh: lastRefresh)
    }

    /// The watch with a read of the host's current state recorded.
    public func recordingRefresh(at date: Date) -> MacHostWatch {
        MacHostWatch(hostID: hostID, health: health, lastProbe: lastProbe, lastRefresh: date)
    }

    /// Whether the watch describes this host.
    ///
    /// A watch that describes another host says nothing about this one, so
    /// the answer is unknown until this host answers for itself.
    public func describes(_ hostID: UUID) -> Bool {
        self.hostID == hostID
    }

    /// The health of a host, as this watch knows it.
    public func health(of hostID: UUID) -> MacHostHealth {
        describes(hostID) ? health : .unknown
    }

    /// How long the surface waits between probes, given the health it holds.
    ///
    /// A host that has not answered is asked again soon:  the surface knows
    /// nothing about it, and a sidecar that is restarting answers in seconds
    /// rather than minutes.
    public var probeInterval: TimeInterval {
        switch health {
        case .reachable: return Self.healthyInterval
        case .unknown, .needsPairing, .notServing, .unreachable: return Self.failingInterval
        }
    }

    /// How long to wait before the host is asked again.
    public func nextProbeDelay(from now: Date) -> TimeInterval {
        guard let lastProbe else { return probeInterval }
        return max(0, probeInterval - now.timeIntervalSince(lastProbe))
    }

    /// Whether the host's current state may be read again.
    ///
    /// The rail is a snapshot of the host's threads, and it goes stale as
    /// soon as a thread starts or finishes elsewhere, so it is read again
    /// when the app comes forward.
    public func mayRefresh(at date: Date) -> Bool {
        guard let lastRefresh else { return true }
        return date.timeIntervalSince(lastRefresh) >= Self.refreshInterval
    }
}
