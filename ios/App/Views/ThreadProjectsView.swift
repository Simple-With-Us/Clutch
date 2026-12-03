import SwiftUI

private enum ProjectRoute: Hashable {
    case project(UUID)
    case usage(UUID)
    case chooseHost(UUID)
    case pickThreads(UUID, UUID)
    case preview(ProjectThread)
    case resume(ProjectThread, String?)
}

/// Projects group links; they do not move threads, attach them, or switch the
/// main workspace's active host. The source host supplies each transcript.
@MainActor
struct ThreadProjectsView: View {
    let hosts: HostStore
    @Environment(\.dismiss) private var dismiss
    @State private var store = ThreadProjectStore.shared
    @State private var name = ""
    @State private var creating = false
    @State private var path: [ProjectRoute] = []
    @State private var writeFailed = false

    init(hosts: HostStore, initialProject: UUID? = nil) {
        self.hosts = hosts
        _path = State(initialValue: initialProject.map { [.project($0)] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if store.storageError {
                    Text("Project storage is unavailable.").foregroundStyle(.secondary)
                } else if store.projects.isEmpty {
                    Text("Create a project to group threads from different hosts and coding tools.")
                        .foregroundStyle(.secondary)
                }
                if !store.pinnedProjects.isEmpty {
                    Section("Pinned") {
                        ForEach(store.pinnedProjects) { project in projectRow(project) }
                    }
                }
                ForEach(store.projects.filter { $0.pinned != true }) { project in
                    projectRow(project)
                }
            }
            .navigationTitle("Projects")
            .navigationDestination(for: ProjectRoute.self) { route in
                switch route {
                case .project(let id):
                    ThreadProjectDetail(projectID: id, store: store, hosts: hosts)
                case .usage(let id):
                    if let project = store.projects.first(where: { $0.id == id }) {
                        ProjectUsageView(threads: project.threads, hosts: hosts.hosts)
                    }
                case .chooseHost(let projectID):
                    List(hosts.hosts) { host in
                        NavigationLink(value: ProjectRoute.pickThreads(projectID, host.id)) {
                            VStack(alignment: .leading) {
                                Text(host.name)
                                Label(host.status.label, systemImage: host.status.symbol)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("clutch-project-host-\(host.name)")
                    }
                    .navigationTitle("Choose A Host")
                    .overlay {
                        if hosts.hosts.isEmpty {
                            ContentUnavailableView("No Paired Hosts", systemImage: "server.rack")
                        }
                    }
                case .pickThreads(let projectID, let hostID):
                    if let host = hosts.hosts.first(where: { $0.id == hostID }) {
                        ProjectThreadPicker(host: host, store: store, projectID: projectID)
                            .id(WorkspaceHostIdentity(host))
                    } else {
                        ContentUnavailableView("Host Not Paired", systemImage: "server.rack")
                    }
                case .preview(let thread):
                    if let host = thread.pairedHost(in: hosts.hosts) {
                        ProjectThreadPreview(thread: thread, host: host).id(WorkspaceHostIdentity(host))
                    } else {
                        unavailable(thread)
                    }
                case .resume(let thread, let cwd):
                    if let host = thread.pairedHost(in: hosts.hosts) {
                        SessionThreadView(
                            host: host,
                            session: thread.session(usingPreviewCwd: cwd),
                            engine: thread.id.engineID
                        )
                        .id(WorkspaceHostIdentity(host))
                    } else {
                        unavailable(thread)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        name = ""
                        creating = true
                    } label: {
                        Label("New Project", systemImage: "plus")
                    }
                    .accessibilityIdentifier("clutch-projects-create")
                    .disabled(store.storageError)
                }
            }
            .alert("New Project", isPresented: $creating) {
                TextField("Project Name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    if let id = store.create(name: name) { path.append(.project(id)) }
                    else { writeFailed = true }
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .projectWriteFailure(isPresented: $writeFailed)
            .safeAreaInset(edge: .bottom) {
                Text("Projects on this device don’t change projects on your hosts.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
        #if os(macOS)
        .frame(minWidth: 620, minHeight: 480)
        #endif
    }
    private func projectRow(_ project: ThreadProject) -> some View {
        NavigationLink(value: ProjectRoute.project(project.id)) {
            Label(project.name, systemImage: project.pinned == true ? "pin" : "folder")
        }
        .contextMenu {
            Button(project.pinned == true ? "Unpin Project" : "Pin Project",
                   systemImage: project.pinned == true ? "pin.slash" : "pin") {
                if !store.togglePin(project.id) { writeFailed = true }
            }
            .disabled(store.storageError)
        }
    }

    private func unavailable(_ thread: ProjectThread) -> some View {
        ContentUnavailableView(
            "Host Not Paired",
            systemImage: "server.rack",
            description: Text("This thread belongs to \(thread.hostName).")
        )
    }
}

@MainActor
private struct ThreadProjectDetail: View {
    let projectID: UUID
    let store: ThreadProjectStore
    let hosts: HostStore
    @State private var writeFailed = false
    private var project: ThreadProject? { store.projects.first { $0.id == projectID } }

    var body: some View {
        List {
            Section {
                NavigationLink(value: ProjectRoute.chooseHost(projectID)) {
                    Label("Add Threads", systemImage: "plus")
                }
                .accessibilityIdentifier("clutch-project-add-threads")
                .disabled(store.storageError)
                if let project, !project.threads.isEmpty {
                    NavigationLink(value: ProjectRoute.usage(projectID)) {
                        Label("Project Usage", systemImage: "chart.bar.xaxis")
                    }
                    .accessibilityIdentifier("clutch-project-usage")
                }
            }

            Section("Threads") {
                if project?.threads.isEmpty != false {
                    Text("No threads added yet.").foregroundStyle(.secondary)
                }
                ForEach(project?.threads ?? []) { thread in
                    NavigationLink(value: ProjectRoute.preview(thread)) {
                        VStack(alignment: .leading) {
                            Text(thread.title)
                            let hostName = thread.pairedHost(in: hosts.hosts)?.name ?? thread.hostName
                            Text("\(hostName) · \(EngineLabels.label(for: thread.id.engineID))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("clutch-project-member-\(thread.id.engineID)-\(thread.id.sessionID)")
                    .contextMenu {
                        Button("Remove From Project", role: .destructive) {
                            if !store.remove(thread.id, from: projectID) { writeFailed = true }
                        }
                        .disabled(store.storageError)
                    }
                    #if os(iOS)
                    .swipeActions {
                        Button("Remove", role: .destructive) {
                            if !store.remove(thread.id, from: projectID) { writeFailed = true }
                        }
                        .disabled(store.storageError)
                    }
                    #endif
                }
            }
        }
        .navigationTitle(project?.name ?? "Project")
        .toolbar {
            if let project {
                ToolbarItem(placement: .primaryAction) {
                    Button(project.pinned == true ? "Unpin Project" : "Pin Project",
                           systemImage: project.pinned == true ? "pin.slash" : "pin") {
                        if !store.togglePin(project.id) { writeFailed = true }
                    }
                    .disabled(store.storageError)
                }
            }
        }
        .projectWriteFailure(isPresented: $writeFailed)
    }
}

private struct ProjectUsageView: View {
    var threads: [ProjectThread]
    var hosts: [ClutchHost]
    @State private var rows: [UsageRow]?
    @State private var refreshID = UUID()

    private var groups: [EngineRoute: [ProjectThread]] {
        Dictionary(grouping: threads) { EngineRoute(hostID: $0.id.hostID, engine: $0.id.engineID) }
    }

    var body: some View {
        List {
            Section("Coverage") {
                LabeledContent("Threads In Project", value: threads.count.formatted())
                if let rows {
                    let sessions = rows.reduce(0) { $0 + $1.matched }
                    LabeledContent("Threads Found On Hosts", value: sessions.formatted())
                } else {
                    ProgressView("Reading Host Usage…")
                }
            }
            if let rows {
                Section {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
                            Text("\(row.hostName) · \(EngineLabels.label(for: row.id.engine))")
                                .font(ClutchFont.captionStrong)
                            if let input = row.input.total {
                                LabeledContent("Recorded Input", value: input.formatted())
                            }
                            if let output = row.output.total {
                                LabeledContent("Recorded Output", value: output.formatted())
                            }
                            Text(row.coverage)
                                .font(ClutchFont.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, ClutchSpacing.tight)
                    }
                } header: {
                    Text("Tokens By Host And Engine")
                } footer: {
                    Text("Counts use available session totals.\u{00A0} Coverage can be partial when a host omits usage or lists only its most recent threads.")
                }
            }
        }
        .navigationTitle("Project Usage")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh Usage", systemImage: "arrow.clockwise") { refreshID = UUID() }
                    .disabled(rows == nil)
            }
        }
        .task(id: LoadKey(threads: threads, pairings: hosts.map(\.pairingKey), refresh: refreshID)) {
            await load()
        }
    }

    private func load() async {
        rows = nil
        var loaded: [UsageRow] = []
        let sorted = groups.sorted { left, right in
            let leftName = left.value.first?.hostName ?? ""
            let rightName = right.value.first?.hostName ?? ""
            if leftName != rightName { return leftName.localizedStandardCompare(rightName) == .orderedAscending }
            if left.key.engine != right.key.engine { return left.key.engine < right.key.engine }
            return left.key.hostID.uuidString < right.key.hostID.uuidString
        }
        for (route, entries) in sorted {
            guard !Task.isCancelled else { return }
            let host = hosts.first { $0.id == route.hostID }
            var row = UsageRow(
                id: route,
                hostName: host?.name ?? entries.first?.hostName ?? "Host",
                expected: entries.count
            )
            if let host {
                do {
                    let items = try await SessionsClient(host: host).listPage(
                        engine: route.engine, limit: SessionsClient.SessionListLimit.maximum,
                        includingArchived: true, timeout: 15
                    ).sessions
                    let membership = Set(entries.map(\.id.sessionID))
                    var seen: Set<String> = []
                    for session in items where membership.contains(session.sessionId) && seen.insert(session.sessionId).inserted {
                        row.matched += 1
                        guard let usage = session.usage, usage.basis == "session-totals" else { continue }
                        let complete = usage.totalsComplete == true
                        if usage.inputTokensReported == true {
                            row.input.add(usage.inputTokens, complete: complete)
                        }
                        if usage.outputTokensReported == true {
                            row.output.add(usage.outputTokens, complete: complete)
                        }
                    }
                } catch {
                    row.issue = "Couldn’t Read Usage From This Host"
                }
            } else {
                row.issue = "Host Not Paired"
            }
            loaded.append(row)
        }
        guard !Task.isCancelled else { return }
        rows = loaded
    }

    private struct LoadKey: Hashable {
        var threads: [ProjectThread]
        var pairings: [String]
        var refresh: UUID
    }

    private struct EngineRoute: Hashable {
        var hostID: UUID
        var engine: String
    }

    private struct UsageRow: Identifiable {
        var id: EngineRoute
        var hostName: String
        var expected: Int
        var matched = 0
        var issue: String?
        var input = Metric()
        var output = Metric()

        var coverage: String {
            if let issue { return issue }
            if input.total == nil && output.total == nil {
                return "Session Token Totals Unavailable"
            }
            if input.complete == expected && output.complete == expected {
                return "Complete Totals For \(expected.formatted()) Threads"
            }
            return "Complete Totals In \(input.complete.formatted()) of \(expected.formatted()) Threads For Input · \(output.complete.formatted()) of \(expected.formatted()) For Output"
        }
    }

    private struct Metric {
        var total: Decimal?
        var complete = 0

        mutating func add(_ count: Int, complete: Bool) {
            guard count >= 0 else { return }
            total = (total ?? 0) + Decimal(count)
            if complete { self.complete += 1 }
        }
    }
}

@MainActor
private struct ProjectThreadPicker: View {
    let host: ClutchHost
    let store: ThreadProjectStore
    let projectID: UUID
    @State private var engines: [String] = []
    @State private var labels: [String: String] = [:]
    @State private var engine = ""
    @State private var sessions: [AcpSessionInfo] = []
    @State private var loaded: Request?
    @State private var status: String?
    @State private var loading = false
    @State private var query = ""
    @State private var limit = SessionsClient.SessionListLimit.initial
    @State private var hasMore = false
    @State private var retry = 0
    @State private var writeFailed = false

    private struct Request: Hashable {
        let pairingKey: String
        let engine: String
        let limit: Int
        let retry: Int

        func matchesRoute(_ other: Self) -> Bool {
            pairingKey == other.pairingKey && engine == other.engine
        }
    }

    var body: some View {
        let request = Request(pairingKey: host.pairingKey, engine: engine, limit: limit, retry: retry)
        let canShowRows = loaded?.matchesRoute(request) == true
        List {
            if !engines.isEmpty {
                Picker("Coding Tool", selection: $engine) {
                    ForEach(engines, id: \.self) { id in
                        Text(labels[id] ?? EngineLabels.label(for: id)).tag(id)
                    }
                }
                .onChange(of: engine) { _, _ in limit = SessionsClient.SessionListLimit.initial }
            }
            if canShowRows {
                if sessions.isEmpty {
                    Text("No threads found for this tool.").foregroundStyle(.secondary)
                }
                ForEach(AcpSessionInfo.filtered(sessions, query: query)) { session in
                    let ref = ProjectThread(hostID: host.id, hostName: host.name, engineID: engine, session: session)
                    let added = store.projects.first { $0.id == projectID }?.threads.contains { $0.id == ref.id } == true
                    Button {
                        if !store.add(ref, to: projectID) { writeFailed = true }
                    } label: {
                        VStack(alignment: .leading) {
                            Label(session.displayTitle, systemImage: added ? "checkmark.circle" : "plus.circle")
                            if let cwd = session.cwd, !cwd.isEmpty {
                                Text(cwd).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .accessibilityIdentifier("clutch-project-add-\(engine)-\(session.sessionId)")
                    .disabled(added || store.storageError || status != nil)
                }
                if hasMore, status == nil {
                    if loading || loaded?.limit != limit {
                        ProgressView("Loading Older Threads")
                    } else if let next = SessionsClient.SessionListLimit.next(after: limit) {
                        Button("Load More Threads") { limit = next }
                    } else {
                        Text("This host may have older threads beyond the list limit.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let status {
                Text(status).foregroundStyle(.secondary)
                if !engine.isEmpty { Button("Retry") { retry += 1 } }
            } else if !canShowRows {
                ProgressView()
            }
        }
        .navigationTitle(host.name)
        .projectWriteFailure(isPresented: $writeFailed)
        .searchable(text: $query, prompt: "Find Threads")
        .task(id: host.pairingKey) { await loadCatalog() }
        .task(id: request) { await load(request) }
    }

    private func loadCatalog() async {
        do {
            let catalog = try await EngineCatalogClient(host: host).fetch()
            guard !Task.isCancelled else { return }
            let choices = catalog.availableEngines.filter(\.supportsThreads)
            var seen = Set<String>()
            engines = choices.compactMap { seen.insert($0.id).inserted ? $0.id : nil }
            for choice in choices { labels[choice.id] = choice.label }
            engine = engines.first ?? ""
            if engine.isEmpty { status = "No coding tools with saved threads are available on this host." }
        } catch {
            guard !Task.isCancelled else { return }
            // Older hosts can list sessions even if they have no catalog.
            engines = host.isMiniMaxCodeOnly ? ["mcode", "muse", "zcode"] : EngineIds.all
            engine = engines.first ?? ""
        }
    }

    private func load(_ request: Request) async {
        guard !request.engine.isEmpty, !Task.isCancelled else { return }
        loading = true
        status = nil
        do {
            let page = try await SessionsClient(host: host).listPage(engine: request.engine, limit: request.limit)
            guard !Task.isCancelled, host.pairingKey == request.pairingKey,
                  engine == request.engine, limit == request.limit, retry == request.retry else { return }
            sessions = page.merging(into: loaded?.matchesRoute(request) == true ? sessions : [])
            hasMore = page.hasMore
            loaded = request
            loading = false
        } catch {
            guard !Task.isCancelled, host.pairingKey == request.pairingKey,
                  engine == request.engine, limit == request.limit, retry == request.retry else { return }
            status = "Couldn’t load threads for this tool on this host."
            loading = false
        }
    }
}

@MainActor
private struct ProjectThreadPreview: View {
    let thread: ProjectThread
    let host: ClutchHost
    @State private var preview: SessionsClient.PreviewSession?
    @State private var failed = false

    var body: some View {
        List {
            Section {
                NavigationLink("Resume This Thread", value: ProjectRoute.resume(thread, preview?.cwd))
                Text("\(host.name) · \(EngineLabels.label(for: thread.id.engineID))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let preview {
                if preview.truncated {
                    Text("Showing recent messages only.").foregroundStyle(.secondary)
                }
                let messages = preview.history.filter { $0.isVisible && !$0.text.isEmpty }
                if messages.isEmpty {
                    Text("No messages in this preview.").foregroundStyle(.secondary)
                }
                ForEach(Array(messages.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading) {
                        Text(entry.isUser ? "You" : "Assistant").font(.caption).foregroundStyle(.secondary)
                        Text(entry.text).textSelection(.enabled)
                    }
                }
            } else if failed {
                Text("Preview unavailable.").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .navigationTitle(thread.title)
        .task {
            do {
                let result = try await SessionsClient(host: host).preview(
                    sessionId: thread.id.sessionID, cwd: thread.cwd, engine: thread.id.engineID
                )
                guard !Task.isCancelled else { return }
                guard result.remoteSessionId == thread.id.sessionID else { failed = true; return }
                preview = result
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
        }
    }
}


private extension View {
    func projectWriteFailure(isPresented: Binding<Bool>) -> some View {
        alert("Couldn’t Save Project", isPresented: isPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("No project changes were saved.")
        }
    }
}
