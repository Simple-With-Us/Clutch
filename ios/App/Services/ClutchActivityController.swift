#if canImport(ActivityKit) && !os(macOS)
import ActivityKit
import Foundation
import Observation
import WidgetKit

/// Publishes what the engines are doing to the surfaces that show it
/// without being opened:  the Live Activity on the lock screen and in the
/// island, and the count on the Lock Screen accessory.
///
/// The controller watches the same activity store the home list reads, so
/// the two never disagree:  the list says two threads want an approval and
/// the island says the same two.
///
/// What it publishes is counts and thread titles.  A tool name, a command,
/// a path and a diff never reach it, because these are surfaces that show
/// without being opened and the owner's eyes are not on them.
///
/// The Live Activity is updated from the app while the app is running.
/// A phone that has put the app in the background stops updating it, and
/// that is what the host push relay is for:  it is the last piece of the
/// programme, not the first, and the activity is worth having without it.
/// Whether the host's answer may still be shown.
///
/// A failed request leaves the answer as it was, so the answer has to age
/// out on its own:  an answer that is older than it may be no longer says
/// what the host is doing, and the phone's own view is shown instead.
enum ClutchActivityHostAnswer {
    /// How long an answer stays usable.
    static let maxAge: TimeInterval = 30

    /// Whether the answer received at that moment may be shown now.
    ///
    /// The age of the answer is what decides:  an answer from before a
    /// failed request is the one that has to go.
    static func isUsable(receivedAt: Date?, now: Date) -> Bool {
        guard let receivedAt else { return false }
        let age = now.timeIntervalSince(receivedAt)
        return age >= 0 && age < maxAge
    }

    /// Whether an answer for one host may be shown while another is picked.
    ///
    /// The answer belongs to the host it came from, so an answer for a
    /// host the owner has left is dropped rather than published for the
    /// host that is picked now.
    static func matches(activeHostID: UUID?, answeredHostID: UUID) -> Bool {
        guard let activeHostID else { return false }
        return activeHostID == answeredHostID
    }
}

/// When the phone asks the host.
///
/// The poll carries the host's truth to a running app:  a turn that starts
/// on the Mac changes nothing on this phone, so the phone has to ask.  A
/// phone that is not in the foreground does not poll:  the relay is the
/// path that reaches a phone that is not running.
enum ClutchActivityPoll {
    /// The interval between two polls while the app is in the foreground.
    ///
    /// A foreground poll is a courtesy to the host, not a live feed:  the
    /// island is refreshed a few times a minute, the request guard holds
    /// the requests apart whatever else moved, and the answer ages out on
    /// its own.
    static let interval: TimeInterval = 15

    /// Whether a poll is due.
    ///
    /// A phone in the background never polls, and a poll that is not due
    /// yet is not one.
    static func isDue(isForeground: Bool, lastPollAt: Date?, now: Date, interval: TimeInterval) -> Bool {
        guard isForeground else { return false }
        guard let lastPollAt else { return true }
        return now.timeIntervalSince(lastPollAt) >= interval
    }
}

@MainActor
public final class ClutchActivityController {
    public static let shared = ClutchActivityController()

    /// The activity this device is showing, when there is one.
    private var activity: Activity<ClutchActivityAttributes>?
    /// The state the activity is carrying, so an unchanged state is not
    /// published again.
    private var publishedState: ClutchActivityAttributes.ContentState?
    /// Whether a request is already in flight.
    ///
    /// The request is asynchronous, and two refreshes that arrive together
    /// would otherwise both find no activity and ask for two.
    private var isRequesting = false
    /// Whether the watch is already running.
    private var isWatching = false
    /// The host's own answer about the work, when it has answered.
    ///
    /// The phone's local store knows only about the turns this device
    /// observed, so a turn that started on the Mac — or in another app —
    /// was invisible to the island.  The host knows, and its answer is
    /// what the island shows while the app runs.
    private var hostState: ClutchActivityAttributes.ContentState?
    /// The host the answer came from.
    ///
    /// The store holds every host this device talks to, and another
    /// host's work is not this host's business, so an answer from one host
    /// is not shown while another one is picked.
    private var hostStateHostID: UUID?
    /// Whether a request for the host's answer is in flight.
    private var isFetchingHostState = false
    /// When the last request for the host's answer went out.
    private var lastHostFetchAt: Date?
    /// When the host's answer arrived.
    ///
    /// The answer ages:  a request that fails leaves it as it was, and an
    /// answer that is older than it may be no longer says what the host is
    /// doing.
    private var hostStateReceivedAt: Date?
    /// Whether the app is in the foreground.
    ///
    /// A phone that is not running is the relay's job, so the poll stops
    /// when the app goes to the background.
    private var isForeground = false
    /// When the last poll ran.
    private var lastPollAt: Date?
    /// Whether a handoff request is already in flight.
    private var isFetchingHandoff = false
    /// When the last request for a waiting handoff went out.
    private var lastHandoffFetchAt: Date?
    /// The task that polls the host while the app is in the foreground.
    private var pollTask: Task<Void, Never>?
    /// The task that watches the activity's push tokens.
    private var pushTokenTask: Task<Void, Never>?
    /// The session this app run calls itself.
    ///
    /// The host keeps the registration under it, so a later launch can tell
    /// its own registration from one an earlier launch left behind.
    private let sessionId = UUID().uuidString

    /// The shortest interval between two requests for the host's answer.
    ///
    /// A turn reports itself many times a second, and every report would
    /// otherwise be a request:  the island does not need a fresh answer
    /// that often, and the host should not be asked at the rate a turn
    /// talks.
    private static let hostFetchInterval: TimeInterval = 2
    /// The shortest interval between two requests for a waiting handoff.
    ///
    /// A handoff is rare, and this phone is the one device that has to
    /// hear about it, so the host is not asked more often than this.
    private static let handoffFetchInterval: TimeInterval = 5


    /// The keychain account one activity's push token sits under.
    ///
    /// ActivityKit hands out a token per activity, so the entry is keyed by
    /// the activity id and taken away when that activity ends:  a stale
    /// token re-registered under a new activity id would fail every push.
    static func pushTokenAccount(for activityId: String) -> String {
        "activity.pushToken.\(activityId)"
    }

    /// Which APNs the pushes belong to.
    ///
    /// A debug build talks to Apple's sandbox and a shipped build to the
    /// real one, and a token for one is refused by the other.
    static var pushEnvironment: String {
        #if DEBUG
        return "Sandbox"
        #else
        return "Production"
        #endif
    }

    public init() {}

    /// Starts publishing.
    ///
    /// An activity from an earlier run is adopted rather than duplicated:
    /// the system keeps a live activity across app launches, and a second
    /// one would put two islands on the same lock screen.
    public func start() {
        guard !isWatching else { return }
        isWatching = true
        if activity == nil {
            activity = Activity<ClutchActivityAttributes>.activities.first
            if let activity {
                publishedState = activity.content.state
                watch(activity)
                watchPushToken(activity)
                // The host keeps a registration until the phone takes it
                // away, so this activity's last token is offered again on
                // every launch.
                if let token = KeychainStore.read(Self.pushTokenAccount(for: activity.id)) {
                    register(token, for: activity.id)
                }
            }
        }
        watch()
        refresh()
    }

    /// Publishes what the engines are doing right now.
    ///
    /// The call is cheap and does nothing when the state has not changed:
    /// the activity is updated with the state it already carries, and the
    /// widget is only asked to reload when the counts moved.
    public func refresh() {
        // An answer from another host is not this host's business.
        if hostStateHostID != HostStore.shared.activeHost?.id { hostState = nil }
        let state = shownState()
        write(ClutchApprovalSnapshot(waitingCount: state.waitingCount, runningCount: state.runningCount))
        publish(state)
        fetchHostState()
        fetchPendingHandoff()
    }

    /// The state the island shows, and the counts the Lock Screen
    /// accessory shows with it.
    ///
    /// The host's answer wins when there is a usable one:  the phone's own
    /// store knows only about the turns this device observed, so a turn
    /// that started on the Mac is in the host's answer and not in the
    /// store.  Without a usable answer the store's own view is shown, so a
    /// host that cannot be reached never takes the island down with it.
    ///
    /// An answer ages out:  a request that failed leaves the answer as it
    /// was, and an answer that is too old no longer says what the host is
    /// doing.
    ///
    /// The count belongs to the host the app is looking at:  the activity
    /// store holds every host this device talks to, and another host's
    /// approval is not this host's business.  A thread that is waiting on
    /// the owner is not also running:  the engine is blocked, and counting
    /// it twice would say there is more work than there is.
    private func shownState() -> ClutchActivityAttributes.ContentState {
        if let hostState,
           hostStateHostID == HostStore.shared.activeHost?.id,
           ClutchActivityHostAnswer.isUsable(receivedAt: hostStateReceivedAt, now: Date()) {
            return hostState
        }
        return currentState()
    }

    /// Asks the host what the engines are doing.
    ///
    /// The answer is the host's own truth, so a turn that started on the
    /// Mac shows on the island while the app runs.  A host that cannot be
    /// reached leaves the state the phone already has alone:  one failed
    /// request is not a statement that nothing is running.
    ///
    /// The request rides the controller's own refresh cadence — the app
    /// starting, the app coming forward, and the local store moving — and
    /// the interval keeps a turn that reports itself many times a second
    /// from becoming a request per report.
    private func fetchHostState() {
        guard !isFetchingHostState else { return }
        guard let host = HostStore.shared.activeHost, host.chatToken?.isEmpty == false else { return }
        let now = Date()
        if let last = lastHostFetchAt, now.timeIntervalSince(last) < Self.hostFetchInterval { return }
        isFetchingHostState = true
        lastHostFetchAt = now
        Task { @MainActor in
            defer { self.isFetchingHostState = false }
            let state: ClutchActivityAttributes.ContentState
            do {
                state = try await ActivityStateClient.state(host: host)
            } catch {
                // The failure is named, not hidden:  a body the host
                // changed and a credential the host refused are different
                // problems, and neither of them shows in the island.
                ClutchLog.host.error("activity state fetch failed: \(ActivityStateClient.failureReason(error))")
                return
            }
            // Another host may have been picked while the request was
            // in flight, and another host's approval is not this host's
            // business:  the answer is dropped rather than published
            // for a host the owner has left.
            guard ClutchActivityHostAnswer.matches(
                activeHostID: HostStore.shared.activeHost?.id,
                answeredHostID: host.id
            ) else { return }
            self.hostState = state
            self.hostStateReceivedAt = Date()
            self.hostStateHostID = host.id
            self.write(ClutchApprovalSnapshot(waitingCount: state.waitingCount, runningCount: state.runningCount))
            self.publish(state)
        }
    }

    /// Asks the host whether a conversation is waiting for this phone.
    ///
    /// The handoff rides the host:  the other device leaves it there and
    /// this phone looks at it on its next poll.  A handoff that names a
    /// host this phone has not paired is left on the shelf, because it
    /// belongs to a host this device cannot open, and the host keeps it
    /// for the device that can.  Only a handoff this phone has routed is
    /// acknowledged, and the acknowledgement is what takes it off.
    private func fetchPendingHandoff() {
        guard !isFetchingHandoff else { return }
        guard let host = HostStore.shared.activeHost, host.chatToken?.isEmpty == false else { return }
        let now = Date()
        if let last = lastHandoffFetchAt, now.timeIntervalSince(last) < Self.handoffFetchInterval { return }
        isFetchingHandoff = true
        lastHandoffFetchAt = now
        Task { @MainActor in
            defer { self.isFetchingHandoff = false }
            let inbox: PhoneHandoffInbox?
            do {
                inbox = try await PhoneHandoffClient.pending(host: host)
            } catch {
                ClutchLog.host.error("handoff fetch failed: \(PhoneHandoffClient.failureReason(error))")
                return
            }
            guard let inbox, let origin = inbox.payload.origin else { return }
            // The origin is the name both devices agreed on;  the host id
            // is this device’s own, and the link carries that one.
            guard let local = HostStore.shared.hosts.first(where: { $0.isSameOrigin(origin) }) else { return }
            HostStore.shared.activate(local)
            ThreadLinkRouter.shared.request(inbox.payload.threadLink(hostID: local.id))
            // The thread is routed, so the handoff has reached the phone:
            // say so, and the host takes it off the shelf.  A failed
            // acknowledgement loses nothing — the handoff is still on
            // the shelf, and a later poll routes it again.
            if let pendingId = inbox.pendingId {
                try? await PhoneHandoffClient.acknowledge(pendingId: pendingId, on: host)
            }
        }
    }

    /// Tells the controller whether the app is in the foreground.
    ///
    /// The poll follows the app's own foreground:  a phone that is not
    /// running does not poll, because the relay is the path that reaches a
    /// phone that is not running.
    public func setForeground(_ foreground: Bool) {
        guard foreground != isForeground else { return }
        isForeground = foreground
        if foreground {
            startPolling()
            refresh()
        } else {
            stopPolling()
        }
    }

    /// Starts the foreground poll.
    ///
    /// The poll is what carries the host's truth to a running app:  a turn
    /// that starts on the Mac changes nothing on this phone, so the phone
    /// has to ask the host what the host knows.
    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(ClutchActivityPoll.interval))
                guard !Task.isCancelled, let self else { return }
                self.poll()
            }
        }
    }

    /// Stops the foreground poll.
    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// One poll of the host.
    ///
    /// The cadence is the foreground's own:  a phone that is not in the
    /// foreground does not ask at all, and the request guard holds the
    /// requests apart whatever else moved.
    private func poll() {
        let now = Date()
        guard ClutchActivityPoll.isDue(
            isForeground: isForeground,
            lastPollAt: lastPollAt,
            now: now,
            interval: ClutchActivityPoll.interval
        ) else { return }
        lastPollAt = now
        refresh()
    }

    /// The state the Live Activity shows.
    ///
    /// The titles are the thread names, and nothing else about the request
    /// is read:  the tool name and the evidence stay behind the tap.
    private func currentState() -> ClutchActivityAttributes.ContentState {
        let (waiting, running) = currentWork()
        return ClutchActivityAttributes.ContentState(
            waiting: waiting.map { ClutchActivitySession(id: $0.sessionId, title: $0.title, status: .waiting) },
            running: running.map { ClutchActivitySession(id: $0.sessionId, title: $0.title, status: .running) }
        )
    }

    /// The waiting and the running work, with the overlap taken out.
    ///
    /// A thread that is waiting on the owner is still in the store's runs,
    /// because the turn has not ended:  it is blocked, not working.  It is
    /// counted once, as waiting, or the island would say a thread is both.
    private func currentWork() -> ([TurnActivityApproval], [TurnActivityRun]) {
        let hostId = HostStore.shared.activeHostID
        let approvals = TurnActivity.shared.approvals.filter { hostId == nil || $0.hostId == hostId }
        let runs = TurnActivity.shared.runs.filter { hostId == nil || $0.hostId == hostId }
        return ClutchActivityWork.split(approvals: approvals, runs: runs)
    }

    /// Writes the count for the Lock Screen accessory and asks it to redraw.
    ///
    /// The reload is asked for when the counts moved, not when the
    /// timestamp moved:  a timestamp that changes on every write would
    /// ask the widget system to redraw for a count that did not change.
    private func write(_ snapshot: ClutchApprovalSnapshot) {
        let previous = ClutchSharedStore.read()
        ClutchSharedStore.write(snapshot)
        guard previous.waitingCount != snapshot.waitingCount ||
                previous.runningCount != snapshot.runningCount else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: ClutchShared.approvalCountWidgetKind)
    }

    /// Starts, updates or ends the Live Activity.
    ///
    /// Nothing waiting and nothing running ends the activity:  an island
    /// that says "All Quiet" forever is a permanent lie about a device that
    /// is simply idle.
    private func publish(_ state: ClutchActivityAttributes.ContentState) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(900))
        if state.waitingCount == 0 && state.runningCount == 0 {
            guard let activity else { return }
            self.activity = nil
            publishedState = nil
            unregister(activityId: activity.id)
            Task { @MainActor in
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            return
        }
        if let activity {
            // An unchanged state is not published again:  every update is
            // an inter-process call and a re-render, and a turn that
            // re-reports itself would pay for both on every event.
            guard !sameState(publishedState, state) else { return }
            publishedState = state
            Task { @MainActor in
                await activity.update(content)
            }
        } else if !isRequesting {
            isRequesting = true
            Task { @MainActor in
                do {
                    let activity = try self.requestActivity(content: content, pushToken: true)
                    self.activity = activity
                    self.publishedState = state
                    self.watch(activity)
                    self.watchPushToken(activity)
                } catch {
                    // A live activity that cannot start is a missing
                    // convenience, not a failure worth interrupting the
                    // owner over:  the notification and the list still say
                    // what is waiting.
                }
                self.isRequesting = false
            }
        }
    }

    /// Whether two states say the same thing.
    ///
    /// The timestamp is not part of the comparison:  it records when the
    /// state was written, not what it says.
    private func sameState(_ lhs: ClutchActivityAttributes.ContentState?,
                           _ rhs: ClutchActivityAttributes.ContentState) -> Bool {
        guard let lhs else { return false }
        return lhs.waitingCount == rhs.waitingCount
            && lhs.runningCount == rhs.runningCount
            && lhs.sessions == rhs.sessions
    }

    /// Watches one activity, so a dismissed one is replaced rather than
    /// updated into nothing.
    ///
    /// The owner can swipe an activity away, and the system can end one
    /// when its time is up.  Either way the activity is gone, and the
    /// controller has to stop believing it is still there:  an update to a
    /// finished activity does nothing, and the island would never come
    /// back.
    private func watch(_ activity: Activity<ClutchActivityAttributes>) {
        Task { @MainActor in
            for await state in activity.activityStateUpdates {
                switch state {
                case .dismissed, .ended, .stale:
                    if self.activity?.id == activity.id {
                        self.activity = nil
                        self.publishedState = nil
                    }
                    if state == .ended || state == .dismissed {
                        self.unregister(activityId: activity.id)
                    }
                    return
                default:
                    continue
                }
            }
        }
    }

    /// Starts the activity, with a push token when the build can have one.
    ///
    /// A build without the push capability cannot ask for a token, and the
    /// activity is worth having without one:  it is asked for again without
    /// it, and the island still works.
    private func requestActivity(
        content: ActivityContent<ClutchActivityAttributes.ContentState>,
        pushToken: Bool
    ) throws -> Activity<ClutchActivityAttributes> {
        let type: PushType? = pushToken ? .token : nil
        do {
            return try Activity.request(attributes: ClutchActivityAttributes(),
                                        content: content,
                                        pushType: type)
        } catch {
            guard pushToken else { throw error }
            return try Activity.request(attributes: ClutchActivityAttributes(),
                                        content: content,
                                        pushType: nil)
        }
    }

    /// Watches the push token the system gives this activity.
    ///
    /// The token is what the host pushes to, so it is registered as soon as
    /// it arrives and again on every launch:  the host keeps the
    /// registration until the phone takes it away.
    private func watchPushToken(_ activity: Activity<ClutchActivityAttributes>) {
        pushTokenTask?.cancel()
        pushTokenTask = Task { @MainActor in
            for await tokenData in activity.pushTokenUpdates {
                let token = tokenData.map { String(format: "%02x", $0) }.joined()
                self.register(token, for: activity.id)
            }
        }
    }

    /// Tells every paired host about this activity's push token.
    ///
    /// The phone can be paired with more than one host, and each host runs
    /// its own sidecar, so each one is told:  the host that has the work is
    /// the host that pushes it.
    private func register(_ token: String, for activityId: String) {
        _ = KeychainStore.write(token, account: Self.pushTokenAccount(for: activityId))
        let deviceUid = CometChatManager.shared.deviceUid()
        for host in HostStore.shared.hosts {
            Task { @MainActor in
                await ClutchActivityPushRegistration.register(
                    host: host,
                    deviceUid: deviceUid,
                    activityId: activityId,
                    pushToken: token,
                    environment: Self.pushEnvironment,
                    sessionId: self.sessionId
                )
            }
        }
    }

    /// Takes the registration away from every paired host.
    ///
    /// The host keeps a registration until the phone says otherwise, and a
    /// registration for an activity that is gone is a push nobody wants.
    /// The stored token goes with it:  an activity that ended has no token
    /// worth re-offering on the next launch.
    private func unregister(activityId: String) {
        KeychainStore.delete(Self.pushTokenAccount(for: activityId))
        let deviceUid = CometChatManager.shared.deviceUid()
        for host in HostStore.shared.hosts {
            Task { @MainActor in
                await ClutchActivityPushRegistration.unregister(
                    host: host,
                    deviceUid: deviceUid,
                    activityId: activityId,
                    sessionId: self.sessionId
                )
            }
        }
    }

    /// Watches the activity store and the picked host.
    ///
    /// The watch is re-armed after every change, because the tracking is
    /// one-shot by design:  it reports the first change and then stops
    /// listening.
    private func watch() {
        withObservationTracking {
            _ = TurnActivity.shared.approvals
            _ = TurnActivity.shared.runs
            _ = HostStore.shared.activeHostID
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.refresh()
                self?.watch()
            }
        }
    }
}

/// Registers one Live Activity's push token with a paired host.
///
/// The registration is behind the same credential as the rest of the
/// sidecar's API:  the chat token the pairing brought.  A host that is not
/// there is not an error:  the registration is offered again on the next
/// launch.
enum ClutchActivityPushRegistration {
    /// The route the registrations live on.
    static let path = "/clutch/v1/activity-tokens"

    /// Tells a host about the activity's push token.
    static func register(
        host: ClutchHost,
        deviceUid: String,
        activityId: String,
        pushToken: String,
        environment: String,
        sessionId: String
    ) async {
        await send(
            host: host,
            method: "PUT",
            body: [
                "deviceUid": deviceUid,
                "activityId": activityId,
                "pushToken": pushToken,
                "environment": environment,
                "sessionId": sessionId,
                // The Live Activity carries no stored attributes, so there is
                // nothing to send but the empty set of them.
                "attributes": [String: Any](),
            ]
        )
    }

    /// Takes the registration away again.
    static func unregister(
        host: ClutchHost,
        deviceUid: String,
        activityId: String,
        sessionId: String
    ) async {
        await send(
            host: host,
            method: "DELETE",
            body: [
                "deviceUid": deviceUid,
                "activityId": activityId,
                "sessionId": sessionId,
            ]
        )
    }

    /// One request to one host.
    private static func send(host: ClutchHost, method: String, body: [String: Any]) async {
        guard let token = host.chatToken, !token.isEmpty else { return }
        var components = URLComponents()
        components.scheme = host.origin.scheme
        components.host = host.origin.host
        components.port = host.chatPort
        components.path = path
        guard let url = components.url else { return }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 10
        _ = try? await URLSession.shared.data(for: request)
    }
}
#endif
