import SwiftUI

struct RootView: View {
    /// The store the app keeps its hosts in.
    ///
    /// It is the shared one on every platform:  the hosts live in one list,
    /// so a pairing made in the phone or in one Mac window shows up in every
    /// other window without anybody reloading anything.
    @State private var store = HostStore.shared
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    /// The tab the owner is on, kept in the scene.
    ///
    /// The scene survives a relaunch, so the app comes back on the surface
    /// the owner left rather than on the workspace.  A host that no longer
    /// offers the tab takes the selection back to the workspace, which the
    /// clamp below does.
    ///
    /// The scene is the only place the tab is kept:  the Mac has one window
    /// per thread, so a tab kept for the app as a whole would move every
    /// window's tab when one window changed it.
    @SceneStorage("clutch.root.selectedTab") private var selectedTab: Int = 0
    /// How the active host stands with this device.
    ///
    /// The native apps ask the sidecar, not the web origin, so this is the
    /// same gate the session list passes.  A host that needs pairing or
    /// cannot be reached gets a card over the app instead of an empty
    /// screen, which is what the web canvas used to draw for it.
    @State private var gate: HostGateState = .ready
    @State private var gateTarget: WorkspaceHostIdentity?
    @State private var gateRequest = 0
    /// The health probe that is running right now.
    ///
    /// The host that just failed to answer is the one the owner taps "Try
    /// Again" on, and every tap used to open a fresh 10-second connection
    /// to it.  The probe keeps the one that is running and hands it back,
    /// so a second tap waits for that probe instead of adding another.
    @State private var gateProbe = HostGateProbe()
    @State private var unavailableThreadLink = false
    #if os(iOS)
    @State private var permissionReview = PermissionReviewPresentation()
    #endif
    @State private var isShowingHosts = false
    @State private var isShowingProjects = false
    @State private var initialProject: UUID?
    @Environment(\.scenePhase) private var scenePhase
    /// Whether the owner asked for less motion.
    ///
    /// The gate card fades in over the surface it covers, and a fade is
    /// motion, so Reduce Motion takes the transition away rather than
    /// shortening it.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func pendingApprovalCount(forHost hostId: UUID, approvals: [TurnActivityApproval]) -> Int {
        approvals.filter { $0.hostId == hostId }.count
    }

    static func workspaceAccessibilityLabel(pendingApprovalCount: Int) -> String {
        guard pendingApprovalCount > 0 else { return "Workspace" }
        let approvalWord = pendingApprovalCount == 1 ? "approval" : "approvals"
        return "Workspace, \(pendingApprovalCount) \(approvalWord) waiting"
    }

    static func workspaceLabel(pendingApprovalCount: Int) -> String {
        pendingApprovalCount > 0 ? "Workspace (\(pendingApprovalCount))" : "Workspace"
    }

    var body: some View {
        Group {
            if let host = store.activeHost {
                #if os(macOS)
                tabs(for: host)
                    .sheet(isPresented: $isShowingHosts) {
                        HostsSheet(store: store)
                    }
                    .onAppear {
                        // The tab set depends on the host, so the selection
                        // is kept on a tab that exists.
                        selectedTab = HostTabs.clamp(selectedTab, for: host)
                    }
                    .onChange(of: host.id) { _, _ in
                        selectedTab = HostTabs.clamp(selectedTab, for: host)
                    }
                    .onChange(of: host.kind) { _, _ in
                        // A re-pair on the same origin can turn a web host
                        // into a code server without changing its id, so the
                        // kind is watched as well as the id.
                        selectedTab = HostTabs.clamp(selectedTab, for: host)
                    }
                    // The active gate and the saved-host status refresh
                    // independently, so one slow host does not delay the gate.
                    .task(id: WorkspaceHostIdentity(host)) {
                        await store.refreshStatuses()
                    }
                    .task(id: WorkspaceHostIdentity(host)) {
                        await checkGate(host)
                    }
                    .onChange(of: scenePhase) { _, phase in
                        // The host may have come back while the app was in the
                        // background, so the gate and the host statuses are
                        // read again when it comes forward.
                        guard phase == .active else { return }
                        Task {
                            async let statuses: Void = store.refreshStatuses()
                            await checkGate(host)
                            await statuses
                        }
                    }
                #else
                // The phone has no tab bar: one surface, one detail.  The
                // Host console and Fleet Recall live in Hosts and Settings,
                // reachable from the home list's gear.
                gated(
                    SessionsView(
                        host: host,
                        onShowProjects: { showProjects() },
                        onOpenProject: { showProjects($0) },
                        hostStatus: gateTarget == WorkspaceHostIdentity(host) && gate.isReady ? .online : .unknown,
                        onCheckHost: { Task { await checkGate(host) } }
                    )
                    .id(WorkspaceHostIdentity(host)),
                    host: host
                )
                    .sheet(isPresented: $isShowingHosts) {
                        HostsSheet(store: store)
                    }
                    .onAppear {
                        // Keep the shared selection state valid even though
                        // nothing reads it on this platform.
                        selectedTab = HostTabs.clamp(selectedTab, for: host)
                        // The island follows the app's own foreground:  a
                        // phone that is not running is the relay's job.
                        ClutchActivityController.shared.setForeground(scenePhase == .active)
                    }
                    .task(id: WorkspaceHostIdentity(host)) {
                        await store.refreshStatuses()
                    }
                    .task(id: WorkspaceHostIdentity(host)) {
                        await checkGate(host)
                    }
                    .onChange(of: scenePhase) { _, phase in
                        // The poll follows the app's foreground, so the
                        // phone asks the host while it is running and
                        // leaves the suspended phone to the relay.
                        ClutchActivityController.shared.setForeground(phase == .active)
                        guard phase == .active else { return }
                        Task {
                            async let statuses: Void = store.refreshStatuses()
                            await checkGate(host)
                            await statuses
                        }
                        // The engines may have worked while the app was
                        // away, so the island and the Lock Screen count are
                        // republished when the app comes forward.
                        ClutchActivityController.shared.refresh()
                    }
                #endif
            } else {
                PairView { payload in
                    store.pair(payload)
                }
            }
        }
        .overlay {
            // The fixture is a test-only rectangle drawn over the app, so
            // a capture can be checked against a surface that is covered.
            // It draws nothing in a shipped build.
            DebugOverlayFixture(rectangle: DebugLaunch.overlayFixture)
        }
        .sheet(isPresented: $isShowingProjects) {
            #if os(macOS)
            ThreadProjectsView(hosts: store, initialProject: initialProject) { thread, previewCwd in
                guard let host = thread.pairedHost(in: store.hosts) else { return }
                let session = thread.session(usingPreviewCwd: previewCwd)
                isShowingProjects = false
                openWindow(value: MacThreadWindowRequest(
                    hostID: host.id,
                    engineID: thread.id.engineID,
                    sessionID: session.sessionId,
                    cwd: session.cwd,
                    title: session.title
                ))
            }
            #else
            ThreadProjectsView(hosts: store, initialProject: initialProject)
            #endif
        }
        #if os(iOS)
        .sheet(item: permissionReview.binding(for: nil)) { target in
            PermissionReviewSheet(target: target)
        }
        .environment(\.permissionReviewPresentation, permissionReview)
        #endif
        .alert("Thread Host Not Paired", isPresented: $unavailableThreadLink) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Pair the host that owns this thread to open it here.")
        }
        .onOpenURL { url in
            if let link = ThreadLink.parse(url) {
                #if os(macOS)
                openMacThread(link)
                #else
                // A link that names a thread opens that thread, and the host
                // it belongs to when the link names one.
                if let hostId = link.hostId {
                    guard let host = store.hosts.first(where: { $0.id == hostId }) else {
                        unavailableThreadLink = true
                        return
                    }
                    if let requestId = link.permissionRequestId, let engine = link.engine {
                        permissionReview.open(PermissionReviewTarget(
                            host: host, threadId: link.sessionId, engine: engine, requestId: requestId
                        ))
                        return
                    }
                    store.activate(host)
                }
                ThreadLinkRouter.shared.request(link)
                #endif
            } else if ClutchApprovalsLink.matches(url) {
                // A link that names the approvals list opens that list: it
                // is what the Live Activity and the Control Center action
                // use, so the way back into the app is one shape.
                ApprovalsLinkRouter.shared.request()
            } else if case .success(let payload) = PairingLink.parse(url.absoluteString) {
                store.pair(payload)
            }
        }
    }

    #if os(macOS)
    private func openMacThread(_ link: ThreadLink) {
        let host: ClutchHost?
        if let id = link.hostId {
            host = store.hosts.first { $0.id == id }
        } else {
            host = store.activeHost
        }
        guard let host else {
            unavailableThreadLink = true
            return
        }
        let known = Set(host.isMiniMaxCodeOnly ? [ChatEngine.mcode.sidecarId] : ChatEngine.allCases.map(\.sidecarId))
        guard !link.isRefused(known: known) else { return }
        let activityEngines = TurnActivity.shared.enginesWithActivity(hostId: host.id, sessionId: link.sessionId)
        guard let engine = ThreadLink.resolveEngine(named: link.engine, activityEngines: activityEngines, known: known)
            ?? (host.isMiniMaxCodeOnly ? ChatEngine.mcode.sidecarId : nil) else { return }
        openWindow(value: MacThreadWindowRequest(hostID: host.id, engineID: engine, sessionID: link.sessionId))
    }
    #endif

    @ViewBuilder
    private func tabs(for host: ClutchHost) -> some View {
        let pendingApprovalCount = Self.pendingApprovalCount(
            forHost: host.id,
            approvals: TurnActivity.shared.approvals
        )
        TabView(selection: $selectedTab) {
            #if os(macOS)
            gated(ChatView(activeHost: host, store: store, initialSurface: .workspace), host: host)
                .tabItem {
                    Label(Self.workspaceLabel(pendingApprovalCount: pendingApprovalCount), systemImage: "terminal.fill")
                        .accessibilityLabel(Self.workspaceAccessibilityLabel(pendingApprovalCount: pendingApprovalCount))
                }
                .tag(0)

            if !host.isMiniMaxCodeOnly {
                gated(ChatView(activeHost: host, store: store, initialSurface: .agent), host: host)
                    .tabItem {
                        Label("Quick Chat", systemImage: "bubble.left.and.bubble.right.fill")
                    }
                    .tag(1)
            }
            #else
            gated(SessionsView(host: host), host: host)
                .tabItem {
                    Label("Workspace", systemImage: "terminal.fill")
                }
                .tag(0)

            gated(ChatView(activeHost: host, store: store), host: host)
                .tabItem {
                    Label("Chat", systemImage: "bubble.left.and.bubble.right.fill")
                }
                .tag(1)
            #endif

            if !host.isMiniMaxCodeOnly {
                DshHostView(host: host)
                    .tabItem {
                        Label("Host", systemImage: "server.rack")
                    }
                    .tag(2)
            }

            FleetRecallView()
                .tabItem {
                    Label("Fleet Recall", systemImage: "sparkles.rectangle.stack.fill")
                }
                .tag(3)
        }
        .tint(.accentColor)
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 560)
        .toolbar {
            // The workspace supplies its own Projects button and uses its
            // sheet to open threads in independent Mac windows.
            if selectedTab != 0 {
                ToolbarItem(placement: .primaryAction) {
                    projectsButton
                }
            }
        }
        #endif
    }

    /// Puts the gate card over a surface that needs the sidecar.
    ///
    /// The Host tab and Fleet Recall do not go through the sidecar, so they
    /// stay reachable while it is down: the owner keeps the tabs that work
    /// and gets a card, not a dead end, on the ones that do not.
    ///
    /// The card is an overlay rather than a replacement now.  Swapping the
    /// surface out used to destroy the open thread's draft and scroll
    /// position whenever a 10-second health check timed out on foreground —
    /// the exact moment a sleeping Mac makes that likely.  The surface stays
    /// mounted underneath, and the card covers it fully, so nothing behind
    /// it can be tapped while the host is down.
    ///
    /// A host that merely did not answer in time is not down, and the card
    /// is not the answer for it.  The card covers the surface, and covering
    /// the surface is what took the open thread and its draft away from the
    /// owner.  So a timeout gets a strip under the surface instead: the
    /// thread stays where it was, the draft stays in the composer, and the
    /// owner is told what happened in one line.  Only the states that really
    /// stop the surface — a host that needs pairing, a host that cannot be
    /// reached — put the card over it.
    @MainActor
    private func gated<Content: View>(_ content: Content, host: ClutchHost) -> some View {
        let identity = WorkspaceHostIdentity(host)
        let isTarget = gateTarget == identity
        return ZStack {
            content
                .allowsHitTesting(!isTarget || !gate.blocksSurface)
                .accessibilityHidden(isTarget && gate.blocksSurface)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    // The notice rides under the surface rather than over it,
                    // so nothing on screen is covered and the draft in the
                    // composer is still there to be sent.
                    if isTarget, gate.isDegraded {
                        HostGateDegradedView(
                            reason: gate.degradedReason ?? "",
                            onRetry: { Task { await checkGate(host) } }
                        )
                    }
                }
            if isTarget, let card = gate.card {
                HostGateView(
                    host: host,
                    store: store,
                    state: card,
                    onRetry: { Task { await checkGate(host) } },
                    onSwitchHost: { isShowingHosts = true },
                    onPaired: { payload in store.pair(payload) }
                )
                .safeAreaInset(edge: .bottom) {
                    // A sleeping active host must not hide projects on other hosts.
                    projectsButton.padding(12)
                }
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
    }

    private var projectsButton: some View {
        Button { showProjects() } label: {
            Label("Projects", systemImage: "folder.badge.plus")
        }
        .accessibilityLabel("Projects")
        .accessibilityIdentifier("clutch-projects")
    }

    private func showProjects(_ project: UUID? = nil) {
        initialProject = project
        isShowingProjects = true
    }

    /// Asks the sidecar whether it will talk to this device.
    ///
    /// The check runs again whenever the pairing changes, so a host that was
    /// unreachable and then came back, or was paired afresh, opens on its own.
    @MainActor
    private func checkGate(_ host: ClutchHost) async {
        let target = WorkspaceHostIdentity(host)
        guard store.activeHost.map(WorkspaceHostIdentity.init) == target else { return }
        // A probe against this host is already running: it is the answer
        // for this host, so the tap waits for that one rather than opening
        // a second connection to a host that just failed to answer.
        let running = gateProbe.probe(for: host, target: target)
        gateRequest += 1
        let request = gateRequest
        let state = await running.task.value
        gateProbe.forget(id: running.id, target: target)
        // A check that was cancelled, or that belongs to a host the owner has
        // since left, must not answer for the host on screen.
        guard !Task.isCancelled, request == gateRequest,
              store.activeHost.map(WorkspaceHostIdentity.init) == target else { return }
        gateTarget = target
        gate = state
    }
}

/// Fingerprint of the host target a workspace and health request were built for.
struct WorkspaceHostIdentity: Hashable {
    private let pairingKey: String
    private let chatPort: Int
    private let kind: HostKind

    init(_ host: ClutchHost) {
        pairingKey = host.pairingKey
        chatPort = host.chatPort
        kind = host.kind
    }
}
