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
    private let onResume: ((ProjectThread, String?) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var store = ThreadProjectStore.shared
    @State private var name = ""
    @State private var creating = false
    @State private var path: [ProjectRoute] = []
    @State private var query = ""
    @State private var writeFailed = false

    init(
        hosts: HostStore,
        initialProject: UUID? = nil,
        onResume: ((ProjectThread, String?) -> Void)? = nil
    ) {
        self.hosts = hosts
        self.onResume = onResume
        _path = State(initialValue: initialProject.map { [.project($0)] } ?? [])
    }

    private var visibleProjects: [ThreadProject] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return store.projects }
        return store.projects.filter { $0.name.localizedStandardContains(search) }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if store.storageError {
                    Text("Project storage is unavailable.").foregroundStyle(.secondary)
                } else if store.projects.isEmpty {
                    ClutchEmptyState(.inline(text: "Create a project to group threads from different hosts and coding tools."))
                }
                if !store.projects.isEmpty && visibleProjects.isEmpty {
                    ClutchEmptyState(.search(query: query))
                }
                let pinned = visibleProjects.filter { $0.pinned == true }
                if !pinned.isEmpty {
                    Section {
                        ForEach(pinned) { project in projectRow(project) }
                    } header: {
                        ClutchSectionHeader("Pinned")
                    }
                }
                ForEach(visibleProjects.filter { $0.pinned != true }) { project in
                    projectRow(project)
                }
            }
            #if os(macOS)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    HStack {
                        Text("Projects")
                            .font(.title2.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("clutch-projects-title")
                        Spacer()
                        newProjectButton
                    }
                    .padding()
                    Divider()
                }
                .background(.background)
            }
            #else
            .navigationTitle("Projects")
            #endif
            .searchable(text: $query, prompt: "Find A Project")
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
                            ClutchEmptyState(.surface(title: "No Paired Hosts", systemImage: "server.rack", description: nil))
                        }
                    }
                case .pickThreads(let projectID, let hostID):
                    if let host = hosts.hosts.first(where: { $0.id == hostID }) {
                        ProjectThreadPicker(host: host, store: store, projectID: projectID)
                            .id(WorkspaceHostIdentity(host))
                    } else {
                        ClutchEmptyState(.surface(title: "Host Not Paired", systemImage: "server.rack", description: nil))
                    }
                case .preview(let thread):
                    if let host = thread.pairedHost(in: hosts.hosts) {
                        ProjectThreadPreview(thread: thread, host: host, onResume: onResume)
                            .id(WorkspaceHostIdentity(host))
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
            #if !os(macOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    newProjectButton
                }
            }
            #endif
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
            #if !os(macOS)
            .safeAreaInset(edge: .bottom) { localProjectsNote.padding(8) }
            #endif
        }
        #if os(macOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    if path.isEmpty {
                        localProjectsNote
                    }
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("clutch-projects-done")
                }
                .padding()
            }
            .background(.background)
        }
        .frame(minWidth: 620, minHeight: 480)
        #endif
    }

    private var newProjectButton: some View {
        Button("New Project", systemImage: "plus") {
            name = ""
            creating = true
        }
        .accessibilityIdentifier("clutch-projects-create")
        .disabled(store.storageError)
    }

    private var localProjectsNote: some View {
        Text("Projects on this device don’t change projects on your hosts.")
            .font(.footnote)
            .foregroundStyle(.secondary)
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
        ClutchEmptyState(
            .surface(title: "Host Not Paired", systemImage: "server.rack", description: "This thread belongs to \(thread.hostName).")
        )
    }
}

@MainActor
private struct ThreadProjectDetail: View {
    let projectID: UUID
    let store: ThreadProjectStore
    let hosts: HostStore
    @State private var writeFailed = false
    @State private var renaming = false
    @State private var name = ""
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

            Section {
                if project?.threads.isEmpty != false {
                    ClutchEmptyState(.inline(text: "No threads added yet."))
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
            } header: {
                ClutchSectionHeader("Threads")
            }
        }
        .navigationTitle(project?.name ?? "Project")
        .toolbar {
            if let project {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Rename Project", systemImage: "pencil") {
                        name = project.name
                        renaming = true
                    }
                    .accessibilityIdentifier("clutch-project-rename")
                    .disabled(store.storageError)
                    Button(project.pinned == true ? "Unpin Project" : "Pin Project",
                           systemImage: project.pinned == true ? "pin.slash" : "pin") {
                        if !store.togglePin(project.id) { writeFailed = true }
                    }
                    .disabled(store.storageError)
                }
            }
        }
        .alert("Rename Project", isPresented: $renaming) {
            TextField("Project Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                if !store.rename(projectID: projectID, name: name) { writeFailed = true }
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .projectWriteFailure(isPresented: $writeFailed)
    }
}

private struct ProjectUsageView: View {
    var threads: [ProjectThread]
    var hosts: [ClutchHost]
    @State private var snapshots: [ProjectUsageReport.HostSnapshot]?
    @State private var isReadingOlderUsage = false
    @State private var selectedEngine: String?
    @State private var selectedHost: UUID?
    @State private var selectedThread: ProjectThreadID?
    @State private var range: ProjectUsageReport.ActivityRange = .all
    @State private var refreshID = UUID()
    @AppStorage(TurnUsageLedger.storageKey) private var ledgerJSON = ""
    @AppStorage("projectUsageModelOrder") private var modelOrder: ModelOrder = .measuredTurns

    private enum ModelOrder: String, CaseIterable, Identifiable {
        case measuredTurns
        case outputRate
        case firstText
        case duration

        var id: Self { self }

        var label: String {
            switch self {
            case .measuredTurns: "Most Measured Turns"
            case .outputRate: "Highest Output Rate"
            case .firstText: "Shortest Time To First Text"
            case .duration: "Shortest Average Turn"
            }
        }

        func ordered(_ models: [TurnUsageModel]) -> [TurnUsageModel] {
            switch self {
            case .measuredTurns:
                models
            case .outputRate:
                models.sorted { ($0.metrics.meanOutputTokensPerSecond ?? -.infinity) > ($1.metrics.meanOutputTokensPerSecond ?? -.infinity) }
            case .firstText:
                models.sorted {
                    ($0.metrics.meanFirstVisibleTextMs.map(Double.init) ?? .infinity) <
                        ($1.metrics.meanFirstVisibleTextMs.map(Double.init) ?? .infinity)
                }
            case .duration:
                models.sorted {
                    ($0.metrics.meanElapsedMs.map(Double.init) ?? .infinity) <
                        ($1.metrics.meanElapsedMs.map(Double.init) ?? .infinity)
                }
            }
        }
    }

    private var threadChoices: [ProjectThread] {
        threads.filter {
            (selectedHost == nil || selectedHost == $0.id.hostID) &&
            (selectedEngine == nil || selectedEngine == $0.id.engineID)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var scopedThreads: [ProjectThread] {
        threadChoices.filter { selectedThread == nil || selectedThread == $0.id }
    }

    private func threadLabel(_ thread: ProjectThread) -> String {
        let host = thread.pairedHost(in: hosts)?.name ?? thread.hostName
        return "\(thread.title) · \(host) · \(EngineLabels.label(for: thread.id.engineID))"
    }

    private var turnHistory: TurnUsageReport {
        let routes = Set(scopedThreads.map { thread -> TurnUsageRecord.Route in
            let id = thread.id
            return .init(hostKey: id.hostID.uuidString, engine: id.engineID, sessionId: id.sessionID)
        })
        let now = Date.now
        return TurnUsageLedger.report(
            records: TurnUsageLedger.records(preferencesJSON: ledgerJSON),
            routes: routes, since: range.cutoff(relativeTo: now), through: now
        )
    }

    private var engines: [String] {
        Set(threads.map(\.id.engineID)).sorted {
            let order = EngineLabels.label(for: $0).localizedStandardCompare(EngineLabels.label(for: $1))
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
    }

    private var hostChoices: [HostChoice] {
        let firstByID = Dictionary(threads.map { ($0.id.hostID, $0) }, uniquingKeysWith: { first, _ in first })
        return firstByID.values.map { thread in
            HostChoice(id: thread.id.hostID, name: thread.pairedHost(in: hosts)?.name ?? thread.hostName)
        }
        .sorted {
            if $0.name != $1.name {
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    var body: some View {
        let history = turnHistory
        List {
            filters
            if let snapshots {
                let report = ProjectUsageReport(
                    threads: scopedThreads, snapshots: snapshots, range: range
                )
                if !report.entries.isEmpty {
                    tokenSummary(report)
                }
                if isReadingOlderUsage {
                    ProgressView("Reading Older Usage…")
                }
                coverage(report)
                if !report.entries.isEmpty {
                    breakdown(report.entries)
                }
                hostIssues(snapshots)
            } else {
                ProgressView("Reading Host Usage…")
            }
            if !history.models.isEmpty {
                modelComparison(history.models)
            }
            Section {
                if history.days.isEmpty {
                    ClutchEmptyState(.inline(text: "No Recorded Turns In This Selection"))
                } else {
                    ForEach(history.days) { day in
                        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
                            Text(day.day, format: .dateTime.weekday(.abbreviated).month().day().year())
                                .font(ClutchFont.captionStrong)
                            recordedTotals(day.metrics)
                            timingMetrics(day.metrics, showUnavailable: false)
                        }
                        .font(ClutchFont.caption)
                        .monospacedDigit()
                        .padding(.vertical, ClutchSpacing.tight)
                        .accessibilityElement(children: .combine)
                    }
                }
            } header: {
                ClutchSectionHeader("Turn History On This Device", accessibilityIdentifier: "clutch-project-turn-history")
            } footer: {
                Text("Includes up to 500 recent measured turns across projects on this device.\u{00A0} The activity filter uses each turn’s recorded completion time.")
            }
        }
        .navigationTitle("Project Usage")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh Usage", systemImage: "arrow.clockwise") { refreshID = UUID() }
                    .disabled(snapshots == nil)
            }
        }
        .task(id: LoadKey(threads: threads, pairings: hosts.map(\.pairingKey), names: hosts.map(\.name), refresh: refreshID)) {
            await load()
        }
        .onChange(of: threadChoices.map(\.id)) { _, ids in
            if let selectedThread, !ids.contains(selectedThread) { self.selectedThread = nil }
        }
        .onChange(of: threads) { _, _ in
            if let selectedEngine, !engines.contains(selectedEngine) { self.selectedEngine = nil }
            if let selectedHost, !hostChoices.contains(where: { $0.id == selectedHost }) { self.selectedHost = nil }
        }
    }

    private var filters: some View {
        Section {
            if engines.count > 1 {
                Picker("Coding Tool", selection: $selectedEngine) {
                    Text("All Tools").tag(String?.none)
                    ForEach(engines, id: \.self) { engine in
                        Text(EngineLabels.label(for: engine)).tag(Optional(engine))
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("clutch-project-usage-tool")
            }
            if hostChoices.count > 1 {
                Picker("Host", selection: $selectedHost) {
                    Text("All Hosts").tag(UUID?.none)
                    ForEach(hostChoices) { choice in
                        Text(choice.name).tag(Optional(choice.id))
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("clutch-project-usage-host")
            }
            if threadChoices.count > 1 || selectedThread != nil {
                Picker("Thread", selection: $selectedThread) {
                    Text("All Threads").tag(ProjectThreadID?.none)
                    ForEach(threadChoices) { thread in
                        Text(threadLabel(thread)).tag(Optional(thread.id))
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("clutch-project-usage-thread")
            }
            Picker("Last Thread Activity", selection: $range) {
                Text("All Dates").tag(ProjectUsageReport.ActivityRange.all)
                Text("Last 7 Days").tag(ProjectUsageReport.ActivityRange.last7)
                Text("Last 30 Days").tag(ProjectUsageReport.ActivityRange.last30)
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("clutch-project-usage-activity")
        } header: {
            ClutchSectionHeader("Filters")
        }
    }

    private func coverage(_ report: ProjectUsageReport) -> some View {
        Section {
            LabeledContent("Threads In Scope", value: report.eligibleCount.formatted())
            if range != .all {
                LabeledContent("Threads In Date Range", value: report.entries.count.formatted())
                if report.undatedCount > 0 {
                    LabeledContent("Activity Date Unavailable", value: report.undatedCount.formatted())
                }
            }
            LabeledContent("Threads Found On Hosts", value: report.foundCount.formatted())
            if report.unavailableCount > 0 {
                LabeledContent("Unavailable Threads", value: report.unavailableCount.formatted())
            }
            if report.entries.isEmpty {
                ClutchEmptyState(.inline(text: "No Threads Match These Filters"))
            }
        } header: {
            ClutchSectionHeader("Coverage")
        }
    }

    private func modelComparison(_ models: [TurnUsageModel]) -> some View {
        let rates = models.compactMap(\.metrics.meanOutputTokensPerSecond)
        let maxRate = rates.count > 1 ? rates.max() : nil
        return Section {
            if models.count > 1 {
                Picker("Sort Models", selection: $modelOrder) {
                    ForEach(ModelOrder.allCases) { order in
                        Text(order.label).tag(order)
                    }
                }
                .pickerStyle(.menu)
            }
            ForEach(modelOrder.ordered(models)) { model in
                VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
                    Text(model.id.model ?? "Model Unreported").font(ClutchFont.captionStrong)
                    Text("\(EngineLabels.label(for: model.id.engine)) · \(model.id.provider ?? "Provider Unreported")")
                        .foregroundStyle(.secondary)
                    recordedTotals(model.metrics)
                    timingMetrics(model.metrics, showUnavailable: true)
                    if let rate = model.metrics.meanOutputTokensPerSecond, let maxRate, maxRate > 0 {
                        GeometryReader { proxy in
                            Capsule()
                                .fill(.tint)
                                .frame(width: proxy.size.width * CGFloat(rate / maxRate))
                        }
                        .frame(height: ClutchSpacing.tight)
                        .accessibilityHidden(true)
                    }
                }
                .font(ClutchFont.caption)
                .monospacedDigit()
                .padding(.vertical, ClutchSpacing.tight)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("clutch-project-model-row")
            }
        } header: {
            ClutchSectionHeader("Model Comparison", accessibilityIdentifier: "clutch-project-model-comparison")
        } footer: {
            Text("Measured on this device using the reported model and provider.\u{00A0} Rate uses turns with both output and generation timing.\u{00A0} The median shows a typical wait.\u{00A0} P95 shows the time within which 95% of measurements finish and appears after 20 samples.")
        }
    }

    @ViewBuilder
    private func recordedTotals(_ metrics: TurnUsageMetrics) -> some View {
        LabeledContent("Measured Turns", value: metrics.turns.formatted())
        if let input = metrics.inputTokens {
            historyMetric("Input Tokens", value: input.formatted(),
                          measured: metrics.inputMeasuredTurns, turns: metrics.turns)
        }
        if let output = metrics.outputTokens {
            historyMetric("Output Tokens", value: output.formatted(),
                          measured: metrics.outputMeasuredTurns, turns: metrics.turns)
        }
    }

    @ViewBuilder
    private func timingMetrics(_ metrics: TurnUsageMetrics, showUnavailable: Bool) -> some View {
        if let rate = metrics.meanOutputTokensPerSecond {
            historyMetric(
                "Output Rate", value: "\(rate.formatted(.number.precision(.fractionLength(0...1)))) tok/s",
                measured: metrics.generationRateMeasuredTurns, turns: metrics.turns
            )
        } else if showUnavailable {
            LabeledContent("Output Rate", value: "Unreported")
        }
        if let firstText = metrics.meanFirstVisibleTextMs {
            historyMetric(
                "Average Time To First Text",
                value: "\((Double(firstText) / 1000).formatted(.number.precision(.fractionLength(1)))) s",
                measured: metrics.firstVisibleTextMeasuredTurns, turns: metrics.turns
            )
        } else if showUnavailable {
            LabeledContent("Average Time To First Text", value: "Unreported")
        }
        if let elapsed = metrics.meanElapsedMs {
            historyMetric(
                "Average Turn Duration",
                value: "\((Double(elapsed) / 1000).formatted(.number.precision(.fractionLength(1)))) s",
                measured: metrics.elapsedMeasuredTurns, turns: metrics.turns
            )
        } else if showUnavailable {
            LabeledContent("Average Turn Duration", value: "Unreported")
        }
        if showUnavailable {
            latencyMetrics(metrics.firstTextLatency, label: "Time To First Text",
                           measured: metrics.firstVisibleTextMeasuredTurns, turns: metrics.turns)
            latencyMetrics(metrics.turnLatency, label: "Turn Duration",
                           measured: metrics.elapsedMeasuredTurns, turns: metrics.turns)
        }
    }

    @ViewBuilder
    private func latencyMetrics(_ latency: TurnLatency, label: String, measured: Int, turns: Int) -> some View {
        if measured > 1, let median = latency.medianMs {
            historyMetric("Median \(label)", value: durationLabel(median), measured: measured, turns: turns)
        }
        if let p95 = latency.p95Ms {
            historyMetric("P95 \(label)", value: durationLabel(p95), measured: measured, turns: turns)
        }
    }

    private func durationLabel(_ milliseconds: Int) -> String {
        if milliseconds < 1000 { return "\(milliseconds.formatted()) ms" }
        return "\((Double(milliseconds) / 1000).formatted(.number.precision(.fractionLength(1...2)))) s"
    }

    private func historyMetric(_ label: String, value: String, measured: Int, turns: Int) -> some View {
        let coverage = measured == turns ? value : "\(value) · \(measured.formatted()) of \(turns.formatted()) turns"
        return LabeledContent(label, value: coverage)
    }

    private func tokenSummary(_ report: ProjectUsageReport) -> some View {
        Section {
            metric("Input Tokens", tokens: report.input)
                .accessibilityIdentifier("clutch-project-usage-input")
            metric("Output Tokens", tokens: report.output)
                .accessibilityIdentifier("clutch-project-usage-output")
            LabeledContent("Input Coverage", value: coverageText(report.input))
            LabeledContent("Output Coverage", value: coverageText(report.output))
        } header: {
            ClutchSectionHeader("Recorded Session Totals")
        } footer: {
            Text("Each count is cumulative for its thread.\u{00A0} Use the activity filter to select which threads to include.")
        }
    }

    private func coverageText(_ tokens: ProjectUsageReport.TokenTotal) -> String {
        "\(tokens.reported.formatted()) reporting · \(tokens.complete.formatted()) complete"
    }

    private func metric(_ label: String, tokens: ProjectUsageReport.TokenTotal) -> some View {
        let value = tokens.total?.formatted() ?? "Unavailable"
        return LabeledContent(label, value: value)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(label))
            .accessibilityValue(Text(value))
    }

    private func breakdown(_ entries: [ProjectUsageReport.Entry]) -> some View {
        let groups = Dictionary(grouping: entries, by: \.route)
            .map { RouteUsage(route: $0.key, entries: $0.value) }
            .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        let maxOutput = groups.compactMap { $0.output.total }.max() ?? 0
        return Section {
            ForEach(groups) { group in
                DisclosureGroup {
                    ForEach(group.entries) { entry in
                        NavigationLink(value: ProjectRoute.preview(entry.thread)) {
                            threadUsage(entry)
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
                        Text(group.label)
                            .font(ClutchFont.captionStrong)
                        metric("Input Tokens", tokens: group.input)
                        metric("Output Tokens", tokens: group.output)
                        if let output = group.output.total, maxOutput > 0 {
                            let proportion = NSDecimalNumber(decimal: output / maxOutput).doubleValue
                            GeometryReader { proxy in
                                Capsule()
                                    .fill(.tint)
                                    .frame(width: proxy.size.width * CGFloat(proportion))
                            }
                            .frame(height: ClutchSpacing.tight)
                            .accessibilityHidden(true)
                        }
                        Text("\(group.output.reported.formatted()) of \(group.entries.count.formatted()) threads reported output")
                            .font(ClutchFont.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, ClutchSpacing.tight)
                }
            }
        } header: {
            ClutchSectionHeader("By Host And Tool")
        }
    }

    private func threadUsage(_ entry: ProjectUsageReport.Entry) -> some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
            Text(entry.session?.displayTitle ?? entry.thread.title)
            if let updated = entry.session?.updated {
                Text(updated.formatted(date: .abbreviated, time: .shortened))
                    .font(ClutchFont.caption)
                    .foregroundStyle(.secondary)
            }
            if let input = entry.inputTokens {
                LabeledContent("Input Tokens", value: input.formatted())
                    .font(ClutchFont.caption)
            }
            if let output = entry.outputTokens {
                LabeledContent("Output Tokens", value: output.formatted())
                    .font(ClutchFont.caption)
            }
            if entry.inputTokens == nil && entry.outputTokens == nil {
                Text(entry.session == nil ? "Thread Missing From Host Results" : "Token Totals Unavailable")
                    .font(ClutchFont.caption)
                    .foregroundStyle(.secondary)
            } else if entry.session?.usage?.totalsComplete != true {
                Text("Partial Token Totals")
                    .font(ClutchFont.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func hostIssues(_ snapshots: [ProjectUsageReport.HostSnapshot]) -> some View {
        let sources = Set(scopedThreads.map {
            ProjectUsageReport.Route(hostID: $0.id.hostID, engine: $0.id.engineID)
        })
        let unavailable = snapshots.filter { $0.availability != .loaded && sources.contains($0.route) }
        if !unavailable.isEmpty {
            Section {
                ForEach(unavailable, id: \.route) { snapshot in
                    LabeledContent(
                        "\(snapshot.hostName) · \(EngineLabels.label(for: snapshot.route.engine))",
                        value: snapshot.availability == .unpaired ? "Host Not Paired" : "Couldn’t Read Usage"
                    )
                }
            } header: {
                ClutchSectionHeader("Unavailable Sources")
            }
        }
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        snapshots = nil
        isReadingOlderUsage = false
        let byRoute = Dictionary(grouping: threads) {
            ProjectUsageReport.Route(hostID: $0.id.hostID, engine: $0.id.engineID)
        }
        let ordered = byRoute.sorted {
            let leftName = $0.value.first?.hostName ?? ""
            let rightName = $1.value.first?.hostName ?? ""
            if leftName != rightName { return leftName.localizedStandardCompare(rightName) == .orderedAscending }
            if $0.key.engine != $1.key.engine { return $0.key.engine < $1.key.engine }
            return $0.key.hostID.uuidString < $1.key.hostID.uuidString
        }
        var results: [ProjectUsageReport.HostSnapshot] = []
        for (route, entries) in ordered {
            guard !Task.isCancelled else { return }
            let host = hosts.first { $0.id == route.hostID }
            var snapshot = ProjectUsageReport.HostSnapshot(
                route: route,
                hostName: host?.name ?? entries.first?.hostName ?? "Host",
                sessions: [],
                availability: host == nil ? .unpaired : .loaded
            )
            if let host {
                do {
                    snapshot.sessions = try await SessionsClient(host: host).listPage(
                        engine: route.engine, limit: SessionsClient.SessionListLimit.maximum,
                        includingArchived: true, timeout: 15
                    ).sessions
                } catch {
                    snapshot.availability = .failed
                }
            }
            results.append(snapshot)
        }
        guard !Task.isCancelled else { return }
        snapshots = results

        let museSources = results.indices.filter {
            results[$0].route.engine == "muse" && results[$0].availability == .loaded
        }
        isReadingOlderUsage = !museSources.isEmpty
        for index in museSources {
            let route = results[index].route
            guard let host = hosts.first(where: { $0.id == route.hostID }),
                  let members = byRoute[route] else { continue }
            let sessions = await ProjectUsageReport.fillMissingMuseUsage(
                in: results[index].sessions, for: members, client: SessionsClient(host: host)
            )
            guard !Task.isCancelled else { return }
            results[index].sessions = sessions
            snapshots = results
        }
        isReadingOlderUsage = false
    }

    private struct HostChoice: Identifiable {
        var id: UUID
        var name: String
    }

    private struct LoadKey: Hashable {
        var threads: [ProjectThread]
        var pairings: [String]
        var names: [String]
        var refresh: UUID
    }

    private struct RouteUsage: Identifiable {
        var id: ProjectUsageReport.Route
        var entries: [ProjectUsageReport.Entry]
        var input: ProjectUsageReport.TokenTotal
        var output: ProjectUsageReport.TokenTotal

        var label: String { "\(entries.first?.hostName ?? "Host") · \(EngineLabels.label(for: id.engine))" }

        init(route: ProjectUsageReport.Route, entries: [ProjectUsageReport.Entry]) {
            id = route
            self.entries = entries
            let totals = ProjectUsageReport.totals(for: entries)
            input = totals.input
            output = totals.output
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
            if engines.count > 1 {
                Section {
                    Text("Add a thread from any coding tool.\u{00A0} A project is not limited to the tool you have open.")
                        .font(ClutchFont.footnote)
                        .foregroundStyle(ClutchColor.textSecondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: ClutchSpacing.tight) {
                            ForEach(engines, id: \.self) { id in
                                Button {
                                    engine = id
                                } label: {
                                    EngineChip(id: id, selected: engine == id, label: labels[id])
                                }
                                .buttonStyle(.plain)
                                .clutchFocusRing()
                                .accessibilityIdentifier("clutch-project-engine-\(id)")
                            }
                        }
                    }
                } header: {
                    ClutchSectionHeader("Coding Tool")
                }
            } else if !engines.isEmpty {
                Picker("Coding Tool", selection: $engine) {
                    ForEach(engines, id: \.self) { id in
                        Text(labels[id] ?? EngineLabels.label(for: id)).tag(id)
                    }
                }
                .onChange(of: engine) { _, _ in limit = SessionsClient.SessionListLimit.initial }
            }
            if canShowRows {
                if sessions.isEmpty {
                    ClutchEmptyState(.inline(text: "No threads found for this tool."))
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
                ClutchSkeletonList(
                    label: "Loading Threads",
                    titleRole: ClutchFont.body,
                    metaRole: ClutchFont.caption
                )
                    .padding(.horizontal, ClutchSpacing.gutter)
                    .padding(.top, ClutchSpacing.gutter)
                    .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .navigationTitle(host.name)
        .projectWriteFailure(isPresented: $writeFailed)
        .searchable(text: $query, prompt: "Find Threads")
        .task(id: host.pairingKey) { await loadCatalog() }
        .task(id: request) { await load(request) }
        .onChange(of: engine) { _, _ in limit = SessionsClient.SessionListLimit.initial }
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
    var onResume: ((ProjectThread, String?) -> Void)?
    @State private var preview: SessionsClient.PreviewSession?
    @State private var failed = false

    var body: some View {
        List {
            Section {
                if let onResume {
                    Button("Open In Thread Window") { onResume(thread, preview?.cwd) }
                } else {
                    NavigationLink("Resume This Thread", value: ProjectRoute.resume(thread, preview?.cwd))
                }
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
                    ClutchEmptyState(.inline(text: "No messages in this preview."))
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

/// A short label for one coding tool.
///
/// The word is the identity.  The wash only reinforces it, so a tool is never
/// told by colour alone.
struct EngineChip: View {
    var id: String
    var selected: Bool = false
    var label: String?

    private var title: String { label ?? EngineLabels.label(for: id) }

    var body: some View {
        Text(title)
            .font(ClutchFont.microStrong)
            .lineLimit(1)
            .padding(.horizontal, ClutchSpacing.base)
            .padding(.vertical, ClutchSpacing.tight)
            .foregroundStyle(selected ? ClutchColor.accent : ClutchColor.textPrimary)
            .background(selected ? ClutchColor.accentWash : ClutchColor.surfaceSunken, in: Capsule())
            .accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One host project, with threads from every coding tool that host runs.
///
/// The rail and the phone list show one tool at a time.  This surface is
/// where a project actually lives: add a saved thread from any tool, or
/// start a new one on the tool you pick, without leaving the project.
@MainActor
struct HostProjectWorkspace: View {
    let host: ClutchHost
    let project: SessionsClient.Project
    var onOpen: (String, AcpSessionInfo) -> Void
    var onStartNew: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var members: [SessionsClient.ProjectMember] = []
    @State private var engines: [String] = []
    @State private var labels: [String: String] = [:]
    @State private var engine = ""
    @State private var sessions: [AcpSessionInfo] = []
    @State private var loadedEngine: String?
    @State private var query = ""
    @State private var memberStatus: String?
    @State private var sessionStatus: String?
    @State private var loadingMembers = true
    @State private var loadingSessions = false
    @State private var writeFailed = false
    @State private var reload = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Threads from any coding tool on \(host.name) stay in this project.\u{00A0} The list beside the transcript still shows one tool at a time.")
                        .font(ClutchFont.footnote)
                        .foregroundStyle(ClutchColor.textSecondary)
                    if !memberEngines.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: ClutchSpacing.tight) {
                                ForEach(memberEngines, id: \.self) { id in
                                    EngineChip(id: id, label: labels[id])
                                }
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Tools in this project")
                    }
                } header: {
                    ClutchSectionHeader(project.name, accessibilityIdentifier: "clutch-host-project-title")
                }

                Section {
                    if engines.isEmpty && !loadingMembers {
                        ClutchEmptyState(.inline(text: "No coding tools with saved threads are available on this host."))
                    } else if !engines.isEmpty {
                        chipRow(engines, selection: Binding(
                            get: { engine.isEmpty ? nil : engine },
                            set: { engine = $0 ?? "" }
                        ))
                        .accessibilityIdentifier("clutch-host-project-engines")
                        Button {
                            onStartNew(engine)
                        } label: {
                            Label("New Thread on \(labels[engine] ?? EngineLabels.label(for: engine))", systemImage: "square.and.pencil")
                        }
                        .disabled(engine.isEmpty)
                        .accessibilityIdentifier("clutch-host-project-new")
                    }
                    if loadingSessions || (loadedEngine != engine && !engine.isEmpty) {
                        ClutchSkeletonList(
                            label: "Loading Threads",
                            titleRole: ClutchFont.body,
                            metaRole: ClutchFont.caption
                        )
                    } else if let sessionStatus, sessions.isEmpty {
                        Text(sessionStatus).foregroundStyle(ClutchColor.textSecondary)
                    } else if !engine.isEmpty {
                        let rows = AcpSessionInfo.filtered(sessions, query: query)
                        if rows.isEmpty && query.isEmpty {
                            ClutchEmptyState(.inline(text: "No threads found for this tool."))
                        } else if rows.isEmpty {
                            ClutchEmptyState(.inline(text: "No threads match."))
                        }
                        ForEach(rows) { session in
                            addRow(session)
                        }
                    }
                } header: {
                    ClutchSectionHeader("Add a Thread")
                }

                if let memberStatus, members.isEmpty, !loadingMembers {
                    Section {
                        Text(memberStatus)
                            .font(ClutchFont.footnote)
                            .foregroundStyle(ClutchColor.textSecondary)
                    }
                } else if loadingMembers && members.isEmpty {
                    Section {
                        ClutchSkeletonList(
                            label: "Reading Project",
                            titleRole: ClutchFont.body,
                            metaRole: ClutchFont.caption
                        )
                    }
                } else if members.isEmpty {
                    Section {
                        ClutchEmptyState(.surface(title: "No Threads Yet", systemImage: "folder", description: "Add a saved thread from any tool, or start a new one."), accessibilityIdentifier: "clutch-host-project-empty")
                    }
                } else {
                    ForEach(groupedMembers, id: \.engine) { group in
                        Section {
                            ForEach(group.members) { member in
                                memberRow(member)
                            }
                        } header: {
                            ClutchSectionHeader(group.title)
                        }
                    }
                }
            }
            .navigationTitle(project.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .searchable(text: $query, prompt: "Find a Thread to Add")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("clutch-host-project-done")
                }
            }
            .projectWriteFailure(isPresented: $writeFailed)
            .task(id: host.pairingKey) { await loadCatalog() }
            .task(id: reload) { await loadMembers() }
            .task(id: engine) { await loadSessions() }
        }
    }

    private var memberEngines: [String] {
        var seen = Set<String>()
        return members.compactMap { member -> String? in
            guard let id = member.engine, seen.insert(id).inserted else { return nil }
            return id
        }
    }

    private var groupedMembers: [MemberGroup] {
        var groups: [MemberGroup] = []
        var indexByEngine: [String: Int] = [:]
        for member in members {
            let key = member.engine ?? ""
            if let index = indexByEngine[key] {
                groups[index].members.append(member)
            } else {
                indexByEngine[key] = groups.count
                let title = member.engine.map { labels[$0] ?? EngineLabels.label(for: $0) } ?? "Tool Not Recorded"
                groups.append(MemberGroup(engine: key, title: title, members: [member]))
            }
        }
        return groups
    }

    private func chipRow(_ ids: [String], selection: Binding<String?>) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: ClutchSpacing.tight) {
                ForEach(ids, id: \.self) { id in
                    Button {
                        selection.wrappedValue = id
                    } label: {
                        EngineChip(id: id, selected: selection.wrappedValue == id, label: labels[id])
                    }
                    .buttonStyle(.plain)
                    .clutchFocusRing()
                    .accessibilityIdentifier("clutch-host-project-engine-\(id)")
                }
            }
        }
    }

    private func addRow(_ session: AcpSessionInfo) -> some View {
        let added = members.contains { $0.sessionId == session.sessionId && $0.engine == engine }
        return Button {
            Task { await add(session) }
        } label: {
            HStack(spacing: ClutchSpacing.base) {
                Image(systemName: added ? "checkmark.circle.fill" : "plus.circle")
                    .foregroundStyle(added ? ClutchColor.success : ClutchColor.accent)
                VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                    Text(session.displayTitle)
                        .font(ClutchFont.body)
                        .foregroundStyle(ClutchColor.textPrimary)
                    if let cwd = session.cwd, !cwd.isEmpty {
                        Text(cwd)
                            .font(ClutchFont.caption)
                            .foregroundStyle(ClutchColor.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .clutchFocusRing()
        .disabled(added)
        .accessibilityIdentifier("clutch-host-project-add-\(engine)-\(session.sessionId)")
    }

    private func memberRow(_ member: SessionsClient.ProjectMember) -> some View {
        Button {
            let session = sessions.first { $0.sessionId == member.sessionId && engine == (member.engine ?? "") }
                ?? AcpSessionInfo(sessionId: member.sessionId, title: member.title)
            onOpen(member.engine ?? engine, session)
        } label: {
            HStack(spacing: ClutchSpacing.base) {
                if let id = member.engine {
                    EngineChip(id: id, label: labels[id])
                }
                VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                    Text(member.title ?? "Thread")
                        .font(ClutchFont.body)
                        .foregroundStyle(ClutchColor.textPrimary)
                    Text(member.engine == nil
                         ? "Saved before its tool was recorded.\u{00A0} Add it again from that tool to keep them apart."
                         : EngineLabels.label(for: member.engine ?? ""))
                        .font(ClutchFont.caption)
                        .foregroundStyle(ClutchColor.textSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                if member.archived == true {
                    Text("Archived")
                        .font(ClutchFont.microStrong)
                        .foregroundStyle(ClutchColor.textSecondary)
                }
            }
        }
        .buttonStyle(.plain)
        .clutchFocusRing()
        .disabled(member.engine == nil)
        .accessibilityIdentifier("clutch-host-project-member-\(member.engine ?? "unknown")-\(member.sessionId)")
    }

    private func loadCatalog() async {
        do {
            let catalog = try await EngineCatalogClient(host: host).fetch()
            guard !Task.isCancelled else { return }
            let choices = catalog.availableEngines.filter(\.supportsThreads)
            var seen = Set<String>()
            engines = choices.compactMap { seen.insert($0.id).inserted ? $0.id : nil }
            for choice in choices { labels[choice.id] = choice.label }
            if engine.isEmpty || !engines.contains(engine) { engine = engines.first ?? "" }
        } catch {
            guard !Task.isCancelled else { return }
            engines = host.isMiniMaxCodeOnly ? ["mcode", "muse", "zcode"] : EngineIds.all
            if engine.isEmpty { engine = engines.first ?? "" }
        }
    }

    private func loadMembers() async {
        loadingMembers = true
        defer { loadingMembers = false }
        do {
            let page = try await SessionsClient(host: host).projectMembers(projectId: project.id)
            guard !Task.isCancelled else { return }
            members = page.members
            memberStatus = nil
        } catch {
            guard !Task.isCancelled else { return }
            memberStatus = "Couldn’t read this project’s threads."
        }
    }

    private func loadSessions() async {
        guard !engine.isEmpty else { return }
        let requested = engine
        loadingSessions = true
        defer { if engine == requested { loadingSessions = false } }
        do {
            let page = try await SessionsClient(host: host).listPage(engine: requested, limit: SessionsClient.SessionListLimit.initial)
            guard !Task.isCancelled, engine == requested else { return }
            sessions = page.sessions
            loadedEngine = requested
            sessionStatus = nil
        } catch {
            guard !Task.isCancelled, engine == requested else { return }
            sessions = []
            loadedEngine = requested
            sessionStatus = "Couldn’t load threads for this tool."
        }
    }

    private func add(_ session: AcpSessionInfo) async {
        let requested = engine
        do {
            let title: String?? = {
                guard let stored = session.title?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty else {
                    return nil
                }
                return .some(stored)
            }()
            _ = try await SessionsClient(host: host).updateMeta(
                sessionId: session.sessionId,
                projectId: .some(project.id),
                title: title,
                engine: requested
            )
            guard !Task.isCancelled else { return }
            reload += 1
        } catch {
            guard !Task.isCancelled else { return }
            writeFailed = true
        }
    }

    private struct MemberGroup {
        var engine: String
        var title: String
        var members: [SessionsClient.ProjectMember]
    }
}
