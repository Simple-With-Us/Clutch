import Foundation
import Observation
import WebKit

/// The paired clutch web hosts and which one is showing.
///
/// The hosts are persisted in `UserDefaults`; the tokens are not.  A token can
/// drive a coding session, and the preferences file is plain text that rides
/// the device backup, so the tokens live in the keychain (`KeychainStore`)
/// and only the host records sit in the preferences.
///
/// The launch token is kept for the life of the pairing, not dropped:  the dsh
/// host client exchanges it for a signed cookie on every connect, and that
/// cookie does not survive an app restart.
///
/// The hosts live in one catalog (`HostCatalog`) that every store reads, so a
/// pairing made in one window shows up in all of them.  The host a window
/// shows is the window's own choice:  the app keeps one active host, and a
/// thread window keeps its own so that a switch there stays in that window.
@MainActor
@Observable
public final class HostStore {
    public static let shared = HostStore()

    /// The hosts, in the order they were paired.
    ///
    /// The list belongs to the catalog, so every window reads the same hosts
    /// and sees a change made in one of them as soon as it is made.
    public var hosts: [ClutchHost] { catalog.hosts }

    /// The host this window shows.
    ///
    /// The app keeps one active host in the preferences;  a thread window
    /// keeps its own, so that a switch there stays in that window.
    public private(set) var activeHostID: UUID?

    /// The one list of hosts every window shares.
    @ObservationIgnored private let catalog: HostCatalog
    /// The preferences the app keeps its hosts in.
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var statusRequest = 0
    /// Whether this store writes the active host to the preferences.
    ///
    /// The preferences hold one active host for the whole app.  A thread window
    /// builds a store of its own so that picking a host there stays in that window;
    /// if that store also wrote the active host, it would overwrite the choice the
    /// main window made (and the host a new window starts on).
    @ObservationIgnored private let persistsActiveHost: Bool

    /// Creates a host store over the preferences it was given.
    ///
    /// A store that was not given preferences takes the same ones the shared
    /// store takes, so a view that builds its own store honours the suite a
    /// UI test asked for.  A store that was built over the owner's own
    /// defaults while a test asked for an isolated suite would reset and
    /// re-pair the owner's hosts, which is exactly what the suite is there
    /// to prevent.
    public init(defaults: UserDefaults? = nil, persistsActiveHost: Bool = true) {
        let resolved = defaults ?? Self.resolveDefaults()
        self.defaults = resolved
        self.persistsActiveHost = persistsActiveHost
        #if DEBUG
        // A UI test starts from first run.  The reset happens here rather
        // than in the app's initializer, so it always runs before the
        // hosts are loaded and no stale host can survive it.
        Self.resetForFirstRun(defaults: resolved)
        #endif
        let catalog = HostCatalog.forPreferences(resolved)
        self.catalog = catalog
        if let adopted = catalog.takeAdoptedHost() {
            // The load paired a host:  a first run on the Mac adopts the
            // sidecar that runs on this machine, and a UI test pairs its
            // stub.  The window starts on it, and the app remembers it.
            activeHostID = adopted.id
            persistActiveHost()
        } else if let persisted = Self.persistedActiveHost(in: resolved, hosts: catalog.hosts) {
            activeHostID = persisted
        } else {
            activeHostID = catalog.hosts.first?.id
        }
    }

    public var activeHost: ClutchHost? {
        guard let id = activeHostID else { return hosts.first }
        return hosts.first(where: { $0.id == id }) ?? hosts.first
    }

    // MARK: - Mutations

    /// Adds a host from a pairing link, or refreshes the token of an already
    /// paired host on the same origin, and makes it the active host.
    @discardableResult
    public func pair(_ payload: PairingPayload) -> ClutchHost {
        let host = catalog.pair(payload)
        activeHostID = host.id
        persistActiveHost()
        return host
    }

    public func activate(_ host: ClutchHost) {
        guard catalog.hosts.contains(where: { $0.id == host.id }) else { return }
        activeHostID = host.id
        persistActiveHost()
    }

    public func rename(_ host: ClutchHost, to name: String) {
        catalog.rename(host, to: name)
    }

    /// Forgets a host and signs this device out of it (drops its cookies).
    public func remove(_ host: ClutchHost) {
        let wasActive = activeHostID == host.id
        catalog.remove(host)
        guard wasActive else { return }
        activeHostID = catalog.hosts.first?.id
        persistActiveHost()
    }

    public func setStatus(_ status: HostStatus, for hostID: UUID) {
        guard let host = catalog.hosts.first(where: { $0.id == hostID }) else { return }
        catalog.applyProbeResults([(host, status, Date())])
    }

    /// Probes every host at once and persists the answers together.
    ///
    /// The probes used to run one after another, each re-encoding the whole
    /// archive (and touching the keychain) on its way through, so a
    /// many-host setup paid serial network latency plus a save per host on
    /// every foreground.  Now the wait is the slowest single probe and the
    /// archive is written once.
    public func refreshStatuses() async {
        await refreshStatuses(using: { await HostProbe.probe($0) })
    }

    func refreshStatuses(using probe: @escaping @Sendable (ClutchHost) async -> HostStatus) async {
        let current = catalog.hosts
        guard !current.isEmpty else { return }
        statusRequest += 1
        let request = statusRequest
        let answers = await withTaskGroup(of: (ClutchHost, HostStatus, Date).self) { group in
            for host in current {
                group.addTask {
                    let status = await probe(host)
                    return (host, status, Date())
                }
            }
            var collected: [(ClutchHost, HostStatus, Date)] = []
            for await answer in group { collected.append(answer) }
            return collected
        }
        guard !Task.isCancelled, statusRequest == request else { return }
        catalog.applyProbeResults(answers)
    }

    /// Writes the host this window shows to the preferences.
    ///
    /// A thread window keeps its choice to itself:  the preferences hold one
    /// active host for the whole app, and a window that switched hosts must
    /// not take that choice away from the main window.
    private func persistActiveHost() {
        guard persistsActiveHost else { return }
        defaults.set(activeHostID?.uuidString, forKey: Self.activeKey)
    }

    /// The host the preferences name, when it is still paired.
    private static func persistedActiveHost(in defaults: UserDefaults, hosts: [ClutchHost]) -> UUID? {
        guard let raw = defaults.string(forKey: activeKey), let id = UUID(uuidString: raw) else { return nil }
        return hosts.contains(where: { $0.id == id }) ? id : nil
    }

    /// The preferences the app keeps its hosts in.
    ///
    /// A UI test names a suite of its own, so a test run never unpairs the
    /// hosts the owner has on this machine.  Everything else uses the app's
    /// own suite.
    ///
    /// The lookup is not on the main actor:  the window's own preferences
    /// are asked for from a plain value that can be built before the app has
    /// a window, and there is no main actor to wait for there.
    nonisolated static func resolveDefaults() -> UserDefaults {
        #if DEBUG
        if let suite = DebugLaunch.defaultsSuite, !suite.isEmpty {
            // A suite that cannot be created must not fall back to the
            // owner's own defaults:  the reset in the initializer would then
            // clear the hosts the owner has on this machine, which is the
            // harm the suite exists to prevent.  A suite name that cannot be
            // created is a defect in the run, and the process stops here
            // rather than touching state that belongs to somebody else.
            guard let isolated = UserDefaults(suiteName: suite) else {
                fatalError("the UI test defaults suite \(suite) could not be created")
            }
            return isolated
        }
        #endif
        return .standard
    }

    static let storageKey = "codes.clutch.hosts.v3"
    static let activeKey = "codes.clutch.activeHost.v3"

    /// The preferences that have already been cleared in this process.
    ///
    /// A UI test starts from first run, and the reset happens once for
    /// each set of preferences:  a second store over the same suite must
    /// not clear the hosts that were paired after the first one was
    /// built, and a store over a different suite must still get its own
    /// first run.
    private static var clearedPreferences: Set<String> = []

    /// What a set of preferences is called, for the reset that happens once
    /// and for the catalog that keeps the hosts.
    ///
    /// The key is the suite's name and not the identity of the object,
    /// because two calls to `UserDefaults(suiteName:)` make two objects
    /// over one suite, and both of them belong to the same first run.
    static func preferencesKey(for defaults: UserDefaults) -> String {
        if defaults === UserDefaults.standard { return "standard" }
        if let suite = DebugLaunch.defaultsSuite, !suite.isEmpty { return suite }
        return "preferences-\(ObjectIdentifier(defaults).hashValue)"
    }

    #if DEBUG
    /// UI tests start from first run.  Must run before `shared` is created.
    /// Clears the hosts of a set of preferences once, when a run asked for
    /// a first-run start.
    ///
    /// The reset happens once for each set of preferences:  the Mac app
    /// builds more than one store, and a second store over the same suite
    /// would clear the hosts the first one paired, while a store over a
    /// different suite still has to get its own first run.
    ///
    /// It is a function of its own so the behaviour can be tested without
    /// a launch argument.
    static func resetForFirstRun(
        defaults: UserDefaults,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        guard arguments.contains("-ClutchResetHosts") else { return }
        guard clearedPreferences.insert(preferencesKey(for: defaults)).inserted else { return }
        resetPersistedHosts(defaults: defaults)
    }

    static func resetPersistedHosts(defaults: UserDefaults = .standard) {
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([ClutchHost].self, from: data) {
            for host in decoded {
                KeychainStore.delete(chatAccount(for: host.id))
                KeychainStore.delete(launchAccount(for: host.id))
            }
        }
        defaults.removeObject(forKey: storageKey)
        defaults.removeObject(forKey: activeKey)
        // The list in memory goes with the preferences it was kept in, so
        // the next store reads the empty preferences instead of the hosts
        // the reset just cleared.
        HostCatalog.forget(defaults)
    }
    #endif

    /// The keychain account a host's chat token sits under.
    static func chatAccount(for id: UUID) -> String { "host.\(id.uuidString).chat" }

    /// The keychain account a host's launch token sits under.
    static func launchAccount(for id: UUID) -> String { "host.\(id.uuidString).launch" }
}

/// The one list of hosts every window shares.
///
/// The catalog is the only writer of the preferences:  the hosts live here,
/// and every store reads them from here, so a pairing made in one window
/// shows up in all of them without anybody reloading anything.
///
/// A store built over the same preferences reads the same catalog.  A store
/// built over another set of preferences (a test's own suite) keeps its own.
@MainActor
@Observable
final class HostCatalog {
    /// The hosts, in the order they were paired.
    private(set) var hosts: [ClutchHost] = []

    /// The preferences the list is kept in.
    @ObservationIgnored private let defaults: UserDefaults

    /// The host the load paired, when it paired one.
    ///
    /// A first run on the Mac adopts the sidecar that runs on this machine,
    /// and a UI test pairs the app with its stub.  The window that opened
    /// the catalog takes it;  the windows that open later start on the host
    /// the preferences name.
    private var adoptedHost: ClutchHost?

    /// The catalogs that are alive, keyed by the preferences they keep.
    private static var catalogs: [String: HostCatalog] = [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The catalog for a set of preferences.
    static func forPreferences(_ defaults: UserDefaults) -> HostCatalog {
        let key = HostStore.preferencesKey(for: defaults)
        if let existing = catalogs[key] { return existing }
        let catalog = HostCatalog(defaults: defaults)
        catalogs[key] = catalog
        catalog.load()
        return catalog
    }

    /// Drops the catalog of a set of preferences.
    ///
    /// The first-run reset clears the preferences, so the list in memory has
    /// to go with them.
    static func forget(_ defaults: UserDefaults) {
        catalogs.removeValue(forKey: HostStore.preferencesKey(for: defaults))
    }

    /// The host the load paired, once.
    ///
    /// The window that opened the catalog takes it;  the windows that open
    /// later start on the host the preferences name.
    func takeAdoptedHost() -> ClutchHost? {
        defer { adoptedHost = nil }
        return adoptedHost
    }

    // MARK: - Mutations

    /// Adds a host from a pairing link, or refreshes the token of an already
    /// paired host on the same origin.
    @discardableResult
    func pair(_ payload: PairingPayload) -> ClutchHost {
        if let index = hosts.firstIndex(where: { $0.isSameOrigin(payload.origin) }) {
            let previous = hosts[index]
            if let launchToken = payload.launchToken { hosts[index].pendingLaunchToken = launchToken }
            if let chat = payload.chatToken { hosts[index].chatToken = chat }
            if let port = payload.chatPort { hosts[index].chatPort = port }
            if let kind = payload.kind { hosts[index].kind = kind }
            let resetsCheck = !Self.matchesProbeTarget(hosts[index], previous)
            if resetsCheck {
                hosts[index].status = .unknown
                hosts[index].lastChecked = nil
            }
            if !Self.matchesReachabilityTarget(hosts[index], previous) {
                hosts[index].lastConfirmedOnlineAt = nil
            }
            save(resettingCheckFor: resetsCheck ? hosts[index].id : nil)
            return hosts[index]
        }
        let host = ClutchHost(pairing: payload)
        hosts.append(host)
        save()
        return host
    }

    func rename(_ host: ClutchHost, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        hosts[index].name = trimmed
        save()
    }

    /// Forgets a host and signs this device out of it (drops its cookies).
    func remove(_ host: ClutchHost) {
        hosts.removeAll(where: { $0.id == host.id })
        // The credentials go with the host: a forgotten host must not leave a
        // token behind in the keychain.
        KeychainStore.delete(HostStore.chatAccount(for: host.id))
        KeychainStore.delete(HostStore.launchAccount(for: host.id))
        save()
        clearWebsiteData(for: host)
    }

    /// Writes the answers a probe brought back into the list.
    ///
    /// Another window can re-pair or remove a host while a probe is running.
    /// A probe only updates reachability fields on the latest saved pairing.
    func applyProbeResults(_ answers: [(ClutchHost, HostStatus, Date)]) {
        guard var stored = archivedHosts() else { return }
        var changed = false
        for (probed, status, checkedAt) in answers {
            guard let index = hosts.firstIndex(where: { $0.id == probed.id }),
                  Self.matchesProbeTarget(hosts[index], probed),
                  let savedIndex = stored.firstIndex(where: {
                      $0.id == probed.id && Self.matchesReachabilityTarget($0, probed)
                  }) else { continue }

            let previous = stored[savedIndex]
            let confirmed = status == .online && checkedAt > (previous.lastConfirmedOnlineAt ?? .distantPast)
            if confirmed {
                stored[savedIndex].lastConfirmedOnlineAt = checkedAt
                changed = true
            }
            if checkedAt > (previous.lastChecked ?? .distantPast) {
                stored[savedIndex].status = status
                stored[savedIndex].lastChecked = checkedAt
                changed = true
            }
            hosts[index].status = stored[savedIndex].status
            hosts[index].lastChecked = stored[savedIndex].lastChecked
            hosts[index].lastConfirmedOnlineAt = stored[savedIndex].lastConfirmedOnlineAt
        }
        if changed { archive(stored) }
    }

    static func matchesProbeTarget(_ current: ClutchHost, _ probed: ClutchHost) -> Bool {
        current.pairingKey == probed.pairingKey && current.origin == probed.origin
            && current.chatPort == probed.chatPort && current.kind == probed.kind
    }

    static func matchesReachabilityTarget(_ current: ClutchHost, _ previous: ClutchHost) -> Bool {
        current.origin == previous.origin && current.kind == previous.kind
            && (!current.isMiniMaxCodeOnly || current.chatPort == previous.chatPort)
    }

    // MARK: - Persistence

    private func load() {
        hosts = archivedHosts() ?? []
        attachCredentials()
        #if os(macOS)
        // A UI test pairs the app with its stub from a launch argument, and
        // a test must not adopt the machine's own launch URL or the
        // machine's own token, so both are left alone when the run named a
        // link of its own.
        if pairForUITest() {
            return
        }
        adoptLocalLaunchURL()
        backfillLocalChatToken()
        #endif
    }

    #if os(macOS)
    /// Pairs the app with the link a UI test named, and reports whether it
    /// did.
    @discardableResult
    private func pairForUITest() -> Bool {
        guard let raw = DebugLaunch.pairingLink,
              case .success(var payload) = PairingLink.parse(raw) else { return false }
        if payload.chatToken == nil { payload.chatToken = localChatToken() }
        adoptedHost = pair(payload)
        return true
    }
    #endif

    #if os(macOS)
    private func localClutchHome() -> String {
        if let override = ProcessInfo.processInfo.environment["CLUTCH_HOME"], !override.isEmpty {
            return override
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".clutch").path
    }

    /// The sidecar's chat-bridge Bearer token (`$CLUTCH_HOME/chat-token`,
    /// owner-only). The Dock shell already read this file for its remote
    /// mode, so this is established behavior, not a new privilege.
    private func localChatToken() -> String? {
        let path = (localClutchHome() as NSString).appendingPathComponent("chat-token")
        guard let raw = try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8) else { return nil }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// On the Mac the server runs on this machine: adopt its launch-URL file
    /// (`~/.clutch/web-launch-url`, rewritten on every web start) as the
    /// initial pairing, so first run connects with no paste step — the same
    /// zero-config behavior the Dock shell had. Only fills an empty store;
    /// never touches an existing pairing.
    private func adoptLocalLaunchURL() {
        let path = (localClutchHome() as NSString).appendingPathComponent("web-launch-url")
        guard hosts.isEmpty else { return }
        guard let raw = try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8),
              case .success(var payload) = PairingLink.parse(raw) else { return }
        if payload.chatToken == nil { payload.chatToken = localChatToken() }
        adoptedHost = pair(payload)
    }

    /// Installs paired before the token file was read: attach it to loopback
    /// hosts that still lack one. Never touches remote (Tailscale) hosts.
    private func backfillLocalChatToken() {
        guard let token = localChatToken() else { return }
        var changed = false
        for index in hosts.indices where hosts[index].chatToken?.isEmpty ?? true {
            guard hosts[index].isLocal else { continue }
            hosts[index].chatToken = token
            changed = true
        }
        if changed { save() }
    }
    #endif

    private func archivedHosts() -> [ClutchHost]? {
        defaults.data(forKey: HostStore.storageKey)
            .flatMap { try? JSONDecoder().decode([ClutchHost].self, from: $0) }
    }

    private func archive(_ hosts: [ClutchHost]) {
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: HostStore.storageKey)
        }
    }

    private func save(resettingCheckFor hostID: UUID? = nil) {
        let previous = archivedHosts() ?? []
        for index in hosts.indices {
            let host = hosts[index]
            guard let saved = previous.first(where: {
                $0.id == host.id && Self.matchesReachabilityTarget(host, $0)
            }) else { continue }

            if let latest = saved.lastConfirmedOnlineAt, latest > (host.lastConfirmedOnlineAt ?? .distantPast) {
                hosts[index].lastConfirmedOnlineAt = latest
            }
            // A rename or active-host change from another window must keep
            // the newer reachability result. Re-pairing can reset the check.
            if host.id != hostID, let latest = saved.lastChecked, latest > (host.lastChecked ?? .distantPast) {
                hosts[index].status = saved.status
                hosts[index].lastChecked = latest
            }
        }
        // The archive carries the hosts without their tokens, and the tokens
        // go to the keychain instead.
        var stored = hosts
        for index in stored.indices {
            let chat = stored[index].chatToken
            let launch = stored[index].pendingLaunchToken
            stored[index].chatToken = nil
            stored[index].pendingLaunchToken = nil
            if let chat, KeychainStore.read(HostStore.chatAccount(for: stored[index].id)) != chat {
                // A keychain that will not take the token does not get to
                // lose it: the archive keeps a copy.
                if !KeychainStore.write(chat, account: HostStore.chatAccount(for: stored[index].id)) {
                    stored[index].chatToken = chat
                }
            }
            if let launch, KeychainStore.read(HostStore.launchAccount(for: stored[index].id)) != launch {
                if !KeychainStore.write(launch, account: HostStore.launchAccount(for: stored[index].id)) {
                    stored[index].pendingLaunchToken = launch
                }
            }
        }
        archive(stored)
    }

    /// Puts the credentials back on the hosts.
    ///
    /// An archive written before the tokens moved to the keychain still
    /// carries them, and they move across on the first load; a host that has
    /// no token in the archive takes the one the keychain holds.
    private func attachCredentials() {
        var moved = false
        for index in hosts.indices {
            if let chat = hosts[index].chatToken {
                KeychainStore.write(chat, account: HostStore.chatAccount(for: hosts[index].id))
                moved = true
            } else if let chat = KeychainStore.read(HostStore.chatAccount(for: hosts[index].id)) {
                hosts[index].chatToken = chat
            }
            if let launch = hosts[index].pendingLaunchToken {
                KeychainStore.write(launch, account: HostStore.launchAccount(for: hosts[index].id))
                moved = true
            } else if let launch = KeychainStore.read(HostStore.launchAccount(for: hosts[index].id)) {
                hosts[index].pendingLaunchToken = launch
            }
        }
        // The archive is rewritten without the tokens it carried.
        if moved { save() }
    }

    private func clearWebsiteData(for host: ClutchHost) {
        guard let hostname = host.origin.host?.lowercased() else { return }
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { records in
            let matching = records.filter { $0.displayName.lowercased() == hostname || hostname.hasSuffix(".\($0.displayName.lowercased())") }
            guard !matching.isEmpty else { return }
            store.removeData(ofTypes: types, for: matching) {}
        }
    }
}

