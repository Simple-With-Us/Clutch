import SwiftUI

struct RootView: View {
    #if os(macOS)
    @State private var store = HostStore()
    @Environment(\.openWindow) private var openWindow
    #else
    @State private var store = HostStore.shared
    #endif
    #if os(macOS)
    /// The tab the window opens on.
    ///
    /// The window comes back on the tab it was left on.  The choice is kept
    /// on the Mac alone:  a phone's tabs are not the Mac's tabs, so a tab
    /// chosen on one would be clamped away on the other.
    @State private var selectedTab: Int = MacWindowPreferences.selectedTab()
    #else
    @State private var selectedTab: Int = HostTabs.workspace
    #endif
    /// How the active host stands with this device.
    ///
    /// The native apps ask the sidecar, not the web origin, so this is the
    /// same gate the session list passes.  A host that needs pairing or
    /// cannot be reached gets a card over the app instead of an empty
    /// screen, which is what the web canvas used to draw for it.
    @State private var gate: HostGateState = .ready
    @State private var gateTarget: WorkspaceHostIdentity?
    @State private var gateRequest = 0
    @State private var unavailableThreadLink = false
    #if os(iOS)
    @State private var permissionReview = PermissionReviewPresentation()
    #endif
    @State private var isShowingHosts = false
    @State private var isShowingProjects = false
    @State private var initialProject: UUID?
    @Environment(\.scenePhase) private var scenePhase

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
                    // The statuses and the gate are read separately: the
                    // probe of the web origin can take seconds, and the gate
                    // must not wait for it.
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
        TabView(selection: $selectedTab) {
            #if os(macOS)
            gated(ChatView(activeHost: host, store: store, initialSurface: .workspace), host: host)
                .tabItem {
                    Label("Workspace", systemImage: "terminal.fill")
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
        .onChange(of: selectedTab) { _, tab in
            // The window comes back on the tab it was left on.
            MacWindowPreferences.saveSelectedTab(tab)
        }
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
    @MainActor
    private func gated<Content: View>(_ content: Content, host: ClutchHost) -> some View {
        ZStack {
            content
                .allowsHitTesting(gateTarget != WorkspaceHostIdentity(host) || gate.isReady)
                .accessibilityHidden(gateTarget == WorkspaceHostIdentity(host) && !gate.isReady)
            if gateTarget == WorkspaceHostIdentity(host), !gate.isReady {
                HostGateView(
                    host: host,
                    store: store,
                    state: gate,
                    onRetry: { Task { await checkGate(host) } },
                    onSwitchHost: { isShowingHosts = true },
                    onPaired: { payload in store.pair(payload) }
                )
                .safeAreaInset(edge: .bottom) {
                    // A sleeping active host must not hide projects on other hosts.
                    projectsButton.padding(12)
                }
                .transition(.opacity)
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
        gateRequest += 1
        let request = gateRequest
        let state = await HostGate.check(host: host)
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
