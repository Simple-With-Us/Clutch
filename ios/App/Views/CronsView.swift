import SwiftUI

/// The reminders the host's sessions hold: what will fire, in which
/// thread, and when.  Creating asks the owning thread's engine to make
/// the reminder through the sidecar, and the list the owner reads back
/// is the host's schedule projection, so a row here is a reminder the
/// host really holds.
public struct CronsView: View {
    public var host: ClutchHost

    @State private var deepSeekSessions: [AcpSessionInfo] = []
    @State private var miniMaxSessions: [AcpSessionInfo] = []
    @State private var isLoadingSessions = false
    @State private var crons: [CronItem] = []
    @State private var phase: Phase = .idle
    @State private var deletedDuringLoad: Set<String> = []
    @State private var showCreate = false
    @State private var actionError: String?
    @State private var lastCheckedAt: Date?

    enum Phase: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    public init(host: ClutchHost) {
        self.host = host
    }

    private var sessions: [AcpSessionInfo] {
        var seen: Set<String> = []
        return AcpSessionInfo.newestFirst(deepSeekSessions + miniMaxSessions).filter {
            seen.insert($0.sessionId).inserted
        }
    }

    public var body: some View {
        let sessions = self.sessions
        let selectableSessions = sessions.filter { $0.archived != true }
        let sessionTitles = Dictionary(uniqueKeysWithValues: sessions.map { ($0.sessionId, $0.displayTitle) })
        Group {
            if crons.isEmpty {
                switch phase {
                case .idle, .loading:
                    ProgressView("Loading Reminders…")
                case .failed(let message):
                    ContentUnavailableView {
                        Label("Reminders Unavailable", systemImage: "clock.badge.exclamationmark")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Try Again") { Task { await reload() } }
                    }
                case .ready:
                    ContentUnavailableView("No Reminders", systemImage: "clock", description: Text("Reminders a thread creates for itself will show here."))
                }
            } else {
                List {
                    if case .failed(let message) = phase {
                        Section {
                            Label("Showing Last Loaded Reminders", systemImage: "exclamationmark.triangle")
                                .accessibilityHint(message)
                            Button("Try Again") { Task { await reload() } }
                        }
                    }
                    Section {
                        ForEach(crons) { cron in
                            reminderRow(cron, threadTitle: sessionTitles[cron.sessionId] ?? cron.sessionId)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("Delete", role: .destructive) {
                                        Task { await delete(cron) }
                                    }
                                    .disabled(phase != .ready)
                                }
                        }
                    } footer: {
                        if let lastCheckedAt {
                            Text("The host provides the schedule and current status, checked \(Self.runDate.string(from: lastCheckedAt)).\u{00A0} Previous run results are unavailable.")
                        } else {
                            Text("The host provides the schedule and current status.\u{00A0} Previous run results are unavailable.")
                        }
                    }
                }
            }
        }
        .navigationTitle("Reminders")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Reminder", systemImage: "plus") { showCreate = true }
                    .disabled(selectableSessions.isEmpty || phase != .ready)
            }
        }
        .sheet(isPresented: $showCreate) {
            CronCreateView(host: host, sessions: selectableSessions) {
                Task { await load() }
            }
        }
        .alert("Reminder Action Failed", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
        .task { await reload() }
        .refreshable { await reload() }
    }

    private func reminderRow(_ cron: CronItem, threadTitle: String) -> some View {
        let isOverdue = cron.state == "overdue"
        return VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
            Text(cron.prompt)
                .font(ClutchFont.body)
            Label(threadTitle, systemImage: "bubble.left")
                .font(.caption)
                .foregroundStyle(.secondary)
            Label(
                isOverdue ? (cron.overdueLabel(now: Date()) ?? "Overdue") : "Scheduled",
                systemImage: isOverdue ? "exclamationmark.triangle" : "clock"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(isOverdue ? ClutchColor.warning : ClutchColor.textSecondary)
            if let scheduled = cron.scheduledDate {
                LabeledContent(isOverdue ? "Was Due" : "Next Run", value: Self.runDate.string(from: scheduled))
                    .font(.caption)
            }
            Text(cron.ruleLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, ClutchSpacing.tight)
    }

    private static let runDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.timeZone = TimeZone(identifier: "America/Chicago")
        formatter.dateFormat = "MMM d, yyyy 'at' h:mm a"
        return formatter
    }()

    private func reload() async {
        async let loadTargets: Void = loadEligibleSessions()
        await load()
        await loadTargets
    }

    private func loadEligibleSessions() async {
        guard !isLoadingSessions else { return }
        isLoadingSessions = true
        defer { isLoadingSessions = false }
        let client = SessionsClient(host: host)
        let limit = SessionsClient.SessionListLimit.maximum
        // Both providers share the DSH schedule service. The sidebar may be
        // listing an unrelated ACP engine, so discover targets on this host.
        // Archived threads still supply titles for their existing reminders.
        async let deepSeek = try? client.list(engine: "deepseek", limit: limit, includingArchived: true)
        async let miniMax = try? client.list(engine: "minimax", limit: limit, includingArchived: true)
        let (deepSeekResult, miniMaxResult) = await (deepSeek, miniMax)
        guard !Task.isCancelled else { return }
        if let deepSeekResult { deepSeekSessions = deepSeekResult }
        if let miniMaxResult { miniMaxSessions = miniMaxResult }
    }

    private func load() async {
        guard phase != .loading else { return }
        phase = .loading
        deletedDuringLoad = []
        defer {
            if Task.isCancelled, phase == .loading { phase = crons.isEmpty ? .idle : .ready }
        }
        do {
            let result = try await SessionsClient(host: host).crons()
            guard !Task.isCancelled else { return }
            crons = result.filter { !deletedDuringLoad.contains($0.id) }.sorted {
                ($0.scheduledDate ?? .distantFuture) < ($1.scheduledDate ?? .distantFuture)
            }
            lastCheckedAt = Date()
            phase = .ready
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    private func delete(_ cron: CronItem) async {
        do {
            try await SessionsClient(host: host).deleteCron(sessionId: cron.sessionId, id: cron.cronId)
            if phase == .loading { deletedDuringLoad.insert(cron.id) }
            crons.removeAll { $0.id == cron.id }
        } catch {
            actionError = error.localizedDescription
        }
    }
}

/// The create sheet: a thread to own the reminder, what it should say,
/// and when.  Fixed-rate reminders start at five minutes, the floor the
/// schedule service itself enforces.
private struct CronCreateView: View {
    var host: ClutchHost
    var sessions: [AcpSessionInfo]
    var onCreated: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var sessionId: String = ""
    @State private var prompt = ""
    @State private var ruleKind = "after"
    @State private var minutes = 60
    @State private var saving = false
    @State private var saveError: String?

    private var canCreate: Bool {
        !saving && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            sessions.contains { $0.sessionId == sessionId }
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Thread", selection: $sessionId) {
                    ForEach(sessions) { session in
                        Text(session.displayTitle).tag(session.sessionId)
                    }
                }
                TextField("Reminder", text: $prompt, axis: .vertical)
                Picker("When", selection: $ruleKind) {
                    Text("After").tag("after")
                    Text("Every").tag("every")
                }
                .pickerStyle(.segmented)
                Stepper(value: $minutes, in: ruleKind == "every" ? 5...1440 : 1...1440, step: 5) {
                    Text("\(minutes) minutes")
                }
                if let saveError {
                    Text(saveError)
                        .font(ClutchFont.caption)
                        .foregroundStyle(ClutchColor.danger)
                }
            }
            .navigationTitle("New Reminder")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Create") { Task { await create() } }
                        .disabled(!canCreate)
                }
            }
            .onAppear {
                if sessionId.isEmpty { sessionId = sessions.first?.sessionId ?? "" }
            }
        }
    }

    private func create() async {
        guard canCreate else { return }
        saving = true
        saveError = nil
        let seconds = minutes * 60
        let rule: [String: Any] = ruleKind == "every" ? ["everySeconds": seconds] : ["afterSeconds": seconds]
        do {
            _ = try await SessionsClient(host: host).createCron(
                sessionId: sessionId,
                prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                rule: rule
            )
            onCreated()
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
        saving = false
    }
}
