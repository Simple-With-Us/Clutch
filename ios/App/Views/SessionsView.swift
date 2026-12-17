import SwiftUI
import UniformTypeIdentifiers
#if canImport(PhotosUI)
import PhotosUI
#endif

/// Native session list for the sidecar's MiniMax Code threads, as a real
/// sidebar rather than a sheet: on iPad the rail stays beside the transcript,
/// and on iPhone the same split view collapses into a push.  The Mac chat
/// surface ships the identical list in `ThreadSidebar`, and both order and
/// render rows through the same `AcpSessionInfo.newestFirst` and
/// `ThreadSidebarRow`, so a thread looks the same on every platform.
@MainActor
@Observable
final class SessionsModel {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    private let host: ClutchHost
    private let client: SessionsClient
    /// The engine whose threads are listed.
    var engine: String = "mcode"
    /// Bumps on every engine switch, so a late answer for the previous
    /// engine is discarded instead of displayed.
    private var generation = 0

    var phase: Phase = .idle
    /// The newest threads asked for so far.
    ///
    /// The sidecar serves the newest threads in one page, so a wider page is
    /// how the older ones are reached.
    var limit: Int = SessionsClient.SessionListLimit.initial
    /// True when the sidecar says older threads exist beyond the page on
    /// screen.
    ///
    /// The sidecar never says how many, so nothing here may claim a total.
    var hasMore = false
    /// True while a wider page is on the way.
    var isLoadingMore = false
    /// The host's Projects, for the row menu's assignments.
    var projects: [SessionsClient.Project] = []
    /// Whether archived threads are listed (marked, restorable) or hidden.
    var showArchived = false
    /// The last row action that failed, for the list to show.
    var actionError: String?

    init(host: ClutchHost) {
        self.host = host
        self.client = SessionsClient(host: host)
    }

    func load() async {
        guard phase != .loading else { return }
        phase = .loading
        generation += 1
        let ticket = generation
        let wanted = engine
        let requested = limit
        do {
            // Newest first, with an unparseable stamp sinking below the dated
            // rows instead of scrambling the list.
            let page = try await client.listPage(engine: wanted, limit: requested, includingArchived: showArchived)
            // An engine switch that landed mid-flight starts its own load; a
            // ticket pins this answer to its engine, so a late answer for the
            // previous engine is dropped instead of displayed under the new one.
            guard ticket == generation else { return }
            limit = page.limit
            hasMore = page.hasMore
            sessions = AcpSessionInfo.newestFirst(page.sessions)
            phase = .loaded
            // The project list rides its own answer; a host without the
            // metadata route simply offers no assignments.
            if let meta = try? await client.meta(), ticket == generation {
                projects = meta.projects
            }
        } catch {
            guard ticket == generation else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    /// Widen the list:  the older threads are appended to what is on screen.
    ///
    /// The sidecar answers with the newest threads in one list, so a wider
    /// page holds every row already on screen and the older ones besides.
    func loadMore() async {
        guard hasMore, !isLoadingMore, phase == .loaded else { return }
        guard let next = SessionsClient.SessionListLimit.next(after: limit) else { return }
        isLoadingMore = true
        // The ticket pins this answer to the engine and the load it belongs
        // to, so a load that started later owns the list and this answer is
        // dropped instead of merging into a list that has moved on.
        let ticket = generation
        let wanted = engine
        defer { isLoadingMore = false }
        do {
            let page = try await client.listPage(engine: wanted, limit: next, includingArchived: showArchived)
            guard ticket == generation else { return }
            limit = page.limit
            hasMore = page.hasMore
            sessions = AcpSessionInfo.newestFirst(page.merging(into: sessions))
        } catch {
            // The list on screen stays as it is, and the row stays with it,
            // so a retry is one tap away.
        }
    }

    /// Pull-to-refresh keeps the old list on screen while reloading, so a slow
    /// sidecar does not blank a thread the user is reading.
    func refresh() async {
        let previous = phase
        if case .loading = previous { return }
        await load()
    }

    /// Reload for the newly picked engine, even when the previous engine's
    /// list is still in flight: the in-flight answer carries a stale ticket
    /// and is discarded, so the new engine's load is the one that lands.
    func reloadForEngine() async {
        generation += 1
        if phase == .loading { phase = .idle }
        sessions = []
        // A widened page belongs to the engine it was widened on; the new
        // engine starts again at its newest threads.
        limit = SessionsClient.SessionListLimit.initial
        hasMore = false
        await load()
    }

    private(set) var sessions: [AcpSessionInfo] = []

    /// Show or hide archived threads, reloading at the first page the way
    /// an engine switch does: the two lists are different answers.
    func setShowArchived(_ show: Bool) async {
        guard show != showArchived else { return }
        showArchived = show
        if !show { sessions.removeAll { $0.archived == true } }
        generation += 1
        if phase == .loading { phase = .idle }
        limit = SessionsClient.SessionListLimit.initial
        hasMore = false
        await load()
    }

    /// Archive or restore one thread.  Archiving hides it and is reversible;
    /// nothing the engine owns moves.
    func setArchived(_ session: AcpSessionInfo, archived: Bool) async {
        await applyMeta(sessionId: session.sessionId, archived: archived, engine: engine)
    }

    /// Rename the Clutch-side title without touching the engine session.
    func rename(_ session: AcpSessionInfo, title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await applyMeta(sessionId: session.sessionId, title: .some(trimmed), engine: engine)
    }

    /// Move a thread into a Project, or out of all of them when `nil`.
    func assign(_ session: AcpSessionInfo, projectId: String?) async {
        await applyMeta(sessionId: session.sessionId, projectId: .some(projectId), engine: engine)
    }

    /// Create a Project and put the thread in it.
    func createProject(name: String, assigning session: AcpSessionInfo) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let ticket = generation
        do {
            let result = try await client.createProject(name: trimmed)
            // The assign that follows captures a fresh ticket of its own,
            // so the switch check belongs here, before chaining into it.
            guard ticket == generation else { return }
            await assign(session, projectId: result.project.id)
        } catch {
            guard ticket == generation else { return }
            actionError = error.localizedDescription
        }
    }

    /// One metadata write, redrawn from the answer it returns.  The row
    /// changes in place instead of reloading the list, so the scroll and
    /// the selection survive an action taken from a row menu.  The row
    /// takes the entry the sidecar returned, not the values asked for:
    /// a title it trimmed or an assignment it refused must not paint
    /// optimistically.  An answer that lands after an engine switch or
    /// archive toggle belongs to the old list and is dropped, the same
    /// ticket rule the loads follow.
    private func applyMeta(
        sessionId: String,
        projectId: String?? = nil,
        archived: Bool? = nil,
        title: String?? = nil,
        engine: String? = nil
    ) async {
        let ticket = generation
        do {
            let meta = try await client.updateMeta(
                sessionId: sessionId,
                projectId: projectId,
                archived: archived,
                title: title,
                engine: engine ?? self.engine
            )
            guard ticket == generation else { return }
            projects = meta.projects
            var rows = sessions
            if let index = rows.firstIndex(where: { $0.sessionId == sessionId }) {
                if let entry = meta.sessions[sessionId] {
                    if let storedTitle = entry.title { rows[index].title = storedTitle }
                    rows[index].projectId = entry.projectId
                    rows[index].archived = entry.archived
                } else {
                    // No entry left means the sidecar holds nothing for
                    // this thread: unassigned and unarchived.  The title
                    // keeps the engine's own, which only a reload knows.
                    rows[index].projectId = nil
                    rows[index].archived = false
                }
                if rows[index].archived == true, !showArchived {
                    rows.remove(at: index)
                }
                sessions = rows
            }
        } catch {
            guard ticket == generation else { return }
            actionError = error.localizedDescription
        }
    }
}

/// Where the home surface's detail pane is pointed.
enum HomeSelection: Hashable {
    /// The thread with this session id.
    ///
    /// The engine is the one the surface that asked for the thread named, so
    /// a Muse approval opens Muse while the sidebar stays on MiniMax Code.
    /// A row tapped in the list names none and follows the sidebar's engine.
    case thread(String, engine: String?)
    /// The thread that is still running, named by the chat it runs in.
    ///
    /// A new thread has no engine session id until its first turn ends, so
    /// the running thread is named by the chat the sidecar gave it, and the
    /// thread view takes over as soon as the id arrives.
    case live(String, engine: String?)
    /// The conversation without a project.
    case quickChat
    /// The approvals waiting on this host.
    case approvals
    /// The reminders this host's threads hold.
    case crons
    /// Nothing yet — the detail pane explains itself.
    case none
}

/// The scene value that carries a home selection.
///
/// A scene holds a string, and a selection is three things:  the host it
/// belongs to, the surface it points at, and the thread with the engine it
/// runs on.  They travel as one string, separated by a unit separator no
/// host id, engine name or thread id carries.  Only the first separator
/// splits, so a thread id that carries one keeps it.
extension HomeSelection {
    /// The separator between the parts of a scene value.
    static let sceneSeparator: Character = "\u{1F}"

    /// The scene value that carries this selection.
    static func sceneValue(hostId: UUID, selection: HomeSelection) -> String {
        switch selection {
        case .none:
            return ""
        case .thread(let id, let engine):
            return "\(hostId.uuidString)\(sceneSeparator)thread\(sceneSeparator)\(engine ?? "")\(sceneSeparator)\(id)"
        case .live(let id, let engine):
            return "\(hostId.uuidString)\(sceneSeparator)live\(sceneSeparator)\(engine ?? "")\(sceneSeparator)\(id)"
        case .quickChat:
            return "\(hostId.uuidString)\(sceneSeparator)quickChat"
        case .approvals:
            return "\(hostId.uuidString)\(sceneSeparator)approvals"
        case .crons:
            return "\(hostId.uuidString)\(sceneSeparator)crons"
        }
    }

    /// The selection a scene value carries.
    ///
    /// A value that names another host is dropped:  the thread ids belong
    /// to the host that issued them, so one carried over to another host
    /// would be a different conversation.
    static func selection(sceneValue: String, hostId: UUID) -> HomeSelection {
        guard let (host, rest) = split(sceneValue), host == hostId.uuidString else { return .none }
        // A thread carries the engine and the id after the kind; the quick
        // chat, the approvals and the crons carry nothing more, so the
        // payload is empty rather than missing.  Asking for a second
        // separator before the name was read made all three read as
        // nothing.
        let kind: String
        let payload: String
        if let index = rest.firstIndex(of: sceneSeparator) {
            kind = String(rest[..<index])
            payload = String(rest[rest.index(after: index)...])
        } else {
            kind = rest
            payload = ""
        }
        switch kind {
        case "thread":
            guard let (engine, id) = split(payload) else { return .none }
            return .thread(id, engine: engine.isEmpty ? nil : engine)
        case "live":
            guard let (engine, id) = split(payload) else { return .none }
            return .live(id, engine: engine.isEmpty ? nil : engine)
        case "quickChat":
            return .quickChat
        case "approvals":
            return .approvals
        case "crons":
            return .crons
        default:
            return .none
        }
    }

    /// The text before the first separator, and the text after it.
    private static func split(_ value: String) -> (String, String)? {
        guard let index = value.firstIndex(of: sceneSeparator) else { return nil }
        return (String(value[..<index]), String(value[index...].dropFirst()))
    }
}

/// One working folder's threads in the home list.
struct HomeFolderGroup: Identifiable {
    let name: String
    /// The full path a "New Thread Here" button preselects; empty means the
    /// sidecar's home-directory default.
    let path: String
    let sessions: [AcpSessionInfo]

    /// The path, not the leaf name: two folders can end in the same name,
    /// and the list must keep them apart.
    var id: String { path }
}

/// A text prompt a thread row can raise: rename it, or name its new Project.
private enum RowPrompt: Identifiable {
    case rename(AcpSessionInfo)
    case newProject(AcpSessionInfo)

    var id: String {
        switch self {
        case .rename(let session): return "rename-\(session.sessionId)"
        case .newProject(let session): return "project-\(session.sessionId)"
        }
    }

    var session: AcpSessionInfo {
        switch self {
        case .rename(let session), .newProject(let session): return session
        }
    }

    var title: String {
        switch self {
        case .rename: return "Rename Thread"
        case .newProject: return "New Project"
        }
    }

    var fieldLabel: String {
        switch self {
        case .rename: return "Thread Name"
        case .newProject: return "Project Name"
        }
    }
}

public struct SessionsView: View {
    let host: ClutchHost
    /// The engine whose threads this list shows.
    ///
    /// Every engine Clutch can run keeps a thread log, so this is whichever
    /// one the owner picked from the menu above the list.
    @State private var engine: String = "mcode"
    @State private var model: SessionsModel
    /// Where the detail pane is pointed, kept in the scene.
    ///
    /// The scene survives a relaunch, so the thread the owner left open
    /// comes back with it.  The selection is a string in the scene rather
    /// than the enum itself, because a scene holds a string and a selection
    /// is three things:  the host it belongs to, the surface, and the
    /// thread with the engine it runs on.
    @SceneStorage("clutch.home.selection") private var selectionValue: String = ""
    /// The selection the scene holds, or nothing when it holds none.
    ///
    /// A selection that names another host reads as nothing:  the thread
    /// ids belong to the host that issued them, so one carried over to
    /// another host is a different conversation.
    private var selection: HomeSelection {
        get { HomeSelection.selection(sceneValue: selectionValue, hostId: host.id) }
        // The setter is non-mutating because the scene value's own setter
        // is:  the selection is pointed at from button actions and scene
        // phase handlers, and a mutating setter would ask for a mutable
        // `self` that a closure does not have.
        nonmutating set { selectionValue = HomeSelection.sceneValue(hostId: host.id, selection: newValue) }
    }
    /// The thread a link asked for, waiting for this surface to take it.
    @State private var threadLinkRouter = ThreadLinkRouter.shared
    /// The approvals list a link asked for, waiting for this surface to
    /// take it.
    @State private var approvalsLinkRouter = ApprovalsLinkRouter.shared
    @State private var isStartingThread = false
    @State private var newThreadFolder: String = ""
    /// The new thread that has not started yet.
    ///
    /// The model belongs to this surface and not to the sheet:  the sheet
    /// goes away as soon as the thread exists, and the turn keeps running
    /// after it.
    @State private var startingModel: NewThreadModel?
    /// The threads that are running, by the chat they run in.
    @State private var liveThreads: [String: NewThreadModel] = [:]
    @State private var isShowingFiles = false
    @State private var isShowingHosts = false
    @State private var searchText = ""
    @State private var preferredColumn: NavigationSplitViewColumn = .sidebar
    @AppStorage("codes.clutch.workspace.saved-filters", store: HostStore.resolveDefaults())
    private var savedFiltersData = Data()
    @State private var pinnedIds: Set<String> = []
    /// When the owner last had each thread open, so a thread the engine
    /// wrote to since carries an unread mark.
    @State private var seenDates: [String: Date] = [:]
    @State private var projects = ThreadProjectStore.shared
    /// The host project whose threads from every coding tool are on screen.
    @State private var hostProject: SessionsClient.Project?
    /// A new thread that should land in this project once the engine names it.
    @State private var pendingHostProjectID: String?
    /// The row prompt on screen (rename or new Project), if any.
    @State private var rowPrompt: RowPrompt?
    @State private var promptText = ""
    @State private var catalog: EngineCatalog?
    @State private var catalogRequestGeneration = 0
    /// True until the catalog has landed.
    ///
    /// A host that serves no catalog still answers the thread list, so a
    /// failed list is only real once the catalog has settled: before that it
    /// may just be the wrong engine for this host.
    @State private var isSettling = true

    private let onShowProjects: (() -> Void)?
    private let onOpenProject: ((UUID) -> Void)?
    private let hostStatus: HostStatus?
    private let onCheckHost: (() -> Void)?

    public init(
        host: ClutchHost,
        onShowProjects: (() -> Void)? = nil,
        onOpenProject: ((UUID) -> Void)? = nil,
        hostStatus: HostStatus? = nil,
        onCheckHost: (() -> Void)? = nil
    ) {
        self.host = host
        self.onShowProjects = onShowProjects
        self.onOpenProject = onOpenProject
        self.hostStatus = hostStatus
        self.onCheckHost = onCheckHost
        _model = State(initialValue: SessionsModel(host: host))
        // The engine the owner last picked on this host is remembered, so
        // the list opens on the engine they were working in.
        _engine = State(initialValue: EngineChoicePreferences.engine(
            for: host,
            scope: EngineChoicePreferences.threadsScope
        ) ?? "mcode")
    }

    public var body: some View {
        NavigationSplitView(preferredCompactColumn: $preferredColumn) {
            sidebar
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 380)
        } detail: {
            detail
        }
        .onChange(of: selection) { old, value in
            preferredColumn = value == .none ? .sidebar : .detail
            // The thread the owner just opened is seen, and so is the one
            // they just left:  the mark on a row means the engine wrote to
            // that thread while it was not on screen.
            markSeen(old)
            markSeen(value)
        }
        .onChange(of: threadLinkRouter.pending) { _, _ in
            openPendingThread()
        }
        .onChange(of: approvalsLinkRouter.pending) { _, _ in
            openPendingApprovals()
        }
        .onAppear {
            // A restored selection opens its thread straight away, so the
            // compact layout pushes the detail rather than the list.
            if selection != .none { preferredColumn = .detail }
            // A link can arrive before this surface exists, so the thread it
            // names is opened when the surface appears as well as when the
            // link changes.
            openPendingThread()
            openPendingApprovals()
        }
        .task(id: host.pairingKey) {
            catalogRequestGeneration += 1
            catalog = nil
            // A different server means a different thread list, and the model
            // holds the host it was built for, so it is rebuilt rather than
            // reused: otherwise the list keeps showing the previous host's
            // threads.
            model = SessionsModel(host: host)
            pinnedIds = ThreadPinStore.pinnedIDs(forHost: host.id)
            seenDates = UnreadThreadStore.seenDates(forHost: host.id)
            // The list and the catalog are read together: the list must not
            // wait on a host that serves no catalog, and the catalog must not
            // wait on the list.
            model.engine = engine
            isSettling = true
            async let catalogTask = refreshCatalog(for: engine)
            await model.load()
            await catalogTask
            guard !Task.isCancelled else { return }
            // The catalog says which engines this host runs, so the list
            // follows it: an engine that is not installed here cannot list
            // its threads.  The catalog stays authoritative whenever one is
            // served — a code server offering Muse Code must not be dragged
            // back to MiniMax Code.  A MiniMax Code server runs one engine
            // and serves no catalog, so only then does it name the engine
            // itself.
            let wanted: String?
            if let descriptor = catalog?.descriptor(engine), descriptor.available == false {
                wanted = catalog?.availableEngines.first(where: { $0.supportsThreads })?.id
            } else if host.isMiniMaxCodeOnly, catalog == nil {
                wanted = "mcode"
            } else {
                wanted = nil
            }
            if let wanted, wanted != engine {
                engine = wanted
                model.engine = wanted
                await refreshCatalog(for: wanted)
                await model.refresh()
            }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        Group {
            if isInitialLoad && model.sessions.isEmpty && !hasActivity {
                ClutchSkeletonList(
                    label: "Loading Threads",
                    titleRole: ClutchFont.body,
                    metaRole: ClutchFont.caption
                )
                    .padding(.horizontal, ClutchSpacing.gutter)
                    .padding(.top, ClutchSpacing.gutter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                homeList
            }
        }
        .navigationTitle("Clutch")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .safeAreaInset(edge: .top, spacing: 0) {
            engineBar
        }
        .toolbar {
            if let onShowProjects {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: onShowProjects) {
                        Label("Projects", systemImage: "folder.badge.plus")
                    }
                    .accessibilityLabel("Projects")
                    .accessibilityIdentifier("clutch-projects")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isShowingHosts = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .clutchTapTarget()
                .accessibilityLabel("Hosts And Settings")
            }
            ToolbarItem(placement: .primaryAction) {
                // The files of the folder the open thread works in, the way
                // the web canvas shows them beside the thread list.
                Button {
                    isShowingFiles = true
                } label: {
                    Image(systemName: "folder")
                }
                .clutchTapTarget()
                .accessibilityLabel("Files")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    newThreadFolder = ""
                    selection = .none
                    // The model is the surface's, so the turn it starts
                    // outlives the sheet it was started in.
                    startingModel = NewThreadModel(host: host, engine: engine)
                    isStartingThread = true
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .clutchTapTarget()
                .accessibilityLabel("New Thread")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .clutchTapTarget()
                .accessibilityLabel("Refresh Threads")
            }
        }
        .sheet(isPresented: $isStartingThread) {
            NewThreadSheet(
                host: host,
                engine: engine,
                initialFolder: newThreadFolder,
                seedFolders: model.sessions.compactMap(\.cwd),
                model: startingModel,
                onCreated: { created in
                    let projectID = pendingHostProjectID
                    pendingHostProjectID = nil
                    isStartingThread = false
                    Task {
                        if let projectID {
                            await model.assign(created, projectId: projectID)
                        }
                        await model.refresh()
                        selection = .thread(created.sessionId, engine: engine)
                        self.forgetLiveThread(created.sessionId)
                    }
                },
                onStarted: { chatId in
                    // The sidecar has the thread, so the sheet goes and the
                    // thread takes the screen while the first turn runs.
                    if let starting = startingModel {
                        var threads = liveThreads
                        threads[chatId] = starting
                        liveThreads = threads
                    }
                    startingModel = nil
                    isStartingThread = false
                    selection = .live(chatId, engine: engine)
                }
            )
        }
        .sheet(isPresented: $isShowingFiles) {
            FilesView(host: host, root: filesRoot)
        }
        .sheet(isPresented: $isShowingHosts) {
            HostsSheet(store: HostStore.shared)
        }
        .sheet(item: $hostProject, onDismiss: {
            Task { await model.refresh() }
        }) { project in
            HostProjectWorkspace(
                host: host,
                project: project,
                onOpen: { engineID, session in
                    hostProject = nil
                    openProjectThread(engineID, session)
                },
                onStartNew: { engineID in
                    let projectID = project.id
                    hostProject = nil
                    startProjectThread(engineID, projectID)
                }
            )
        }
        .alert(
            Text(rowPrompt?.title ?? ""),
            isPresented: Binding(
                get: { rowPrompt != nil },
                set: { if !$0 { rowPrompt = nil } }
            ),
            presenting: rowPrompt
        ) { prompt in
            TextField(prompt.fieldLabel, text: $promptText)
            Button("Save") {
                let text = promptText
                switch prompt {
                case .rename(let session):
                    Task { await model.rename(session, title: text) }
                case .newProject(let session):
                    Task { await model.createProject(name: text, assigning: session) }
                }
            }
            .disabled(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        // One alert per view: the error alert rides its own background
        // level so it can never suppress the row prompt above.
        .background(
            EmptyView()
                .alert("Couldn't Update Thread", isPresented: Binding(
                    get: { model.actionError != nil },
                    set: { if !$0 { model.actionError = nil } }
                )) {
                    Button("OK", role: .cancel) { model.actionError = nil }
                } message: {
                    Text(model.actionError ?? "")
                }
        )
    }

    /// The home list: what needs the owner first, then the folders their
    /// threads work in.  The tab bar used to split these across two tabs;
    /// they are one question — "what is going on" — so they are one list.
    ///
    /// Selection drives the detail: a compact-width split view only pushes
    /// its detail column for a selection change, so every row that opens
    /// something is tagged and the List owns the tap (plain buttons here
    /// would swallow it and the thread would never open).
    @ViewBuilder
    private var homeList: some View {
        List(selection: Binding(
            get: { selection == .none ? nil : selection },
            set: { picked in
                selection = picked ?? .none
                // The tap is the owner's own, so it answers with a tick.
                // A row that is only cleared has nothing to mark.
                if picked != nil {
                    ClutchHaptics.play(.threadSelected)
                }
            }
        )) {
            if let message = failureText {
                Section {
                    Label(
                        model.sessions.isEmpty ? "Couldn’t Load Threads" : "Showing Last Loaded Threads",
                        systemImage: "exclamationmark.triangle"
                    )
                    Text(message).font(.caption).foregroundStyle(.secondary)
                    Button("Try Again") { Task { await model.refresh() } }
                }
            }
            if !pendingApprovals.isEmpty {
                Section("Needs You") {
                    ForEach(pendingApprovals) { approval in
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(ClutchFont.caption)
                                .foregroundStyle(ClutchColor.warning)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(approval.title)
                                    .font(.subheadline.weight(.semibold))
                                Text("Approval · \(EngineLabels.label(for: approval.engine))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .tag(HomeSelection.thread(approval.sessionId, engine: approval.engine))
                        .accessibilityLabel("Approval wanted by \(approval.title)")
                    }
                }
            }
            if !runningTurns.isEmpty {
                Section("Running") {
                    ForEach(runningTurns) { run in
                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.7)
                                .frame(width: 14, height: 14)
                            VStack(alignment: .leading) {
                                Text(run.title).font(.subheadline.weight(.semibold))
                                Text(EngineLabels.label(for: run.engine))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .tag(liveThreads[run.sessionId] != nil
                             ? HomeSelection.live(run.sessionId, engine: run.engine)
                             : HomeSelection.thread(run.sessionId, engine: run.engine))
                        .accessibilityLabel("Running: \(run.title)")
                    }
                }
            }
            if let onOpenProject, !projects.pinnedProjects.isEmpty {
                Section("Pinned Projects") {
                    ForEach(projects.pinnedProjects) { project in
                        Button(project.name, systemImage: "folder") {
                            onOpenProject(project.id)
                        }
                    }
                }
            }
            if !pinnedSessions.isEmpty {
                Section("Pinned Threads") {
                    ForEach(pinnedSessions) { session in
                        threadRow(session)
                    }
                }
            }
            if !model.projects.isEmpty {
                Section("Projects") {
                    ForEach(model.projects) { project in
                        Button {
                            hostProject = project
                        } label: {
                            VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                                Text(project.name)
                                    .font(ClutchFont.body)
                                Text("Threads from any coding tool")
                                    .font(ClutchFont.caption)
                                    .foregroundStyle(ClutchColor.textSecondary)
                            }
                        }
                        .accessibilityIdentifier("clutch-home-project-\(project.id)")
                    }
                }
            }
            ForEach(folderGroups) { folder in
                Section(folder.name) {
                    ForEach(folder.sessions) { session in
                        threadRow(session)
                    }
                    Button {
                        newThreadFolder = folder.path
                        selection = .none
                        startingModel = NewThreadModel(host: host, engine: engine)
                        isStartingThread = true
                    } label: {
                        Label(
                            folder.path.isEmpty ? "New Thread In Home Directory" : "New Thread In \(folder.name)",
                            systemImage: "square.and.pencil"
                        )
                        .font(ClutchFont.captionStrong)
                        .frame(minHeight: 36)
                    }
                    .buttonStyle(.plain)
                    .clutchFocusRing()
                }
            }
            // Quick Chat sits last, below every project and folder: it is the
            // The list renders the filtered rows, so the row that says how
            // much of it is on screen has to count the rows the user can
            // actually see.  Gate on the unfiltered store (model.sessions)
            // so a search that matches nothing still offers Load More when
            // older pages exist; the caption itself stays filtered.
            if model.hasMore && !model.sessions.isEmpty {
                Section {
                    loadMoreRow
                }
            }

            if model.sessions.isEmpty && !hasActivity && failureText == nil {
                Section {
                    Label("No Threads Yet", systemImage: "text.bubble")
                        .foregroundStyle(.secondary)
                }
            } else if visibleSessions.isEmpty && !searchText.isEmpty {
                Section {
                    Label("No Matching Threads", systemImage: "magnifyingglass")
                        .foregroundStyle(.secondary)
                }
            }

            // Reminders sit above Quick Chat: they are work the owner
            // scheduled, and Quick Chat stays last by the rule above it.
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(ClutchFont.caption)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text("Reminders")
                        .font(ClutchFont.captionStrong)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .tag(HomeSelection.crons)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Reminders")
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("crons-row")
            }

            // Quick Chat sits last, below every project and folder: it is the
            // conversation without a project, not the first thing to read.
            quickChatRow
        }
        .listStyle(.plain)
        .searchable(text: $searchText, prompt: "Filter Threads")
        .refreshable { await model.refresh() }
    }

    /// The Quick Chat row: the conversation without a project, the one that
    /// used to be its own tab.  iOS only — the Mac keeps its own Quick Chat
    /// tab.  The row is selection-tagged like the thread rows above it.
    @ViewBuilder
    private var quickChatRow: some View {
        #if os(iOS)
        Section {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(ClutchFont.footnote)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Quick Chat")
                        .font(ClutchFont.captionStrong)
                    Text("Without a Project")
                        .font(ClutchFont.micro)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .tag(HomeSelection.quickChat)
            // The row is one thing to VoiceOver, not three:  the icon, the
            // title and the subtitle are combined into a single element with
            // one name, the way a thread row names itself.  The row behaves
            // as a button because tapping it opens the quick conversation.
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Quick Chat, Without a Project")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("quick-chat-row")
        }
        #endif
    }

    /// The caption under the list:  how many threads are on screen.
    ///
    /// The sidecar says that older threads exist and never how many, so the
    /// count is the rows on screen and nothing more.  A filter narrows those
    /// rows to the ones that match, and the wording says so.
    private var loadMoreCaption: String {
        let count = visibleSessions.count
        let isFiltering = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isFiltering {
            return count == 1 ? "Showing 1 matching thread." : "Showing \(count) matching threads."
        }
        return count == 1 ? "Showing the newest 1 thread." : "Showing the newest \(count) threads."
    }

    /// The row that says the list stops short, and the button that widens it.
    ///
    /// The sidecar says that older threads exist and never how many, so the
    /// row says how many are on screen and nothing more.
    private var loadMoreRow: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
            Text(loadMoreCaption)
                .font(ClutchFont.caption)
                .foregroundStyle(.secondary)
            if SessionsClient.SessionListLimit.next(after: model.limit) != nil {
                Button("Load More") {
                    Task { await model.loadMore() }
                }
                .font(ClutchFont.captionStrong)
                .disabled(model.isLoadingMore)
            } else {
                // The sidecar caps a page, so there is nowhere wider to go.
                Text("Older threads are not listed.")
                    .font(ClutchFont.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, ClutchSpacing.tight)
    }

    /// Record that the owner has looked at a thread, so its row stops
    /// carrying the unread mark.
    ///
    /// A thread is seen when it is opened and when it is left:  the mark
    /// answers "what changed while you were not in it", and a turn that
    /// finishes after the owner walks away is exactly that.
    private func markSeen(_ selection: HomeSelection) {
        guard case .thread(let id, let selectionEngine) = selection else { return }
        UnreadThreadStore.markSeen(
            hostId: host.id,
            engine: selectionEngine ?? engine,
            sessionId: id
        )
        seenDates = UnreadThreadStore.seenDates(forHost: host.id)
    }

    /// Drops the running copy of a thread that now has an engine session id.
    ///
    /// The engine's session id is what names a thread once it exists, so the
    /// running copy goes when the real thread takes its place.
    private func forgetLiveThread(_ sessionId: String) {
        var threads = liveThreads
        threads = threads.filter { $0.value.remoteSessionId != sessionId }
        liveThreads = threads
    }

    /// One thread row with its context menu, shared by the pinned and folder
    /// sections.  The row renders without its own button: the List's
    /// selection binding is what opens the thread on a phone.
    private func threadRow(_ session: AcpSessionInfo) -> some View {
        let isSelected: Bool = {
            if case .thread(let id, let selectionEngine) = selection {
                // A thread opened on another engine is not this row:  the
                // two engines number their own sessions, so the same raw id
                // in this list is a different thread.
                return id == session.sessionId && (selectionEngine == nil || selectionEngine == engine)
            }
            return false
        }()
        return ThreadSidebarRow(
            session: session,
            isSelected: isSelected,
            isLoading: false,
            isDisabled: false,
            onSelect: { _ in },
            // The thread the owner has open is not one they have not
            // seen:  a turn running in it moves the row's own update
            // time past the seen stamp, so the dot would light for the
            // turn the owner is watching.  The selection is already
            // computed here, so the row knows.
            isUnread: UnreadThreadStore.isUnread(
                threadID: UnreadThreadStore.threadID(engine: engine, sessionId: session.sessionId),
                updatedAt: session.updated,
                seenDates: seenDates,
                isSelected: isSelected
            ),
            isListSelectable: true
        )
        .tag(HomeSelection.thread(session.sessionId, engine: engine))
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                ThreadPinStore.toggle(session.sessionId, forHost: host.id)
                pinnedIds = ThreadPinStore.pinnedIDs(forHost: host.id)
            } label: {
                Label(
                    pinnedIds.contains(session.sessionId) ? "Unpin" : "Pin",
                    systemImage: pinnedIds.contains(session.sessionId) ? "pin.slash" : "pin"
                )
            }
            .tint(ClutchColor.accent)
            Button {
                promptText = session.title ?? ""
                rowPrompt = .rename(session)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .tint(ClutchColor.accent)
            .disabled(failureText != nil)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                Task { await model.setArchived(session, archived: session.archived != true) }
            } label: {
                Label(
                    session.archived == true ? "Restore" : "Archive",
                    systemImage: session.archived == true ? "tray.and.arrow.up" : "archivebox"
                )
            }
            .tint(ClutchColor.warning)
            .disabled(failureText != nil)
        }
        .contextMenu {
            Button {
                selection = .thread(session.sessionId, engine: engine)
            } label: {
                Label("Preview Thread", systemImage: "eye")
            }
            Button {
                ThreadPinStore.toggle(session.sessionId, forHost: host.id)
                pinnedIds = ThreadPinStore.pinnedIDs(forHost: host.id)
            } label: {
                Label(
                    pinnedIds.contains(session.sessionId) ? "Unpin Thread" : "Pin Thread",
                    systemImage: pinnedIds.contains(session.sessionId) ? "pin.slash" : "pin"
                )
            }
            #if os(iOS)
            Divider()
            Button {
                UIPasteboard.general.string = session.sessionId
            } label: {
                Label("Copy Session ID", systemImage: "doc.on.doc")
            }
            if let cwd = session.cwd, !cwd.isEmpty {
                Button {
                    UIPasteboard.general.string = cwd
                } label: {
                    Label("Copy Working Directory", systemImage: "folder")
                }
            }
            #endif
            Button {
                promptText = session.title ?? ""
                rowPrompt = .rename(session)
            } label: {
                Label("Rename Thread…", systemImage: "pencil")
            }
            .disabled(failureText != nil)
            if let projectId = session.projectId,
               let project = model.projects.first(where: { $0.id == projectId }) {
                Button {
                    hostProject = project
                } label: {
                    Label("Open Project", systemImage: "rectangle.3.group")
                }
            }
            Menu {
                Button {
                    Task { await model.assign(session, projectId: nil) }
                } label: {
                    Label("None", systemImage: "folder.badge.minus")
                }
                Divider()
                ForEach(model.projects) { project in
                    Button {
                        Task { await model.assign(session, projectId: project.id) }
                    } label: {
                        if session.projectId == project.id {
                            Label(project.name, systemImage: "checkmark")
                        } else {
                            Text(project.name)
                        }
                    }
                }
                Divider()
                Button {
                    promptText = ""
                    rowPrompt = .newProject(session)
                } label: {
                    Label("New Project…", systemImage: "folder.badge.plus")
                }
            } label: {
                Label("Assign To Project", systemImage: "folder")
            }
            .disabled(failureText != nil)
            Button {
                Task { await model.setArchived(session, archived: session.archived != true) }
            } label: {
                Label(
                    session.archived == true ? "Restore From Archive" : "Archive",
                    systemImage: session.archived == true ? "tray.and.arrow.up" : "archivebox"
                )
            }
            .disabled(failureText != nil)
        }
    }

    // MARK: - Home sections

    private var visibleSessions: [AcpSessionInfo] {
        AcpSessionInfo.filtered(AcpSessionInfo.newestFirst(model.sessions), query: searchText)
    }

    /// Device-observed activity stays visible even when a search hides the thread.
    private var pendingApprovals: [TurnActivityApproval] {
        TurnActivity.approvalsForHomeList(TurnActivity.shared.approvals, hostId: host.id, listed: [])
    }

    private var runningTurns: [TurnActivityRun] {
        let waiting = Set(pendingApprovals.map(\.thread))
        return TurnActivity.shared.runs.filter { $0.hostId == host.id && !waiting.contains($0.thread) }
    }

    private var hasActivity: Bool {
        !pendingApprovals.isEmpty || !runningTurns.isEmpty
    }

    private var inactiveSessions: [AcpSessionInfo] {
        let active = Set(pendingApprovals.map(\.thread) + runningTurns.map(\.thread))
        return visibleSessions.filter {
            !active.contains(TurnThreadKey(hostId: host.id, engine: engine, sessionId: $0.sessionId))
        }
    }

    private var pinnedSessions: [AcpSessionInfo] {
        inactiveSessions.filter { pinnedIds.contains($0.sessionId) }
    }

    private var filterKey: String { "\(host.id.uuidString)/\(engine)" }

    private var savedFilters: [String: [String]] {
        (try? JSONDecoder().decode([String: [String]].self, from: savedFiltersData)) ?? [:]
    }

    private func setSavedFilter(_ value: String, saved: Bool) {
        var filters = savedFilters
        var current = filters[filterKey] ?? []
        if saved {
            guard !current.contains(value) else { return }
            current.append(value)
        } else {
            current.removeAll { $0 == value }
        }
        filters[filterKey] = current
        if let data = try? JSONEncoder().encode(filters) { savedFiltersData = data }
    }

    /// One group per working folder, the folder's leaf name as the title,
    /// sorted by the newest thread each folder holds.  A thread with no
    /// folder lands in "No Folder" rather than vanishing.
    private var folderGroups: [HomeFolderGroup] {
        let pinned = Set(pinnedIds)
        let unpinned = inactiveSessions.filter { !pinned.contains($0.sessionId) }
        // The bucket key is the whole path: two folders that end in the
        // same name are two folders, and merging them would file a thread
        // under a path it does not work in.
        var buckets: [String: (name: String, sessions: [AcpSessionInfo])] = [:]
        for session in unpinned {
            let path = session.cwd ?? ""
            let name = path.isEmpty ? "" : (path as NSString).lastPathComponent
            var bucket = buckets[path] ?? (name, [])
            bucket.sessions.append(session)
            buckets[path] = bucket
        }
        return buckets
            .map { path, bucket in
                HomeFolderGroup(
                    name: bucket.name.isEmpty ? "No Folder" : bucket.name,
                    path: path,
                    sessions: AcpSessionInfo.newestFirst(bucket.sessions)
                )
            }
            .sorted { lhs, rhs in
                let lhsDate = lhs.sessions.compactMap(\.updated).max() ?? .distantPast
                let rhsDate = rhs.sessions.compactMap(\.updated).max() ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.path < rhs.path
            }
    }

    /// The folder the file tree is rooted at.
    ///
    /// The open thread's own folder, so the files on screen are the ones the
    /// engine is working in.  A thread that names no folder falls back to
    /// the folder a new thread would work in.
    private var filesRoot: String {
        guard case .thread(let id, let selectionEngine) = selection else { return "" }
        // The tree starts where the open thread works, and the list holds one
        // engine's sessions:  another engine's thread with the same raw id is
        // a different thread, so its folder is not this thread's and the tree
        // opens at the host's own root rather than in the wrong place.
        let threadEngine = selectionEngine ?? engine
        guard threadEngine == engine,
              let session = model.sessions.first(where: { $0.sessionId == id }),
              let cwd = session.cwd,
              !cwd.isEmpty else { return "" }
        return cwd
    }

    /// Which engine's threads are listed.
    ///
    /// Every engine Clutch can run keeps a thread log, so the picker offers
    /// the ones this host actually has: the DeepSeek and MiniMax threads
    /// come from the dsh host, and the code engines keep their own.  A menu
    /// rather than a segmented control, because four engine names do not fit
    /// across a phone.
    private var engineBar: some View {
        HStack(spacing: 8) {
            if threadEngines.count > 1 {
                Menu {
                    ForEach(threadEngines, id: \.id) { descriptor in
                        Button {
                            selectEngine(descriptor.id)
                        } label: {
                            if descriptor.id == engine {
                                Label(descriptor.label, systemImage: "checkmark")
                            } else {
                                Text(descriptor.label)
                            }
                        }
                    }
                } label: {
                    // Primary throughout: the picked engine is the bar's
                    // subject, not a hint, and grey here reads as disabled.
                    HStack(spacing: 5) {
                        Image(systemName: "cpu")
                            .font(ClutchFont.micro)
                        Text(engineLabel)
                            .font(ClutchFont.captionStrong)
                        Image(systemName: "chevron.down")
                            .font(ClutchFont.sectionLabel)
                    }
                    .foregroundStyle(.primary)
                }
                .accessibilityLabel("Engine: \(engineLabel)")
            } else {
                Text(engineLabel)
                    .font(ClutchFont.captionStrong)
            }
            Spacer(minLength: 0)
            // The server picker sits beside the engine picker: both answer
            // "which threads am I looking at".
            HostSwitcher(
                host: host, store: HostStore.shared, compact: true, status: hostStatus,
                onCheckStatus: onCheckHost
            )
            Menu {
                Toggle(isOn: Binding(
                    get: { model.showArchived },
                    set: { show in Task { await model.setShowArchived(show) } }
                )) {
                    Label("Show Archived", systemImage: "archivebox")
                }
                let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                let filters = savedFilters[filterKey] ?? []
                if !filters.isEmpty {
                    Menu("Saved Filters") {
                        ForEach(filters, id: \.self) { filter in
                            Button(filter) { searchText = filter }
                        }
                    }
                }
                if !query.isEmpty {
                    Button(filters.contains(query) ? "Remove Saved Filter" : "Save Current Filter") {
                        setSavedFilter(query, saved: !filters.contains(query))
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(ClutchFont.captionStrong)
                    .foregroundStyle(.primary)
            }
            .clutchTapTarget()
            .accessibilityLabel("List Options")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.clutchSecondaryBackground.opacity(0.6))
    }

    /// Open a project thread, switching tools when it lives on another one.
    private func openProjectThread(_ engineID: String, _ session: AcpSessionInfo) {
        if engineID != engine, !engineID.isEmpty {
            selectEngine(engineID)
        }
        selection = .thread(session.sessionId, engine: engineID.isEmpty ? engine : engineID)
    }

    /// Start a thread on the chosen tool and file it in the project once it exists.
    private func startProjectThread(_ engineID: String, _ projectID: String) {
        pendingHostProjectID = projectID
        if engineID != engine, !engineID.isEmpty {
            selectEngine(engineID)
        }
        newThreadFolder = ""
        selection = .none
        startingModel = NewThreadModel(host: host, engine: engineID.isEmpty ? engine : engineID)
        isStartingThread = true
    }

    /// Show another engine's threads.
    ///
    /// The open thread is dropped, because a thread belongs to the engine
    /// that made it and another engine's transcript is a different thing.
    private func selectEngine(_ id: String) {
        guard id != engine else { return }
        engine = id
        model.engine = id
        // The engine the owner picked is remembered for this host, so the
        // list opens on it next time.
        EngineChoicePreferences.remember(id, for: host, scope: EngineChoicePreferences.threadsScope)
        searchText = ""
        rowPrompt = nil
        // The open thread is dropped, because a thread belongs to the engine
        // that made it and another engine's transcript is a different thing.
        selection = .none
        Task {
            async let catalogTask = refreshCatalog(for: id)
            await model.reloadForEngine()
            await catalogTask
        }
    }

    @MainActor
    private func refreshCatalog(for requestedEngine: String) async {
        catalogRequestGeneration += 1
        let ticket = catalogRequestGeneration
        let requestedHost = host
        let loaded = try? await EngineCatalogClient(host: requestedHost).fetch(engine: requestedEngine)
        guard !Task.isCancelled, ticket == catalogRequestGeneration,
              requestedHost.pairingKey == host.pairingKey,
              engine == requestedEngine else { return }
        if let loaded { catalog = loaded }
        isSettling = false
    }

    /// The engines on this host whose threads can be listed.
    private var threadEngines: [EngineDescriptor] {
        (catalog?.engines ?? []).filter { $0.available && $0.supportsThreads }
    }

    /// Every engine this host advertises, available or not.
    ///
    /// A link is validated against this rather than against the engines that
    /// can start a thread right now:  an engine whose binary is missing this
    /// morning is still an engine of this host, and an older link to one of
    /// its threads must not stop opening because of it.
    private var hostEngineIds: Set<String> {
        Set((catalog?.engines ?? []).map(\.id))
    }

    private var engineLabel: String {
        catalog?.descriptor(engine)?.label ?? EngineLabels.label(for: engine)
    }

    /// Opens the thread a link asked for.
    ///
    /// The link is taken rather than read, so the thread is opened once and
    /// not again by whatever surface happens to be on screen next.
    private func openPendingThread() {
        guard HostStore.shared.activeHost?.id == host.id || HostStore.shared.activeHost == nil,
              let pending = threadLinkRouter.pending, pending.hostId == nil || pending.hostId == host.id,
              let link = threadLinkRouter.take() else { return }
        // A link that names an engine this host does not offer is dropped
        // here rather than opened, because opening its id on the sidebar's
        // engine would open a different thread than the one it named.  A
        // link that names none is not refused:  it is an older link, and it
        // opens on the engine this surface is already showing.
        guard !link.isRefused(known: hostEngineIds) else { return }
        // A link that names an engine opens on that engine, so an approval
        // Muse raised opens Muse while the sidebar is still on MiniMax Code.
        // An older link names none, and it resolves to the engine this device
        // has seen activity for only when exactly one engine has it; when
        // none or several do, the sidebar's own engine stands rather than a
        // guess at which of them the link meant.
        let opened = ThreadLink.resolveEngine(
            named: link.engine,
            activityEngines: TurnActivity.shared.enginesWithActivity(
                hostId: host.id,
                sessionId: link.sessionId
            ),
            known: hostEngineIds
        )
        selection = .thread(link.sessionId, engine: opened)
    }

    /// Opens the approvals list a link asked for.
    ///
    /// The request is taken rather than read, so the list is opened once and
    /// not again by whatever surface happens to be on screen next.
    private func openPendingApprovals() {
        guard approvalsLinkRouter.take() else { return }
        selection = .approvals
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .live(let id, let selectionEngine):
            // The thread is running:  its engine session id does not exist
            // yet, so the running thread stands in for the thread view
            // until the turn ends and the id arrives.
            let threadEngine = selectionEngine ?? engine
            if let live = liveThreads[id] {
                LiveThreadView(host: host, engine: threadEngine, model: live)
                    .id("live|\(threadEngine)|\(id)")
            } else {
                // The turn is over and the thread has moved on, so the
                // scene still names a chat that is not running any more.
                ContentUnavailableView(
                    "This Thread Is Not Running",
                    systemImage: "text.bubble",
                    description: Text("Pick a thread from the list, or start one.")
                )
            }
        case .thread(let id, let selectionEngine):
            // Each thread gets its own view, so switching threads starts the
            // new one clean: the transcript, the plan and the pending
            // questions belong to the thread they were raised in.  A thread
            // tapped from Needs You or Running that the loaded pages do not
            // carry still opens: the load call needs only the id.
            //
            // The engine is the one the selection named, so a Muse approval
            // opens Muse while the sidebar stays where the owner left it.  The
            // view is keyed by the thread rather than by the raw id, because
            // two engines can number a session the same and those are two
            // threads.
            let threadEngine = selectionEngine ?? engine
            // The list is the sidebar engine's, so its entry is this thread's
            // only when the thread runs on that engine:  two engines number
            // their own sessions, and another engine's title and folder would
            // be the wrong thread's.
            let listed = threadEngine == engine
                ? model.sessions.first { $0.sessionId == id }
                : nil
            if let live = liveThreads[id] {
                // A thread that is still running is named by its chat, so
                // the running thread answers before the thread view does.
                LiveThreadView(host: host, engine: threadEngine, model: live)
                    .id("live|\(threadEngine)|\(id)")
            } else {
                let session = listed ?? AcpSessionInfo(sessionId: id)
                SessionThreadView(host: host, session: session, engine: threadEngine)
                    .id("\(threadEngine)|\(id)")
            }
        case .quickChat:
            #if os(iOS)
            ChatView(activeHost: host, store: HostStore.shared)
            #endif
        case .approvals:
            // The list the Live Activity and the Control Center action
            // open:  the approvals waiting on this host, each one a way
            // into the thread that has to answer it.
            ApprovalsView(host: host) { thread in
                selection = .thread(thread.sessionId, engine: thread.engine)
            }
        case .crons:
            CronsView(host: host)
                .id(WorkspaceHostIdentity(host))
        case .none:
            ContentUnavailableView(
                "Pick A Thread",
                systemImage: "text.bubble",
                description: Text("Pick a thread from the list, or start one.")
            )
        }
    }

    /// The load error, if the last attempt failed.
    private var failureText: String? {
        // While the catalog is still landing the failure may only be the
        // wrong engine for this host, so it is not reported yet.
        if isSettling { return nil }
        if case .failed(let message) = model.phase { return message }
        return nil
    }

    /// True only while the first fetch is still outstanding; a reload keeps the
    /// previous list on screen rather than dropping back to a spinner.
    private var isInitialLoad: Bool {
        if isSettling { return true }
        switch model.phase {
        case .idle, .loading: return true
        case .loaded, .failed: return false
        }
    }
}

/// Start a brand-new MiniMax Code thread from the phone.
///
/// The sidecar has no create endpoint: a thread comes into existence when the
/// first turn is sent, and the stream hands back the remote session id to
/// adopt.  This mirrors the Mac rail's New Thread button, which also only
/// resets local state and lets the first message create the session.
///
/// The sheet names the working folder before the first turn: a thread
/// created without one lands in the sidecar's `$HOME` default, and the ACP
/// bridge then refuses to resume it anywhere else.
struct NewThreadSheet: View {
    let host: ClutchHost
    /// The engine the new thread runs on.
    let engine: String
    /// The folder the first turn works in, preselected by the caller (a
    /// folder section's "New Thread Here" button) or chosen in the sheet.
    @State private var workingFolder: String = ""
    /// The folder the sheet was opened with; folded into `workingFolder` on
    /// appear so a caller that preselects also sees it as chosen.
    private let initialFolder: String
    /// Folders the caller already knows, such as the host's threads' working
    /// folders, offered as recents when the owner picked none yet.
    private let seedFolders: [String]

    @Environment(\.dismiss) private var dismiss
    @State private var model: NewThreadModel
    /// The attachment the owner has open for preview.
    @StateObject private var previewSession = AttachmentPreviewSession()
    @State private var showMuseSignIn = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var showAttachMenu = false
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var isDropTargeted = false
    @State private var isShowingFolderPicker = false
    @State private var recentFolders: [String] = []
    @State private var showPathEditor = false
    @State private var pathDraft = ""
    @State private var catalog: EngineCatalog?
    @State private var selectedModelId: String?
    @State private var selectedEffort: String?
    @State private var selectedPreset: ThreadRolePreset?
    @AppStorage(RolePresetPreferences.storageKey) private var rolePresetJSON = ""
    @AppStorage(ModelVisibilityPreferences.storageKey) private var modelVisibilityJSON = ""

    init(
        host: ClutchHost,
        engine: String = "mcode",
        initialFolder: String = "",
        initialDraft: String = "",
        seedFolders: [String] = [],
        model: NewThreadModel? = nil,
        onCreated: @escaping (AcpSessionInfo) -> Void,
        onStarted: ((String) -> Void)? = nil
    ) {
        self.host = host
        self.engine = engine
        self.initialFolder = initialFolder
        self.seedFolders = seedFolders
        // The caller may hand in the model it already owns, so the turn
        // keeps running when the sheet goes away.  A model this sheet
        // builds is its own, and only that one starts with a draft.
        let threadModel: NewThreadModel
        if let model {
            threadModel = model
        } else {
            let fresh = NewThreadModel(host: host, engine: engine)
            fresh.draft = initialDraft
            threadModel = fresh
        }
        threadModel.onCreated = onCreated
        threadModel.onStarted = onStarted
        _model = State(initialValue: threadModel)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text("Send the first message to start a thread.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)

                workingFolderRow

                if let error = model.errorText {
                    ClutchErrorBanner(
                        state: ClutchErrorBannerState(severity: .error, message: error)
                    )
                    if engine == "muse", EngineAuthenticationAttempt.isRequired(error) {
                        Button("Sign In To Muse") { showMuseSignIn = true }
                            .buttonStyle(.borderedProminent)
                    }
                }

                // The engine is blocked on this request until the answer
                // goes back, so it is held on screen.
                if let request = model.pendingPermission {
                    PermissionCard(
                        request: request,
                        queuedCount: max(model.pendingPermissions.count - 1, 0),
                        canAnswer: model.canAnswerPermissions,
                        answerFailures: model.permissionAnswerFailures,
                        staleAnswers: model.permissionStaleAnswers
                    ) { answer in
                        model.answerPermission(answer)
                    }
                }
                if !model.plan.isEmpty {
                    PlanPanel(entries: model.plan)
                }

                if !model.attachments.isEmpty {
                    attachmentStrip
                }
                modelBar
                if let resolution = presetResolution {
                    Text(resolution.explanation)
                        .font(.caption)
                        .foregroundStyle(resolution.canSend ? Color.secondary : ClutchColor.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("clutch-role-resolution")
                }
                HStack(alignment: .bottom, spacing: 8) {
                    // One attach control: photo, file, and paste share a
                    // sheet, so the field keeps its width on a phone.
                    Button {
                        showAttachMenu = true
                    } label: {
                        Image(systemName: "paperclip")
                            .font(.title3)
                            .foregroundStyle(Color.secondary)
                    }
                    .clutchTapTarget()
                    .disabled(model.isSending)
                    .accessibilityLabel("Attach Image Or File")
                    TextField("Message", text: $model.draft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...6)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.clutchSecondaryBackground)
                        .clipShape(RoundedRectangle(cornerRadius: ClutchRadius.composer))
                        .disabled(model.isSending)
                    if model.isSending {
                        Button {
                            model.stop()
                        } label: {
                            Image(systemName: "stop.circle.fill")
                                .font(.title2)
                                .foregroundStyle(ClutchColor.danger)
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("Stop")
                    } else {
                        Button {
                            model.send(preset: presetResolution)
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title2)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || model.isSending || presetResolution?.canSend == false)
                        .accessibilityLabel("Send Message")
                    }
                }
                // The paste command is macOS-only; on iOS the paste button
                // reads the clipboard instead.
                #if os(macOS)
                .onPasteCommand(of: [.image, .fileURL], perform: handlePasteProviders)
                #endif
                .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
                    handlePasteProviders(providers)
                    return !providers.isEmpty
                }
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: ClutchRadius.composer)
                            .stroke(Color.accentColor, lineWidth: 2)
                    }
                }
                .fileImporter(
                    isPresented: $showFilePicker,
                    allowedContentTypes: [.data],
                    allowsMultipleSelection: true
                ) { result in
                    if case .success(let urls) = result {
                        let outcome = AttachmentPaste.outcomeForFileURLs(urls)
                        Task { @MainActor in applyOutcome(outcome) }
                    }
                }
                .confirmationDialog("Attach", isPresented: $showAttachMenu, titleVisibility: .hidden) {
                    // The pickers open after the dialog dismisses:
                    // presenting synchronously from the action can drop the
                    // second presentation while the dismissal is in flight.
                    Button("Choose Photo") { DispatchQueue.main.async { showPhotoPicker = true } }
                    Button("Choose File") { DispatchQueue.main.async { showFilePicker = true } }
                    Button("Paste Image Or File") { Task { await pasteClipboard() } }
                    Button("Cancel", role: .cancel) {}
                }
                .photosPicker(
                    isPresented: $showPhotoPicker,
                    selection: $pickedPhoto,
                    matching: .images,
                    photoLibrary: .shared()
                )
                .onChange(of: pickedPhoto) { _, item in
                    guard let item else { return }
                    pickedPhoto = nil
                    Task { await loadAttachment(item) }
                }

                if let reply = model.reply {
                    Text(reply)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clutchCard(padding: ClutchSpacing.cozy)
                }

                Spacer(minLength: 0)
            }
            .padding(16)
            .navigationTitle("New Thread")
            #if os(iOS)
            .modifier(NewThreadPermissionReview())
            #endif
            .onReceive(NotificationCenter.default.publisher(for: PermissionReviewSettlement.notification)) { note in
                guard let settlement = note.object as? PermissionReviewSettlement,
                      settlement.hostId == host.id, settlement.chatId == model.chatId else { return }
                model.pendingPermissions.acknowledge(requestId: settlement.requestId)
            }
            .sheet(isPresented: $showMuseSignIn) {
                EngineSignInView(host: host) { model.errorText = nil }
            }
            .sheet(isPresented: $isShowingFolderPicker) {
                FolderPickerView(host: host, root: "") { chosen in
                    workingFolder = chosen
                    RecentFolderStore.add(chosen, forHost: host.id)
                    recentFolders = RecentFolderStore.recent(forHost: host.id)
                }
            }
            .onAppear {
                if workingFolder.isEmpty && !initialFolder.isEmpty {
                    workingFolder = initialFolder
                }
                RecentFolderStore.seed(seedFolders, forHost: host.id)
                recentFolders = RecentFolderStore.recent(forHost: host.id)
                // The folder lives on the model, since send() reads it there;
                // the sheet's own state is just what the menu edits.
                model.workingFolder = workingFolder
                model.modelId = selectedModelId
                model.effort = selectedEffort
            }
            .task {
                await loadCatalog()
            }
            .onChange(of: workingFolder) { _, folder in
                model.workingFolder = folder
            }
            .onChange(of: selectedModelId) { _, id in
                model.modelId = id
            }
            .onChange(of: selectedEffort) { _, effort in
                model.effort = effort
            }
            .onDisappear {
                // A sheet that goes away mid-turn leaves the engine running
                // with nobody on screen to stop it, so the turn is stopped
                // with the sheet — unless the thread took the turn with it,
                // which is what the optimistic dismissal does.
                if !model.handedOff { model.stop() }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    /// The engine and model the first turn will run on, above the field so
    /// they are on screen while the prompt is typed.  The thread view shows
    /// the same bar, so a model picked here is the model the thread opens
    /// with.
    private var modelBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                    .font(ClutchFont.micro)
                Text(engineLabel)
                    .font(ClutchFont.captionStrong)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.clutchSecondaryBackground, in: Capsule())
            .accessibilityLabel("Engine: \(engineLabel)")

            Picker("Role Preset", selection: $selectedPreset) {
                Text("No Preset").tag(nil as ThreadRolePreset?)
                ForEach(ThreadRolePreset.allCases) { preset in
                    Text(preset.label).tag(Optional(preset))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .disabled(catalog == nil)
            .accessibilityLabel("Role Preset")
            .accessibilityIdentifier("clutch-role-preset")

            Menu {
                if models.isEmpty {
                    Text("Not reported")
                } else {
                    Button("Default Model") { setNextModel(nil) }
                    ForEach(modelsForPicker) { entry in
                        Button {
                            setNextModel(entry.id)
                        } label: {
                            if entry.id == nextModel {
                                Label(entry.displayLabel, systemImage: "checkmark")
                            } else {
                                Text(entry.displayLabel)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(modelLabel)
                        .font(ClutchFont.captionStrong)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(ClutchFont.microStrong)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.clutchSecondaryBackground, in: Capsule())
            }
            .disabled(models.isEmpty)
            .accessibilityLabel("Model: \(modelLabel)")

            if !effortLevels.isEmpty {
                Menu {
                    Button(selectedPreset?.remembersOverrides == true ? "Use Preset Effort" : "Use Default Effort") {
                        setNextEffort(nil)
                    }
                    ForEach(effortLevels, id: \.self) { level in
                        Button {
                            setNextEffort(level)
                        } label: {
                            if level == nextEffort {
                                Label(level.capitalized, systemImage: "checkmark")
                            } else {
                                Text(level.capitalized)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "gauge.with.dots.needle.50percent")
                            .font(ClutchFont.micro)
                        Text((nextEffort ?? "default").capitalized)
                            .font(ClutchFont.captionStrong)
                        Image(systemName: "chevron.down")
                            .font(ClutchFont.microStrong)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.clutchSecondaryBackground, in: Capsule())
                }
                .accessibilityLabel("Effort: \((nextEffort ?? "default").capitalized)")
            }

            Spacer(minLength: 0)
        }
    }

    /// The engine's models, as the catalog published them.
    private var models: [EngineModel] {
        catalog?.descriptor(engine)?.models ?? []
    }

    private var modelsForPicker: [EngineModel] {
        guard selectedPreset?.remembersOverrides == true else { return models }
        return ModelVisibilityPreferences.visibleModels(
            all: models, engineID: engine, hostKey: host.id.uuidString, preferencesJSON: modelVisibilityJSON
        )
    }

    private var effortLevels: [String] {
        let descriptor = catalog?.descriptor(engine)
        return (selectedPreset?.remembersOverrides == true ? descriptor?.advertisedEffortLevels : descriptor?.effortLevels) ?? []
    }

    private var engineLabel: String {
        catalog?.descriptor(engine)?.label ?? EngineLabels.label(for: engine)
    }

    /// What the model picker shows: the picked model, a plain "Default"
    /// when none is picked (the turn runs on the sidecar's own default,
    /// which the catalog order cannot name), or an honest "Not reported"
    /// when the host published nothing — never an invented name.
    private var modelLabel: String {
        if let id = nextModel,
           let found = catalog?.model(engineId: engine, modelId: id) {
            return found.displayLabel
        }
        if !models.isEmpty {
            return "Default"
        }
        return "Not reported"
    }

    /// Loads the catalog so the bar shows what this host really offers.  A
    /// failure falls back to what the host published last; the thread still
    /// works either way, on the sidecar's default.
    @MainActor
    private func loadCatalog() async {
        let client = EngineCatalogClient(host: host)
        if let loaded = try? await client.fetch(engine: engine) {
            catalog = loaded
        } else if let last = await client.lastKnownCatalog() {
            catalog = last
        }
    }

    private var presetResolution: RolePresetResolution? {
        RolePresetPreferences.resolve(
            selectedPreset, descriptor: catalog?.descriptor(engine),
            engineID: engine, hostKey: host.id.uuidString,
            preferencesJSON: rolePresetJSON, visibilityJSON: modelVisibilityJSON,
            requiresImages: !model.attachments.isEmpty
        )
    }

    private var nextModel: String? {
        if let presetResolution { return presetResolution.modelId }
        return selectedModelId
    }

    private var nextEffort: String? {
        if let presetResolution { return presetResolution.effort }
        return selectedEffort
    }

    private func setNextModel(_ id: String?) {
        if !rememberPresetChange({ choice in
            choice.modelId = id
            choice.keepSessionModel = id == nil
        }) {
            selectedModelId = id
            model.modelId = id
        }
    }

    private func setNextEffort(_ effort: String?) {
        if !rememberPresetChange({ $0.effort = effort }) {
            selectedEffort = effort
            model.effort = effort
        }
    }

    private func rememberPresetChange(_ edit: (inout RolePresetChoice) -> Void) -> Bool {
        guard let preset = selectedPreset, preset.remembersOverrides else {
            selectedPreset = nil
            return false
        }
        rolePresetJSON = RolePresetPreferences.updating(
            preset: preset, engineID: engine, hostKey: host.id.uuidString, preferencesJSON: rolePresetJSON, edit
        )
        return true
    }

    /// The folder the first turn will run in: recents, browse, or the
    /// caller's preselection.  Empty deliberately means the sidecar's own
    /// default — the label says that out loud rather than hiding it.
    @ViewBuilder
    private var workingFolderRow: some View {
        Menu {
            Button {
                workingFolder = ""
            } label: {
                Label("Default (Home Directory)", systemImage: workingFolder.isEmpty ? "checkmark" : "house")
            }
            ForEach(recentFolders, id: \.self) { folder in
                Button {
                    workingFolder = folder
                } label: {
                    Label(folder, systemImage: workingFolder == folder ? "checkmark" : "folder")
                }
            }
            Button {
                isShowingFolderPicker = true
            } label: {
                Label("Browse…", systemImage: "folder.badge.plus")
            }
            Button {
                pathDraft = workingFolder
                showPathEditor = true
            } label: {
                Label("Enter Path…", systemImage: "pencil")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(ClutchFont.caption)
                    .foregroundStyle(.secondary)
                Text(workingFolder.isEmpty
                        ? "Working Folder: Default (Home Directory)"
                        : "Working In \((workingFolder as NSString).lastPathComponent)")
                    .font(ClutchFont.captionStrong)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(ClutchFont.sectionLabel)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.clutchSecondaryBackground, in: Capsule())
        }
        .accessibilityLabel("Working Folder")
        .alert("Working Folder", isPresented: $showPathEditor) {
            TextField("Absolute Path", text: $pathDraft)
#if os(iOS)
                .autocapitalization(.none)
#endif
                .autocorrectionDisabled()
            Button("Use Folder") { useTypedPath() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Type the folder on the host, starting with a slash — for example /mnt/fleet-extra/Code/Clutch.")
        }
    }

    /// Takes a typed folder path: browsing starts at the sidecar's home
    /// directory and cannot climb out of it, so a folder anywhere else —
    /// `/mnt` on a server, for example — is typed, not browsed to.
    private func useTypedPath() {
        let trimmed = pathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.hasPrefix("/") else {
            model.errorText = "Type an absolute folder path, starting with a slash."
            return
        }
        model.errorText = nil
        workingFolder = trimmed
        RecentFolderStore.add(trimmed, forHost: host.id)
        recentFolders = RecentFolderStore.recent(forHost: host.id)
    }

    /// The images waiting on the first turn, each removable.
    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.attachments) { attachment in
                    HStack(spacing: 4) {
                        AttachmentThumbnail(attachment: attachment)
                        VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                            Text(attachment.displayName)
                                .font(ClutchFont.micro)
                                .lineLimit(1)
                            if let note = AttachmentPreview.presentation(for: attachment).note {
                                Text(note)
                                    .font(ClutchFont.micro)
                                    .foregroundStyle(ClutchColor.warning)
                            }
                        }
                        AttachmentOpenButton(attachment: attachment) {
                            previewSession.open(attachment)
                        }
                        Button {
                            model.attachments.removeAll { $0.id == attachment.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(ClutchFont.micro)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .clutchFocusRing()
                        .clutchTapTarget()
                        .accessibilityLabel("Remove \(attachment.displayName)")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.clutchSecondaryBackground, in: Capsule())
                }
            }
        }
        .attachmentPreview(previewSession)
    }

    /// Take providers from a paste command or a drop.
    private func handlePasteProviders(_ providers: [NSItemProvider]) {
        Task {
            let outcome = await AttachmentPaste.outcomeForProviders(providers)
            await MainActor.run { applyOutcome(outcome) }
        }
    }

    /// Paste whatever the clipboard holds: screenshots and copied photos
    /// attach as images, copied files attach or inline by type.
    private func pasteClipboard() async {
        let outcome = await AttachmentPaste.pasteFromClipboard()
        await MainActor.run { applyOutcome(outcome) }
    }

    /// Fold a paste, drop, or pick into the composer: images join the first
    /// turn, text files splice into the draft, failures say so out loud.
    @MainActor
    private func applyOutcome(_ outcome: PasteOutcome) {
        if !outcome.images.isEmpty {
            model.attachments.append(contentsOf: outcome.images)
        }
        for insert in outcome.textInserts {
            if model.draft.isEmpty {
                model.draft = insert
            } else {
                model.draft += "\n\n" + insert
            }
        }
        if !outcome.errors.isEmpty {
            model.errorText = outcome.errors.joined(separator: " ")
        } else if !outcome.images.isEmpty || !outcome.textInserts.isEmpty {
            model.errorText = nil
        }
    }

    /// Read a picked photo into an attachment.
    private func loadAttachment(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            await MainActor.run { model.errorText = "Could not read that photo." }
            return
        }
        let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "png"
        let outcome: PasteOutcome
        switch AttachmentPaste.fate(data: data, name: "attachment.\(ext)") {
        case .image(let attachment):
            outcome = PasteOutcome(images: [attachment])
        case .text(let insert):
            outcome = PasteOutcome(textInserts: [insert])
        case .rejected(let message):
            outcome = PasteOutcome(errors: [message])
        }
        await MainActor.run { applyOutcome(outcome) }
    }
}

/// Sends the opening turn with no session id, then reports the session the
/// sidecar created so the sidebar can adopt and select it.
struct ClutchThreadHandoffSheet: View {
    var sourceHost: ClutchHost
    var hosts: [ClutchHost]
    var sourceEngine: String
    var sourceFolder: String?
    var entries: [ClutchHandoffMessage]
    var mode: ClutchHandoffMode
    var onCreated: (ClutchHost, String, AcpSessionInfo) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var destinationID: UUID?
    @State private var engineID: String?
    @State private var catalog: EngineCatalog?
    @State private var issue: String?
    @State private var isLoading = false
    @State private var request = UUID()
    @State private var selectedMessages: Set<String> = []
    @State private var summary = ""
    @State private var draft: Draft?

    private var destinations: [ClutchHost] {
        [sourceHost] + hosts.filter { $0.id != sourceHost.id }
    }

    private var destination: ClutchHost {
        destinations.first { $0.id == destinationID } ?? sourceHost
    }

    private var engines: [EngineDescriptor] {
        (catalog?.engines ?? []).filter { engine in
            guard engine.available && engine.supportsThreads else { return false }
            if mode == .fork { return engine.id == sourceEngine }
            return engine.id != sourceEngine || destination.id != sourceHost.id
        }
    }

    private var candidates: [ClutchHandoffMessage] {
        Array(entries.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.suffix(8))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Destination") {
                    if mode == .handoff && destinations.count > 1 {
                        Picker("Host", selection: $destinationID) {
                            ForEach(destinations) { host in
                                Text(host.name).tag(Optional(host.id))
                            }
                        }
                        .pickerStyle(.menu)
                    } else {
                        LabeledContent("Host", value: destination.name)
                    }
                    if isLoading {
                        ProgressView("Checking Available Engines…")
                    } else if let issue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                        Button("Retry") { request = UUID() }
                    } else if engines.isEmpty {
                        Text(mode == .fork ? "This engine cannot start a thread on the selected host." : "Choose a host with another available coding engine.")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Engine", selection: $engineID) {
                            Text("Choose an Engine").tag(nil as String?)
                            ForEach(engines) { engine in
                                Text(engine.label).tag(Optional(engine.id))
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    if mode == .fork {
                        Text("Opens a new thread using the text you choose below.")
                            .font(ClutchFont.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Context To Include") {
                    TextField("Write a Summary", text: $summary, axis: .vertical)
                        .lineLimit(2...5)
                    ForEach(candidates) { message in
                        Toggle(isOn: selection(for: message.id)) {
                            VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                                Text(message.role)
                                    .font(ClutchFont.captionStrong)
                                Text(message.excerpt)
                                    .font(ClutchFont.caption)
                                    .lineLimit(5)
                            }
                            .padding(.vertical, ClutchSpacing.hair)
                        }
                    }
                    Text("The next screen shows the complete draft before you send it.")
                        .font(ClutchFont.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(mode == .handoff ? "Continue With Another Engine" : "Fork As New Thread")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Review Draft") { reviewDraft() }
                        .disabled(engineID == nil || isLoading)
                }
            }
            .task(id: LoadKey(host: destination.id, request: request)) {
                await loadCatalog(for: destination)
            }
            .onAppear {
                if destinationID == nil { destinationID = sourceHost.id }
            }
            .sheet(item: $draft) { selected in
                NewThreadSheet(
                    host: selected.host,
                    engine: selected.engine,
                    initialFolder: selected.folder,
                    initialDraft: selected.text,
                    onCreated: { session in
                        draft = nil
                        dismiss()
                        onCreated(selected.host, selected.engine, session)
                    }
                )
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 440, idealHeight: 560)
        #endif
    }

    private func selection(for id: String) -> Binding<Bool> {
        Binding(
            get: { selectedMessages.contains(id) },
            set: { enabled in
                if enabled {
                    selectedMessages.insert(id)
                } else {
                    selectedMessages.remove(id)
                }
            }
        )
    }

    private func loadCatalog(for host: ClutchHost) async {
        catalog = nil
        engineID = nil
        issue = nil
        isLoading = true
        do {
            let catalog = try await EngineCatalogClient(host: host).fetch()
            guard !Task.isCancelled, destination.id == host.id else { return }
            self.catalog = catalog
            if engines.count == 1 { engineID = engines.first?.id }
            isLoading = false
        } catch {
            guard !Task.isCancelled, destination.id == host.id else { return }
            issue = "Could Not Check Engines On \(host.name)"
            isLoading = false
        }
    }

    private func reviewDraft() {
        guard let engineID, engines.contains(where: { $0.id == engineID }) else { return }
        let notes = String(summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000))
        let messages = candidates
            .filter { selectedMessages.contains($0.id) }
            .map { "\($0.role)\n\($0.excerpt)" }
        let text = ([notes] + messages).filter { !$0.isEmpty }.joined(separator: "\n\n")
        draft = Draft(
            host: destination, engine: engineID,
            folder: destination.id == sourceHost.id ? sourceFolder ?? "" : "",
            text: text
        )
    }

    private struct LoadKey: Hashable {
        var host: UUID
        var request: UUID
    }

    private struct Draft: Identifiable {
        let id = UUID()
        var host: ClutchHost
        var engine: String
        var folder: String
        var text: String
    }
}

struct ClutchHandoffMessage: Identifiable {
    var id: String
    var role: String
    var text: String

    var excerpt: String { String(text.prefix(2_000)) }
}

enum ClutchHandoffMode: String, Identifiable {
    case handoff
    case fork

    var id: String { rawValue }
}

/// One turn of a thread:  the owner's words and the engine's answer.
///
/// The answer arrives a piece at a time, so the turn changes while the
/// owner watches it.
struct NewThreadTurn: Identifiable, Equatable {
    let id: UUID
    /// The owner's words.
    let prompt: String
    /// The engine's answer, as it arrived.
    var reply: String = ""
    /// True while the turn is still running.
    var isRunning: Bool = true

    init(id: UUID = UUID(), prompt: String) {
        self.id = id
        self.prompt = prompt
    }
}

@MainActor
@Observable
final class NewThreadModel {
    private let host: ClutchHost
    /// The engine the new thread runs on.
    private let engine: String
    /// How a turn is streamed, so a test can drive the events.
    private let streamTurn: (ChatSessionClient, String) -> AsyncThrowingStream<ChatStreamEvent, Error>

    /// Called when the sidecar has the thread, with the chat it runs in.
    ///
    /// The thread exists from that moment on, so the sheet can go and the
    /// thread can take the screen while the first turn is still running.
    var onStarted: ((String) -> Void)?
    /// Called when the engine's own session id is known, which is the
    /// moment the thread can be opened as a thread.
    var onCreated: ((AcpSessionInfo) -> Void)?

    var draft = ""
    var errorText: String?
    var isSending = false
    /// The working folder the first turn runs in; empty means the sidecar's
    /// home-directory default, which the ACP bridge then pins the thread to.
    var workingFolder: String = ""
    /// The model the owner picked for the first turn; nil sends the
    /// sidecar's default, the way an untouched thread keeps its own.
    var modelId: String?
    /// The reasoning effort the owner picked; nil sends the default.
    var effort: String?
    /// The sidecar chat id the first turn created; the permission answer
    /// rides on it, so the card is unanswerable until it exists.
    var chatId: String?
    var canAnswerPermissions: Bool { chatId != nil }
    private var sendTask: Task<Void, Never>?
    private var sendID = UUID()
    /// Images attached to the first turn, the way the thread surface
    /// attaches files to a message.
    var attachments: [ChatAttachment] = []
    /// The permission requests the engine is waiting on, oldest first.
    ///
    /// The engine asks one question at a time, but a second request can land
    /// before the first is answered, so the queue keeps the earlier one on
    /// screen instead of dropping it behind the newer card.
    var pendingPermissions = PermissionRequests()
    /// How many answers did not reach the engine.
    ///
    /// The card offers the request again when this count moves, so a failed
    /// answer never leaves the card disabled for good.
    var permissionAnswerFailures = 0
    /// How many answers were dropped because the request they named was no
    /// longer the one on screen.
    var permissionStaleAnswers = 0

    /// The request on screen.
    var pendingPermission: AcpPermissionRequest? { pendingPermissions.first }
    /// The engine's execution plan, as it last reported it.
    var plan: [AcpPlanEntry] = []
    /// The turn that is running now.
    var runningTurn: NewThreadTurn?
    /// The turns that are done, oldest first.
    var finishedTurns: [NewThreadTurn] = []
    /// The engine's own session id, once the sidecar reports it.
    ///
    /// It only exists once a turn ends:  the sidecar names the chat a turn
    /// runs in from the start and the engine's session id at the end.
    private(set) var remoteSessionId: String?
    /// True once the thread was handed to the thread surface.
    ///
    /// A handed-off turn belongs to the thread, so the sheet's teardown
    /// leaves it running instead of stopping it with the sheet.
    var handedOff = false
    /// The message the owner typed while a turn was running.
    ///
    /// The engine takes one turn at a time, so the message waits here and
    /// goes out on the same chat as soon as the running turn ends.
    var queuedPrompt: String?
    /// True once the owner stopped the running turn.
    var wasStopped = false

    /// Every turn of the thread, oldest first.
    var turns: [NewThreadTurn] {
        finishedTurns + (runningTurn.map { [$0] } ?? [])
    }

    /// The answer of the turn on screen, if it has said anything yet.
    var reply: String? {
        let text = runningTurn?.reply ?? finishedTurns.last?.reply ?? ""
        return text.isEmpty ? nil : text
    }

    init(
        host: ClutchHost,
        engine: String = "mcode",
        streamTurn: @escaping (ChatSessionClient, String) -> AsyncThrowingStream<ChatStreamEvent, Error> = {
            $0.stream(prompt: $1)
        }
    ) {
        self.host = host
        self.engine = engine
        self.streamTurn = streamTurn
    }

    /// Answer the permission request the engine is waiting on.
    ///
    /// The answer goes to the sidecar, which hands it to the engine.
    func answerPermission(_ answer: AcpPermissionAnswer) {
        guard let request = pendingPermissions.first, let chatId else { return }
        // The request the owner was answering can turn over while they
        // confirm it.  An answer for a request that is no longer the one on
        // screen is dropped, so it cannot approve whatever replaced it.
        guard request.accepts(answer) else {
            permissionStaleAnswers += 1
            return
        }
        Task {
            let answered = await ChatSessionClient.answerPermission(
                host: host,
                sessionId: chatId,
                requestId: answer.requestId,
                optionId: answer.optionId
            )
            if answered {
                // The card only goes away once the answer is on its way, so a
                // failed answer can be tried again.
                //
                // The card that goes is the card the answer named:  the
                // request id says which one it is, so the card on screen
                // and the card the owner answered can never be different by
                // accident.
                pendingPermissions.acknowledge(requestId: answer.requestId)
            } else {
                errorText = "The permission answer did not reach the engine."
                permissionAnswerFailures += 1
            }
        }
    }

    /// Sends the first turn, which is the one that creates the thread.
    func send(preset: RolePresetResolution? = nil) {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isSending, preset?.canSend != false else { return }
        errorText = nil
        wasStopped = false
        chatId = nil
        isSending = true
        sendID = UUID()
        // The words are in the turn now, so the composer is free;  a turn
        // that never starts gives them back.
        draft = ""
        let images = attachments
        attachments = []
        runTurn(
            prompt: prompt,
            chat: nil,
            model: (preset.map(\.modelId) ?? modelId) ?? "",
            effort: preset.map(\.effort) ?? effort,
            cwd: workingFolder.isEmpty ? nil : workingFolder,
            images: images
        )
    }

    /// Runs the next turn of this thread, on the chat the first one created.
    ///
    /// The chat id is what keeps the engine on the same thread:  a new chat
    /// would start a new conversation.
    func continueTurn(prompt: String) {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending, let chatId else { return }
        errorText = nil
        wasStopped = false
        isSending = true
        sendID = UUID()
        runTurn(
            prompt: text,
            chat: chatId,
            model: modelId ?? "",
            effort: effort,
            cwd: workingFolder.isEmpty ? nil : workingFolder,
            images: []
        )
    }

    /// Holds a message the owner typed while a turn was running.
    ///
    /// The engine takes one turn at a time, so the message waits here and
    /// goes out on the same chat as soon as the running turn ends.
    func queue(_ prompt: String) {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        queuedPrompt = text
    }

    /// Runs one turn of this thread.
    ///
    /// The first turn creates the thread, so it goes out without a chat id;
    /// a later turn rides the chat the first one created, which is what
    /// keeps the engine on the same thread.
    private func runTurn(
        prompt: String,
        chat: String?,
        model: String,
        effort: String?,
        cwd: String?,
        images: [ChatAttachment]
    ) {
        let client = ChatSessionClient(
            host: host,
            model: model,
            sessionId: chat,
            relayReceiverUid: "",
            engine: engine,
            // The chosen folder rides on the turn: without it the sidecar
            // defaults to the home directory and the thread is stuck there.
            cwd: cwd,
            effort: effort,
            museOptions: engine == "muse" ? MuseLaunchPreferences.options(for: host) : nil,
            contextPolicy: engine == "muse" ? MuseContextPreferences.policy(for: host) : nil,
            images: images
        )
        let id = sendID
        let turn = NewThreadTurn(prompt: prompt)
        let turnID = turn.id
        runningTurn = turn
        sendTask = Task {
            var remote: String?
            var metrics: AcpTurnMetrics?
            var didStart = false
            do {
                for try await event in self.streamTurn(client, prompt) {
                    guard !Task.isCancelled, sendID == id else { return }
                    switch event {
                    case .capabilities:
                        break
                    case .started(let startedId, _):
                        didStart = true
                        self.chatId = startedId
                        // The thread exists now, so the sheet can go and the
                        // thread takes the screen.  The turn belongs to the
                        // thread from here on, and the sheet's teardown must
                        // leave it running.
                        self.handedOff = self.onStarted != nil
                        self.onStarted?(startedId)
                    case .message(let chunk):
                        self.appendReply(chunk)
                    case .thought, .tool:
                        break
                    case .permission(let request):
                        // The engine is blocked on this request until the
                        // answer goes back, so it is held on screen and the
                        // owner is woken for it.
                        // A request that has already been answered has no
                        // card to answer, so it raises no notification.  A
                        // request that is already on screen still has its
                        // card and still has the engine blocked on it, so
                        // the owner is woken for it again.
                        guard pendingPermissions.arrive(request).leavesACardToAnswer else { break }
                        TurnNotifier.permissionRequest(
                            threadTitle: "New Thread",
                            payload: PermissionNotificationPayload.make(
                                hostId: host.id,
                                sessionId: chatId,
                                engine: engine,
                                requestId: request.requestId,
                                denyOptionId: request.denyOptionId
                            )
                        )
                    case .plan(let entries):
                        plan = entries
                    case .turnMetrics(let report):
                        metrics = report
                    case .done(let stop, _, let remoteSession):
                        let completed = stop == "endTurn" || stop == "end_turn"
                        if !completed { metrics = nil }
                        if let remoteSession { remote = remoteSession }
                        if stop != "cancelled" {
                            TurnNotifier.turnFinished(
                                threadTitle: "New Thread", failed: !completed,
                                payload: TurnNotificationPayload.make(hostId: host.id, sessionId: remote, engine: engine)
                            )
                        }
                        pendingPermissions.clearAll()
                        // The folder worked, so the next New Thread starts here.
                        RecentFolderStore.add(workingFolder, forHost: host.id)
                    case .usage:
                        break // live usage strip is Mac-only
                    case .contextControls:
                        break // compaction controls are shown on the Mac workspace
                    case .failed(let message):
                        errorText = message
                        ErrorReporting.turnFailed(engine: engine, message: message)
                        pendingPermissions.clearAll()
                    }
                }
            } catch {
                // A stopped turn is not a failure: the owner asked for it,
                // so the sheet says nothing about it.
                if !Task.isCancelled, sendID == id {
                    errorText = error.localizedDescription
                    ErrorReporting.turnTransportFailed(engine: engine, error: error)
                }
            }
            guard !Task.isCancelled, sendID == id else { return }
            sendTask = nil
            isSending = false
            self.finishRunningTurn()
            if let remote { self.remoteSessionId = remote }
            guard didStart else {
                // The host refused the thread, so the owner's words go back
                // to the composer:  a refused turn must not eat the message
                // it refused.
                draft = prompt
                finishedTurns.removeAll { $0.id == turnID }
                return
            }
            if let remoteSessionId, let metrics {
                // The turn is a finished turn this device watched, so it
                // belongs in the usage ledger too.
                TurnUsageLedger.record(TurnUsageRecord(
                    hostKey: host.id.uuidString,
                    engine: engine,
                    sessionId: remoteSessionId,
                    promptId: turnID.uuidString,
                    recordedAt: Date(),
                    metrics: metrics
                ))
            }
            // A message the owner typed while the turn ran goes out now, on
            // the same chat, so the thread keeps going instead of waiting
            // for the thread view to open.
            if let queued = queuedPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !queued.isEmpty {
                queuedPrompt = nil
                self.continueTurn(prompt: queued)
                return
            }
            // Only adopt once the engine has actually minted an id, otherwise
            // the sidebar would select a row that does not exist.
            if let remoteSessionId {
                self.onCreated?(AcpSessionInfo(
                    sessionId: remoteSessionId,
                    cwd: workingFolder.isEmpty ? nil : workingFolder,
                    initialTurnMetrics: metrics
                ))
            } else if errorText == nil, !wasStopped {
                // The turn started but the engine never minted a session id,
                // so this thread can never be opened as a persisted engine
                // session.  The words are still on screen in the live
                // transcript, and the owner is told why, so the prompt is
                // never silently lost.  A turn the engine named a reason for
                // keeps that reason, and a turn the owner stopped is not a
                // failure at all.
                errorText = "The turn ended without a session ID.\u{00A0} Your prompt is still here; send another message to carry it into the thread."
            }
        }
    }

    /// Adds a piece of the answer to the running turn.
    private func appendReply(_ chunk: String) {
        guard var turn = runningTurn else { return }
        turn.reply += chunk
        runningTurn = turn
    }

    /// Files the running turn away, so the thread reads as one
    /// conversation from the first word.
    private func finishRunningTurn() {
        guard let turn = runningTurn else { return }
        finishedTurns.append(turn)
        runningTurn = nil
    }

    /// Cancels the running turn: the sidecar is told first, then the local
    /// stream is dropped, so a sheet that is dismissed mid-turn stops the
    /// engine instead of abandoning it.
    func stop() {
        guard isSending else { return }
        if let chatId {
            let host = self.host
            Task { await ChatSessionClient.cancel(host: host, sessionId: chatId) }
        }
        wasStopped = true
        sendID = UUID()
        sendTask?.cancel()
        sendTask = nil
        pendingPermissions.clearAll()
        isSending = false
        queuedPrompt = nil
        // The turn is over, so it is filed away with the answer it got.
        finishRunningTurn()
    }
}

/// The thread a new turn is running in.
///
/// The engine's own session id only exists once a turn ends, so this
/// surface stands in for the thread view until then:  the answer arrives
/// here, the engine's questions are answered here, and a message typed
/// while the turn runs goes out as soon as it ends.
struct LiveThreadView: View {
    let host: ClutchHost
    /// The engine the thread runs on.
    let engine: String
    /// The thread's model, held by the caller so the turn outlives this
    /// view.
    let model: NewThreadModel

    @State private var draft = ""
    @State private var showMuseSignIn = false

    var body: some View {
        VStack(spacing: 0) {
            transcript
            composer
        }
        .navigationTitle("New Thread")
        .sheet(isPresented: $showMuseSignIn) {
            EngineSignInView(host: host) { model.errorText = nil }
        }
    }

    /// The conversation so far, with the answer as it arrives.
    private var transcript: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if !model.plan.isEmpty {
                    PlanPanel(entries: model.plan)
                }
                ForEach(model.turns) { turn in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(turn.prompt)
                            .font(.callout.weight(.semibold))
                        if !turn.reply.isEmpty {
                            Text(turn.reply)
                                .font(.callout)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let request = model.pendingPermission {
                    // The engine is blocked on this request until the answer
                    // goes back, so the card is answered here.
                    PermissionCard(
                        request: request,
                        queuedCount: max(model.pendingPermissions.count - 1, 0),
                        canAnswer: model.canAnswerPermissions,
                        answerFailures: model.permissionAnswerFailures,
                        staleAnswers: model.permissionStaleAnswers
                    ) { answer in
                        model.answerPermission(answer)
                    }
                }
                if let error = model.errorText {
                    ClutchErrorBanner(
                        state: ClutchErrorBannerState(severity: .error, message: error)
                    )
                    if engine == "muse", EngineAuthenticationAttempt.isRequired(error) {
                        Button("Sign In To Muse") { showMuseSignIn = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
                if model.wasStopped {
                    Text("The turn was stopped.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
    }

    /// The composer, which belongs to the thread from the moment it opens.
    private var composer: some View {
        VStack(spacing: 8) {
            if let queued = model.queuedPrompt {
                Text("Queued: \(queued)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.clutchSecondaryBackground)
                    .clipShape(RoundedRectangle(cornerRadius: ClutchRadius.composer))
                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send Message")
                if model.isSending {
                    Button {
                        model.stop()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.title2)
                            .foregroundStyle(ClutchColor.danger)
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Stop")
                }
            }
        }
        .padding(16)
    }

    /// Sends the message, or holds it until the running turn ends.
    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        if model.isSending {
            // The engine takes one turn at a time, so the message waits for
            // the running turn and goes out on the same chat.
            model.queue(text)
        } else {
            model.continueTurn(prompt: text)
        }
    }
}
