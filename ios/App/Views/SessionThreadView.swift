import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
#if canImport(PhotosUI)
import PhotosUI
#endif

/// One rendered turn in a native MiniMax Code thread.
struct ThreadBubbleItem: Identifiable, Equatable {
    enum Role: Equatable {
        case user
        case assistant
        case tool

        /// The shared role vocabulary, so the phone and the Mac say the
        /// same words about the same message.
        var messageRole: MessageRole {
            switch self {
            case .user: return .user
            case .assistant: return .assistant
            case .tool: return .tool
            }
        }
    }

    var id: String
    var role: Role
    var text: String
    /// Tool status (`running` / `completed` / `failed`) for `.tool` bubbles.
    var toolStatus: String? = nil
    /// The call this one ran under, when a tool ran other tools.
    var toolParentId: String? = nil
    /// The id of the call, for a `.tool` bubble.
    var toolCallId: String? = nil
    /// What the tool was asked to do, as the engine wrote it.
    var toolInput: String? = nil
    /// What the tool answered, as the engine wrote it.
    var toolOutput: String? = nil
    var recordedAt: Date? = nil
    var toolResultAt: Date? = nil
}

@MainActor
@Observable
final class SessionThreadModel {
    enum Phase: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    private let host: ClutchHost
    private let client: SessionsClient
    /// How the thread's history is read.
    ///
    /// The default reads it from the host.  A test reads it from a stub,
    /// so a check of the thread can be driven against a snapshot the
    /// test chooses:  the host's history carries no prompt id, so the
    /// only way to say which prompt belongs to this attempt is to see
    /// what the host showed before it and what it shows now.
    private let loadHistory: (String, String?, String, Int) async throws -> SessionsClient.LoadedSession
    private let session: AcpSessionInfo
    private let streamTurn: (ChatSessionClient, String) -> AsyncThrowingStream<ChatStreamEvent, Error>
    /// Where the unsent draft survives a relaunch.
    private let draftDirectory: URL?
    private var draftSaveTask: Task<Void, Never>?
    /// Bumped on every draft change.  A debounced write carries the
    /// generation it captured, and the store refuses any write older
    /// than the newest it has seen for the thread.
    private var draftSaveGeneration = 0

    /// Sidecar chat id for the loaded thread; swapped on every send so the
    /// next turn continues the same conversation.
    private var chatId: String?
    private var cwd: String?
    /// The durable ACP id, which is what a reload resumes from.
    private var remoteSessionId: String

    var phase: Phase = .idle
    var bubbles: [ThreadBubbleItem] = []
    private(set) var committedMessageIDs: Set<String> = []
    /// The next message being composed.  Changes are kept behind a short
    /// debounce, so leaving the thread or relaunching the app finds the
    /// words still there without table work on every keystroke; clearing
    /// the composer saves at once, so a sent draft never resurrects.
    var draft = "" {
        didSet {
            guard draft != oldValue else { return }
            draftSaveGeneration += 1
            let generation = draftSaveGeneration
            draftSaveTask?.cancel()
            if draft.isEmpty {
                DraftStore.save("", hostId: host.id, sessionId: session.sessionId, in: draftDirectory, generation: generation)
                return
            }
            let text = draft
            let hostId = host.id
            let sessionId = session.sessionId
            let directory = draftDirectory
            draftSaveTask = Task {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                await Task.detached(priority: .utility) {
                    DraftStore.save(text, hostId: hostId, sessionId: sessionId, in: directory, generation: generation)
                }.value
            }
        }
    }

    /// Text a failed steer gives back, waiting for the
    /// view to fold into the composer.  The view owns that fold because
    /// dictation rebuilds the field from its base while it records.
    var pendingRestore: String?

    /// Writes the draft now instead of at the debounce tick, for the
    /// moment the thread goes off screen.  The generation bump comes
    /// first, so a debounced write already in flight loses to this one.
    func flushDraft() {
        draftSaveGeneration += 1
        draftSaveTask?.cancel()
        draftSaveTask = nil
        DraftStore.save(draft, hostId: host.id, sessionId: session.sessionId, in: draftDirectory, generation: draftSaveGeneration)
    }
    var isSending = false
    var activeReplyId: String?
    var runStartedAt: Date?
    private(set) var turnMetrics: [String: AcpTurnMetrics] = [:]
    private(set) var latestTurnMetrics: AcpTurnMetrics?
    private var didLoadInitialTurnMetrics = false
    var thoughtLine: String?
    var sendError: String?
    /// The engine's execution plan, as it last reported it.
    var plan: [AcpPlanEntry] = []
    /// Whether the sidecar reported the running turn accepts steering.
    var supportsSteering = false
    struct QueuedTurn: Identifiable {
        let id = UUID()
        let text: String
        let choice: RolePresetChoice
        let images: [ChatAttachment]
        let remoteSessionId: String
    }

    /// The turn that failed last, so the transcript can offer a retry on
    /// the message that failed and on no other.
    struct FailedTurn: Equatable {
        /// The user bubble the failed turn belongs to.
        let bubbleId: String
        let text: String
        let images: [ChatAttachment]
        let modelId: String?
        let effort: String?
        /// What the failure said about delivery:  a certain failure never
        /// reached the sidecar, an uncertain one may have.
        let delivery: FailedTurnDelivery
    }
    private(set) var failedTurn: FailedTurn?
    /// Whether the failed turn can be sent again.  A turn whose delivery
    /// is uncertain cannot:  the sidecar may have taken it and be running
    /// it now, and a second send would run the same prompt twice.
    var canRetryFailedTurn: Bool {
        failedTurn?.delivery == .certain
    }
    /// The delivery of the turn that failed on this bubble, or nil when
    /// this bubble is not the turn that failed.
    func failedTurnDelivery(for bubbleId: String) -> FailedTurnDelivery? {
        guard let failed = failedTurn, failed.bubbleId == bubbleId else { return nil }
        return failed.delivery
    }
    /// The words a retry is carrying, so a retry that certainly never
    /// reached the sidecar can hand them back the way a failed steer does.
    private var retryingTurnText: String?

    private(set) var queuedTurns: [QueuedTurn] = []
    private(set) var queuePaused = false
    private(set) var submittingQueuedTurn: UUID?
    /// How many history entries the sidecar replayed.  At the client's
    /// load cap this is also the "earlier history isn't loaded" flag.
    var historyCount = 0
    fileprivate static let historyLimit = 200
    /// Bumped on turn end and on permission arrival, so haptics have a
    /// value to fire on.
    var turnTick = 0
    var permissionTick = 0
    /// Bumped when a turn starts, so the send haptic lands once per send.
    var sendTick = 0
    /// Bumped when the owner stops a turn, so the stop haptic lands once.
    var stopTick = 0
    /// The permission requests the engine is waiting on, oldest first.
    ///
    /// The engine asks one question at a time, but a second request can land
    /// before the first is answered.  The queue keeps the earlier one on
    /// screen instead of dropping it behind the newer card, where it would
    /// only be answered by the fallback timer.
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

    /// Whether an answer can travel: the sidecar chat id is what the
    /// answer rides on, and it exists only once the turn has started.
    var canAnswerPermissions: Bool { chatId != nil }
    /// Images attached to the next turn, the way the web canvas attaches
    /// files to a message.
    var attachments: [ChatAttachment] = []

    /// What the engine last said about this thread's context window, and
    /// whether it offers compaction.  Nil until it reports either.
    var contextControls: MuseContextControls?
    /// The newest usage record the stream carried, for the context panel.
    var latestUsage: AcpSessionUsage?

    /// The context panel's split, when the engine named a window: from
    /// the live usage when it has one, else from the controls' totals.
    var contextBreakdown: ContextBreakdown? {
        if let breakdown = latestUsage?.contextBreakdown { return breakdown }
        guard let controls = contextControls,
              let used = controls.contextUsedTokens,
              let window = controls.contextWindow, window > 0 else { return nil }
        return ContextBreakdown(window: window, segments: [
            ContextSegment(kind: .input, tokens: min(max(used, 0), window)),
            ContextSegment(kind: .free, tokens: max(window - max(used, 0), 0)),
        ])
    }

    /// Whether the owner can compact this thread by hand right now.
    var canCompactContext: Bool {
        contextControls?.supportsCompaction == true && !isSending && phase == .ready
    }

    /// Ask the engine to compact this thread now, the same "/compact"
    /// turn the Mac workspace sends.  The turn itself is the note the
    /// thread carries about it.
    func compactContext() {
        guard canCompactContext else { return }
        // The compact turn is not the owner's next message: their draft
        // and their attachments stay exactly as they left them, the way
        // the Mac workspace already treats its own compact send.
        let savedDraft = draft
        let savedAttachments = attachments
        draft = "/compact"
        attachments = []
        send()
        draft = savedDraft
        attachments = savedAttachments
    }

    /// The engine this thread runs on (`mcode` for MiniMax Code, `muse` for
    /// Muse Code).  Set when the thread is opened, and what the catalog is
    /// filtered by.
    var engine: String = "mcode"
    /// The picked model, by the id the catalog published.
    var modelId: String?
    /// The picked reasoning effort, by the level the catalog published.
    var effort: String?
    /// The host's engine catalog, for the model and effort pickers.
    var catalog: EngineCatalog?

    private var sendTask: Task<Void, Never>?

    init(
        host: ClutchHost,
        session: AcpSessionInfo,
        engine: String = "mcode",
        draftDirectory: URL? = nil,
        streamTurn: @escaping (ChatSessionClient, String) -> AsyncThrowingStream<ChatStreamEvent, Error> = {
            $0.stream(prompt: $1)
        },
        loadHistory: ((String, String?, String, Int) async throws -> SessionsClient.LoadedSession)? = nil
    ) {
        let client = SessionsClient(host: host)
        self.host = host
        self.client = client
        self.session = session
        self.streamTurn = streamTurn
        self.engine = engine
        self.remoteSessionId = session.sessionId
        self.cwd = session.cwd
        self.latestUsage = session.usage
        self.draftDirectory = draftDirectory
        self.draft = DraftStore.draft(hostId: host.id, sessionId: session.sessionId, in: draftDirectory)
        self.loadHistory = loadHistory ?? { sessionId, cwd, engine, limit in
            try await client.load(sessionId: sessionId, cwd: cwd, engine: engine, limit: limit)
        }
    }

    /// The engine's models, as the catalog published them.
    var models: [EngineModel] {
        catalog?.descriptor(engine)?.models ?? []
    }

    /// The engine's effort levels, as the catalog published them.
    var effortLevels: [String] {
        catalog?.descriptor(engine)?.effortLevels ?? []
    }

    var reportedModel: String? { latestTurnMetrics?.model ?? latestUsage?.model ?? session.model }
    var reportedProvider: String? { latestTurnMetrics?.provider ?? latestUsage?.provider ?? session.provider }

    /// Load the catalog so the pickers can show what this host really
    /// offers.  A failure is not fatal: the thread still works, the pickers
    /// just stay empty.
    ///
    /// The catalog's first row is only the *default* the picker shows; it is
    /// not sent with a turn unless the owner picked it.  A resumed thread
    /// keeps the model and effort it was created with, and sending a
    /// default would silently switch it.
    func loadCatalog() async {
        guard catalog == nil else { return }
        catalog = try? await EngineCatalogClient(host: host).fetch(engine: engine)
    }

    func load() async {
        guard phase == .idle || isFailed else { return }
        await fetch()
    }

    /// Pull-to-refresh on the transcript, matching the Mac chat pane.  Forces a
    /// reload even when a thread is already open, so a turn that finished on
    /// the Mac shows up on the phone without leaving the thread.
    func reload() async {
        guard !isSending else { return }
        await fetch()
    }

    /// Checks the thread after an uncertain delivery, so the words of
    /// the turn are never lost.
    ///
    /// A reload replaces the transcript with the host's history, so the
    /// turn that failed may or may not be in it.  The host's history
    /// carries no id for a prompt, so the check cannot tell this
    /// attempt from another turn that carried the same words:  a client
    /// on another device may have sent the same words while the check
    /// was running.  A check that read such a prompt as this attempt
    /// would clear a turn that may still be running, so the check never
    /// says the host took the turn.  It says what the host's history
    /// carries:  the words of the attempt, or none of them.
    ///
    /// A history that carries the words leaves them in the transcript as
    /// the host's own copy, so the failed bubble is not added a second
    /// time.  A history that does not carry them leaves the turn's words
    /// only in the local bubble, so that bubble is put back.  Either way
    /// the turn stays uncertain, the words are kept, and the owner is
    /// sent to the host.  A history too short to hold every turn cannot
    /// say anything, and a history that never arrived has nothing to
    /// read.
    func checkFailedTurnAgainstThread() async {
        guard let failed = failedTurn, failed.delivery == .uncertain else { return }
        let text = failed.text
        let historyLoaded = await fetch()
        // After the reload the transcript is the host's own history, so
        // the prompts in it are the host's prompts.  The failed turn's
        // own bubble is the local copy of the attempt, so it does not
        // count as the host's words either.
        let hostHasTheWords = historyLoaded
            && ThreadCheck.hasTheWords(
                in: Self.userPromptTexts(in: bubbles, excluding: failed.bubbleId),
                text: text
            )
        let outcome = ThreadCheck.outcome(
            hostHasTheWords: hostHasTheWords,
            historyMayBeTruncated: historyCount >= Self.historyLimit,
            historyLoaded: historyLoaded
        )
        switch outcome {
        case .hostHasTheWordsButNotThisTurn:
            // The host's history carries these words, but nothing ties
            // them to this attempt:  the host's history carries no id for
            // a prompt, so another client may have sent the same words.
            // The turn may still be running, so it stays uncertain:  no
            // retry is offered and the owner is sent to the host to
            // look.  The words are already in the transcript as the
            // host's own copy, so the failed bubble is not added a
            // second time.
            sendError = "The host's history shows these words, but the check cannot tell whether this is the turn that failed.\u{00A0} It may still be running, so it cannot be sent again from here."
        case .hostHasNotShownTheTurn:
            // The host's history arrived and does not carry these words:
            // the host may have taken the turn and not shown it yet, so
            // the turn stays uncertain.  The words are only in the local
            // bubble now, so that bubble is put back:  the transcript
            // keeps them, no retry is offered, and the owner is sent to
            // the host to look.
            if !bubbles.contains(where: { $0.id == failed.bubbleId }) {
                bubbles.append(ThreadBubbleItem(id: failed.bubbleId, role: .user, text: text))
            }
            sendError = "The host has not shown this turn.\u{00A0} It may still be running, so it cannot be sent again from here."
        case .historyTooShortToTell:
            sendError = "The thread history is too long to confirm this turn.\u{00A0} Check the host before sending it again."
        case .historyUnavailable:
            // The history never arrived, so the transcript on screen is
            // still the one that holds this turn's own words.  Read as
            // the host's truth it would claim the host took the turn and
            // drop the words, so the delivery stays uncertain and the
            // owner is sent to the host to look.
            sendError = "The thread history was not available, so this turn could not be checked.\u{00A0} Check the host before sending it again."
        }
    }

    /// Reloads the transcript from the host.
    ///
    /// The answer says whether a fresh history actually arrived.  A
    /// reload that is already running, or that fails, leaves the
    /// transcript on screen exactly as it was, and the words of the turn
    /// that failed are still in it.  A caller that reads that transcript
    /// as the host's truth reads its own optimistic bubble back.
    @discardableResult
    private func fetch() async -> Bool {
        guard phase != .loading else { return false }
        phase = .loading
        do {
            let loaded = try await loadHistory(
                remoteSessionId, session.cwd, engine, Self.historyLimit
            )
            let replay = Self.bubbles(from: loaded.history)
            let historyMayBeTruncated = loaded.history.count >= Self.historyLimit
            if loaded.remoteSessionId == remoteSessionId {
                turnMetrics = Self.metricsAfterReload(
                    turnMetrics, previous: bubbles, replay: replay,
                    historyMayBeTruncated: historyMayBeTruncated || historyCount >= Self.historyLimit
                )
            } else {
                turnMetrics.removeAll()
                latestTurnMetrics = nil
            }
            if !didLoadInitialTurnMetrics, let report = session.initialTurnMetrics {
                let prompts = replay.filter { $0.role == .user }
                didLoadInitialTurnMetrics = true
                if loaded.remoteSessionId == session.sessionId, !historyMayBeTruncated,
                   prompts.count == 1, let first = prompts.first {
                    turnMetrics[first.id] = report
                    if latestTurnMetrics == nil { latestTurnMetrics = report }
                }
            }
            chatId = loaded.chatId
            // The sidecar does not echo cwd back, so keep the one we asked
            // for; a reload without it fails every thread outside $HOME.
            cwd = loaded.cwd
            remoteSessionId = loaded.remoteSessionId
            bubbles = replay
            committedMessageIDs = Set(replay.filter { $0.role != .tool }.map(\.id))
            if let carriedControls = loaded.contextControls { contextControls = carriedControls }
            historyCount = loaded.history.count
            // The plan is a state, not a line of the transcript: the last
            // plan the thread carried is the one the engine last reported.
            // A reload that carries no plan keeps the one on screen: the
            // transcript is a tail slice, and a plan written before it
            // would otherwise vanish from under the owner.
            if let carried = loaded.history.last(where: { $0.isPlan })?.plan {
                plan = carried
            }
            // A thread that opens again has nothing left to refuse: the
            // last refusal was about a thread that would not open.
            sendError = nil
            phase = .ready
            return true
        } catch {
            phase = .failed(error.localizedDescription)
            return false
        }
    }

    func send(preset: RolePresetResolution? = nil) {
        send(queued: nil, preset: preset)
    }

    private func send(queued: QueuedTurn?, preset: RolePresetResolution? = nil) {
        // A retry is the one send that can hand its words back to the
        // composer, and it says so here, before a guard can drop the turn.
        let retryText = retryingTurnText
        retryingTurnText = nil
        let prompt = queued?.text ?? draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isSending, preset?.canSend != false else { return }
        // A thread that is not open has nowhere to send to.  The tap used
        // to vanish here, so the refusal says what happened instead.
        guard phase == .ready else {
            if case .failed = phase {
                sendError = "This thread did not open, so the message was not sent.\u{00A0} Reopen the thread and try again."
            } else {
                sendError = "This thread is still opening, so the message was not sent.\u{00A0} Try again in a moment."
            }
            return
        }
        let requested = queued?.choice ?? turnChoice(preset)
        let sentImages = queued?.images ?? attachments
        let client = turnClient(choice: requested, images: sentImages)
        guard fitsRequest(prompt, client: client) else {
            if queued != nil { queuePaused = true }
            // A retry the host will not take keeps its words:  the turn
            // goes back to the composer, so the owner can shrink it and
            // send it again instead of losing it.  The reason is already
            // on screen, because fitsRequest named it.
            if let retryText {
                restoreToComposer(retryText)
            }
            return
        }
        if queued == nil { draft = "" }
        sendError = nil
        // The last failure is over: the transcript offers its retry on the
        // turn that fails next, not on an old one.
        failedTurn = nil
        isSending = true
        // The turn is away, so the composer answers with a tap of its own.
        sendTick += 1
        runStartedAt = .now
        thoughtLine = nil
        // The capabilities belong to the turn that reported them, so a new
        // turn starts without steering until the sidecar says otherwise.
        supportsSteering = false
        let promptId = UUID().uuidString
        let userBubble = ThreadBubbleItem(id: promptId, role: .user, text: prompt, recordedAt: runStartedAt)
        submittingQueuedTurn = queued?.id
        if queued == nil { bubbles.append(userBubble) }
        TurnActivity.shared.runStarted(hostId: host.id, engine: engine, sessionId: session.sessionId, title: session.displayTitle)

        if queued == nil { attachments = [] }
        let replyId = UUID().uuidString
        activeReplyId = replyId
        var reply = ""
        var didFinish = false
        sendTask = Task {
            var pendingTurnMetrics: AcpTurnMetrics?
            var definitelyRejected = false
            // Set when the host says how the turn went:  a turn it
            // finished, or a refusal it named.  A stream that ends
            // without either leaves the outcome unknown, and the turn
            // is treated as one that may still be running on the host.
            var hostReportedOutcome = false
            // Set when the host produced something:  a message, a
            // thought, a tool call or a permission request.  A failure
            // after that is not a refusal, because the host took the
            // turn and worked on it.
            var hostProducedOutput = false
            // Set when a failure path below clears the submitting
            // queued turn itself: the post-loop unconfirmed-submission
            // warning keys off the submitting id, so it reads this
            // capture instead or it would never fire for those turns.
            var queuedSubmissionWasInFlight = false
            do {
                for try await event in streamTurn(client, prompt) {
                    guard !Task.isCancelled else { return }
                    switch event {
                    case .capabilities(let steering):
                        supportsSteering = steering
                    case .started(let id, _):
                        chatId = id
                    case .message(let text):
                        hostProducedOutput = true
                        acceptQueuedTurn(userBubble)
                        thoughtLine = nil
                        reply += text
                        upsert(replyId, text: reply)
                    case .thought(let text):
                        hostProducedOutput = true
                        thoughtLine = text
                    case .tool(let call):
                        hostProducedOutput = true
                        acceptQueuedTurn(userBubble)
                        upsertTool(
                            id: call.id,
                            name: call.name,
                            status: call.status,
                            parentId: call.parentId,
                            input: call.input,
                            output: call.output
                        )
                    case .permission(let request):
                        hostProducedOutput = true
                        acceptQueuedTurn(userBubble)
                        // The engine is blocked on this request until the
                        // answer goes back, so it is held on screen, put in
                        // the home list's "Needs You" section, and the owner
                        // is woken for it — a stalled approval is the one
                        // event a turn-end notification can never cover.
                        // A request that has already been answered has no
                        // card to answer, so it raises no activity row and
                        // no notification.  A request that is already on
                        // screen still has its card and still has the engine
                        // blocked on it, so the owner is woken for it again.
                        guard pendingPermissions.arrive(request).leavesACardToAnswer else { break }
                        permissionTick += 1
                        TurnActivity.shared.approvalArrived(
                            hostId: host.id,
                            engine: engine,
                            sessionId: session.sessionId,
                            requestId: request.requestId,
                            title: session.displayTitle
                        )
                        TurnNotifier.permissionRequest(
                            threadTitle: session.displayTitle,
                            payload: PermissionNotificationPayload.make(
                                hostId: host.id,
                                sessionId: chatId ?? remoteSessionId,
                                engine: engine,
                                requestId: request.requestId,
                                denyOptionId: request.denyOptionId
                            )
                        )
                    case .plan(let entries):
                        plan = entries
                    case .done(let stopReason, _, let remote):
                        hostReportedOutcome = true
                        if stopReason != "cancelled" {
                            acceptQueuedTurn(userBubble)
                            committedMessageIDs.insert(promptId)
                            if !reply.isEmpty { committedMessageIDs.insert(replyId) }
                        }
                        if let remote, remote != remoteSessionId {
                            remoteSessionId = remote
                            turnMetrics.removeAll()
                            latestTurnMetrics = pendingTurnMetrics
                        }
                        let completed = stopReason == "endTurn" || stopReason == "end_turn"
                        if completed, let pendingTurnMetrics {
                            turnMetrics[promptId] = pendingTurnMetrics
                            // The ledger is this device's per-turn history:
                            // hosts publish session totals only, so a turn
                            // is recorded when it finishes here, keyed by
                            // its prompt id so replay cannot count it twice.
                            TurnUsageLedger.record(TurnUsageRecord(
                                hostKey: host.id.uuidString,
                                engine: engine,
                                sessionId: remoteSessionId,
                                promptId: promptId,
                                recordedAt: Date(),
                                metrics: pendingTurnMetrics
                            ))
                        }
                        pendingPermissions.clearAll()
                        TurnActivity.shared.approvalsCleared(hostId: host.id, engine: engine, sessionId: session.sessionId)
                        TurnActivity.shared.runEnded(hostId: host.id, engine: engine, sessionId: session.sessionId)
                        turnTick += 1
                        if stopReason != "cancelled" {
                            TurnNotifier.turnFinished(
                                threadTitle: session.displayTitle,
                                failed: !completed,
                                payload: TurnNotificationPayload.make(
                                    hostId: host.id, sessionId: remoteSessionId, engine: engine
                                )
                            )
                        }
                        didFinish = completed
                        if !completed && stopReason != "cancelled" {
                            // A turn that ended on a stop reason other
                            // than a completion is a failure the app
                            // already reports (TurnNotifier.turnFinished
                            // (failed: !completed)): record it too, or
                            // that failure has no row.  The host took
                            // the turn and then stopped on an error, so
                            // it is not a rejection before dispatch and
                            // the owner is sent to the thread.  A
                            // cancelled turn is not a failure and
                            // carries none.
                            recordFailedTurn(
                                bubbleId: promptId,
                                prompt: prompt,
                                images: sentImages,
                                modelId: requested.modelId,
                                effort: requested.effort,
                                delivery: TurnFailureDelivery.delivery(for: .endedEarly(stopReason))
                            )
                        }
                    case .turnMetrics(let metrics):
                        latestTurnMetrics = metrics
                        pendingTurnMetrics = metrics
                    case .usage(let usage):
                        latestUsage = usage
                    case .contextControls(let controls):
                        contextControls = controls
                    case .failed(let message):
                        hostReportedOutcome = true
                        didFinish = false
                        sendError = message
                        // A queued turn's bubble only reaches the
                        // transcript when the bridge accepts it, and a
                        // failure never gets accepted: put the bubble in
                        // now, or the failed turn is recorded against an
                        // id no row carries and the retry button never
                        // appears.  The queued item drops out with it,
                        // so the same words live in one place only.
                        if !bubbles.contains(where: { $0.id == promptId }) {
                            bubbles.append(userBubble)
                        }
                        if let queuedId = submittingQueuedTurn {
                            queuedSubmissionWasInFlight = true
                            submittingQueuedTurn = nil
                            removeQueuedTurn(queuedId)
                        }
                        // A failure the host names is a refusal only
                        // when it names it before it took the turn.  A
                        // failure after the host produced output means it
                        // took the turn and worked on it, so a retry
                        // would run the same prompt twice.
                        recordFailedTurn(
                            bubbleId: promptId,
                            prompt: prompt,
                            images: sentImages,
                            modelId: requested.modelId,
                            effort: requested.effort,
                            delivery: TurnFailureDelivery.delivery(
                                for: hostProducedOutput ? .endedEarly(message) : .refused(message)
                            )
                        )
                        ErrorReporting.turnFailed(engine: engine, message: message)
                        pendingPermissions.clearAll()
                        TurnActivity.shared.approvalsCleared(hostId: host.id, engine: engine, sessionId: session.sessionId)
                        TurnActivity.shared.runEnded(hostId: host.id, engine: engine, sessionId: session.sessionId)
                        turnTick += 1
                        TurnNotifier.turnFinished(
                            threadTitle: session.displayTitle,
                            failed: true,
                            payload: TurnNotificationPayload.make(
                                hostId: host.id,
                                sessionId: remoteSessionId,
                                engine: engine
                            )
                        )
                    }
                }
                // The stream ended without the host saying anything
                // about how the turn went:  no event is not proof of
                // no send, so the sidecar may have taken the turn and
                // be running it now.
                if !hostReportedOutcome && !Task.isCancelled {
                    // A queued turn's bubble only reaches the
                    // transcript when the bridge accepts it, and a
                    // turn that never reported an outcome never gets
                    // accepted: put the bubble in now, or the failed
                    // turn is recorded against an id no row carries and
                    // the row never appears.  The queued item drops
                    // out with it, so the same words live in one place
                    // only.
                    if !bubbles.contains(where: { $0.id == promptId }) {
                        bubbles.append(userBubble)
                    }
                    if let queuedId = submittingQueuedTurn {
                        queuedSubmissionWasInFlight = true
                        submittingQueuedTurn = nil
                        removeQueuedTurn(queuedId)
                    }
                    recordFailedTurn(
                        bubbleId: promptId,
                        prompt: prompt,
                        images: sentImages,
                        modelId: requested.modelId,
                        effort: requested.effort,
                        delivery: TurnFailureDelivery.delivery(for: .silent)
                    )
                }
            } catch {
                // A stopped turn is not a failure: the owner asked for it,
                // so the surface says nothing about it.
                guard !Task.isCancelled else { return }
                didFinish = false
                switch error as? ChatClientError {
                case .badHost, .missingToken, .http(409): definitelyRejected = true
                default: break
                }
                // A failure that leaves the outcome unknown may have
                // reached the sidecar, so the owner is sent to the
                // thread instead of being handed a second send.
                let delivery = TurnFailureDelivery.delivery(for: error)
                // The failure's own words say what the host answered, so
                // they stay on screen.  The guidance for an uncertain
                // delivery is added to them, never instead of them.
                sendError = error.localizedDescription
                // A queued turn's bubble only reaches the
                // transcript when the bridge accepts it, and a
                // failure never gets accepted: put the bubble in
                // now, or the failed turn is recorded against an
                // id no row carries and the retry button never
                // appears.  The queued item drops out with it,
                // so the same words live in one place only.
                if !bubbles.contains(where: { $0.id == promptId }) {
                    bubbles.append(userBubble)
                }
                if let queuedId = submittingQueuedTurn {
                    queuedSubmissionWasInFlight = true
                    submittingQueuedTurn = nil
                    removeQueuedTurn(queuedId)
                }
                recordFailedTurn(
                    bubbleId: promptId,
                    prompt: prompt,
                    images: sentImages,
                    modelId: requested.modelId,
                    effort: requested.effort,
                    delivery: delivery
                )
                ErrorReporting.turnTransportFailed(engine: engine, error: error)
                // A retry that certainly never reached the sidecar gives
                // the words back, the way a failed steer does.
                if let retryText, delivery == .certain {
                    restoreToComposer(retryText)
                }
                TurnActivity.shared.runEnded(hostId: host.id, engine: engine, sessionId: session.sessionId)
                TurnActivity.shared.approvalsCleared(hostId: host.id, engine: engine, sessionId: session.sessionId)
            }
            guard !Task.isCancelled else { return }
            if !reply.isEmpty { upsert(replyId, text: reply) }
            thoughtLine = nil
            clearActiveRun()
            isSending = false
            if (submittingQueuedTurn != nil || queuedSubmissionWasInFlight) && !definitelyRejected {
                warnAboutUnconfirmedSubmission()
            }
            submittingQueuedTurn = nil
            if didFinish {
                if !queuePaused { sendNextQueuedTurn() }
            } else if !queuedTurns.isEmpty {
                queuePaused = true
                if sendError == nil {
                    sendError = "The turn ended early.\u{00A0} Your queued messages are paused."
                }
            }
        }
    }

    private func turnChoice(_ preset: RolePresetResolution?) -> RolePresetChoice {
        if let preset { return RolePresetChoice(modelId: preset.modelId, effort: preset.effort) }
        return RolePresetChoice(modelId: modelId, effort: effort)
    }

    private func turnClient(choice: RolePresetChoice, images: [ChatAttachment]) -> ChatSessionClient {
        // This thread has no CometChat mirror. An empty model keeps the
        // session's model unless the owner requested a change.
        ChatSessionClient(
            host: host,
            model: choice.modelId ?? "",
            sessionId: chatId,
            relayReceiverUid: "",
            engine: engine,
            cwd: cwd,
            effort: choice.effort,
            museOptions: engine == "muse" ? MuseLaunchPreferences.options(for: host) : nil,
            contextPolicy: engine == "muse" ? MuseContextPreferences.policy(for: host) : nil,
            images: images
        )
    }

    private func fitsRequest(_ prompt: String, client: ChatSessionClient) -> Bool {
        guard !client.images.isEmpty else { return true }
        if catalog?.model(engineId: engine, modelId: client.model)?.images == false {
            sendError = "This model does not support images.\u{00A0} Choose a model that supports images or remove them."
            return false
        }
        guard let body = try? client.requestBody(prompt: prompt), body.count <= ChatSessionClient.maxRequestBodyBytes else {
            sendError = "This message exceeds the host’s 1 MB request limit.\u{00A0} Shrink or remove an image to send it."
            return false
        }
        return true
    }

    func queueDraft(preset: RolePresetResolution? = nil) {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, isSending, preset?.canSend != false else { return }
        guard queuedTurns.count < 16 else {
            sendError = "The queue is full.\u{00A0} Remove a queued message before adding another."
            return
        }
        let choice = turnChoice(preset)
        guard fitsRequest(prompt, client: turnClient(choice: choice, images: attachments)) else { return }
        if queuedTurns.isEmpty { queuePaused = false }
        queuedTurns.append(QueuedTurn(
            text: prompt, choice: choice, images: attachments, remoteSessionId: remoteSessionId
        ))
        draft = ""
        attachments = []
    }

    func sendNextQueuedTurn() {
        guard !isSending, phase == .ready, let queued = queuedTurns.first else { return }
        guard queued.remoteSessionId == remoteSessionId else {
            sendError = "This message was queued for a different thread.\u{00A0} Edit it before sending here."
            queuePaused = true
            return
        }
        queuePaused = false
        send(queued: queued)
    }

    var canEditQueuedTurn: Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
    }

    func editQueuedTurn(_ id: UUID) -> Bool {
        guard canEditQueuedTurn, id != submittingQueuedTurn,
              let queued = queuedTurns.first(where: { $0.id == id }) else { return false }
        removeQueuedTurn(id)
        draft = queued.text
        attachments = queued.images
        modelId = queued.choice.modelId
        effort = queued.choice.effort
        return true
    }

    func removeQueuedTurn(_ id: UUID) {
        guard id != submittingQueuedTurn else { return }
        queuedTurns.removeAll { $0.id == id }
        if queuedTurns.isEmpty { queuePaused = false }
    }

    /// Puts the turn that failed back out, through the same path as any
    /// other turn, so a retry is reported and can fail exactly like the
    /// first attempt.
    func retryFailedTurn() {
        guard let failed = failedTurn, !isSending, phase == .ready else { return }
        // A turn whose delivery is uncertain must not be sent again:  the
        // sidecar may have taken it and be running it now, and a second
        // send would run the same prompt twice.
        guard failed.delivery == .certain else { return }
        // The retry goes out as the failed turn went out - the same words,
        // the same images, the same model and effort - and the thread's own
        // draft and picker are left where the owner put them.
        let savedDraft = draft
        let savedAttachments = attachments
        let savedModelId = modelId
        let savedEffort = effort
        draft = failed.text
        attachments = failed.images
        modelId = failed.modelId
        effort = failed.effort
        retryingTurnText = failed.text
        send()
        draft = savedDraft
        attachments = savedAttachments
        modelId = savedModelId
        effort = savedEffort
    }

    /// What the owner is told when the turn may still be running on
    /// the host:  the sidecar may have taken it, so the owner is sent
    /// to the thread instead of being handed a second send.
    private static let uncertainDeliveryMessage =
        "This turn may still be running on the host, so its delivery is uncertain.\u{00A0} Check the thread before sending it again."

    /// Records the turn that failed, with what the failure said about
    /// delivery.
    ///
    /// A failure that leaves the outcome unknown may have reached the
    /// sidecar, so the owner is sent to the thread instead of being
    /// handed a second send.
    private func recordFailedTurn(
        bubbleId: String,
        prompt: String,
        images: [ChatAttachment],
        modelId: String?,
        effort: String?,
        delivery: FailedTurnDelivery
    ) {
        failedTurn = FailedTurn(
            bubbleId: bubbleId,
            text: prompt,
            images: images,
            modelId: modelId,
            effort: effort,
            delivery: delivery
        )
        if delivery == .uncertain {
            // The reason the failure gave stays on screen; the guidance
            // is added to it, so the owner sees both what the host said
            // and what to do about it.
            let guidance = Self.uncertainDeliveryMessage
            sendError = sendError.map { $0 + "\n" + guidance } ?? guidance
        }
    }

    private func acceptQueuedTurn(_ prompt: ThreadBubbleItem) {
        guard let id = submittingQueuedTurn else { return }
        // The bridge announces its chat ID before applying the model and
        // effort. Keep the draft until it reports execution or completion.
        submittingQueuedTurn = nil
        removeQueuedTurn(id)
        bubbles.append(prompt)
    }

    private func warnAboutUnconfirmedSubmission() {
        let warning = "Check the thread before sending this queued message again."
        sendError = sendError.map { $0 + "\n" + warning } ?? warning
    }

    /// Injects the draft into the running turn when the sidecar allows it.
    func steerDraft() {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, isSending, supportsSteering, let chatId else { return }
        guard attachments.isEmpty else {
            sendError = "Send this draft with its images after the current turn."
            return
        }
        draft = ""
        let target = chatId
        let owner = host
        Task {
            do {
                try await ChatSessionClient.steer(host: owner, sessionId: target, text: prompt)
            } catch {
                sendError = error.localizedDescription
                // A steer that certainly never arrived gives the words
                // back; one whose outcome is unknown does not, or the
                // same correction would go twice.
                if SteerFailure.failedBeforeSend(error) {
                    restoreToComposer(prompt)
                }
            }
        }
    }

    /// Hands text to the view to fold into the composer.  The fold lives
    /// there, not here: while dictation records, the view rebuilds the
    /// field from its base on every transcript change, and a direct write
    /// to `draft` would be overwritten by the next rebuild.
    private func restoreToComposer(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if let pendingRestore, !pendingRestore.isEmpty {
            self.pendingRestore = value + "\n\n" + pendingRestore
        } else {
            pendingRestore = value
        }
    }

    /// Answer the permission request the engine is waiting on.
    ///
    /// The answer goes to the sidecar, which hands it to the engine.  The
    /// card is cleared either way: a request the sidecar could not answer
    /// is not one the engine will take an answer for later.
    func answerPermission(_ answer: AcpPermissionAnswer) {
        // An answer for a request that is gone, or for a turn that has not
        // started, has nowhere to go.  The tap used to vanish; each refusal
        // says what happened instead.
        guard let request = pendingPermissions.first else {
            sendError = "This permission request is no longer waiting for an answer, so the answer was not sent."
            return
        }
        guard let chatId else {
            sendError = "This turn has not started yet, so the answer was not sent.\u{00A0} Try again once the turn is running."
            return
        }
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
            ClutchLog.permissions.notice("permission answer delivered=\(answered, privacy: .public)")
            if answered {
                // The card only goes away once the answer is on its way, so a
                // failed answer can be tried again instead of stranding the
                // engine on a question nobody can see any more.
                //
                // The card that goes is the card the answer named, and the
                // activity state that goes with it is that request's own
                // state:  the request id says both, so the update is local
                // and takes nothing else with it.
                if pendingPermissions.acknowledge(requestId: answer.requestId) {
                    TurnActivity.shared.approvalAcknowledged(
                        hostId: host.id,
                        engine: engine,
                        sessionId: session.sessionId,
                        requestId: answer.requestId
                    )
                }
            } else {
                sendError = "The permission answer did not reach the engine."
                permissionAnswerFailures += 1
            }
        }
    }

    fileprivate func acceptPermissionSettlement(_ settlement: PermissionReviewSettlement) {
        guard settlement.hostId == host.id, settlement.chatId == chatId else { return }
        pendingPermissions.acknowledge(requestId: settlement.requestId)
    }

    /// Stop the in-flight turn: cancel on the sidecar, then drop the local
    /// stream.  A partial reply already on screen stays — it is what the
    /// agent had said when the stop landed.
    func stop() {
        guard isSending else { return }
        if let chatId {
            let host = self.host
            Task { await ChatSessionClient.cancel(host: host, sessionId: chatId) }
        }
        sendTask?.cancel()
        sendTask = nil
        thoughtLine = nil
        // A stopped turn cannot answer a question any more, so the card goes
        // with it rather than sitting there inviting an answer that lands
        // nowhere.
        pendingPermissions.clearAll()
        if submittingQueuedTurn != nil { warnAboutUnconfirmedSubmission() }
        submittingQueuedTurn = nil
        queuePaused = !queuedTurns.isEmpty
        supportsSteering = false
        TurnActivity.shared.approvalsCleared(hostId: host.id, engine: engine, sessionId: session.sessionId)
        TurnActivity.shared.runEnded(hostId: host.id, engine: engine, sessionId: session.sessionId)
        stopTick += 1
        clearActiveRun()
        isSending = false
    }

    private func clearActiveRun() {
        runStartedAt = nil
        activeReplyId = nil
    }

    /// Tool updates rewrite the card minted for that call, so a long-running
    /// tool shows one card moving running → completed, not a pile of rows.
    private func upsertTool(
        id: String,
        name: String,
        status: String,
        parentId: String?,
        input: String?,
        output: String? = nil
    ) {
        let key = id.isEmpty ? "tool-\(name)" : "tool-\(id)"
        if let index = bubbles.firstIndex(where: { $0.id == key }) {
            bubbles[index].toolStatus = status
            if !name.isEmpty { bubbles[index].text = name }
            if let parentId { bubbles[index].toolParentId = parentId }
            if let input { bubbles[index].toolInput = input }
            if let output { bubbles[index].toolOutput = output }
        } else {
            bubbles.append(ThreadBubbleItem(
                id: key,
                role: .tool,
                text: name.isEmpty ? "Tool call" : name,
                toolStatus: status,
                toolParentId: parentId,
                toolCallId: id.isEmpty ? nil : id,
                toolInput: input,
                toolOutput: output
            ))
        }
    }

    /// Streaming rewrites the tail bubble on every event, so match on the id
    /// we minted for this turn instead of appending a new one each chunk.
    private func upsert(_ id: String, text: String) {
        if let index = bubbles.firstIndex(where: { $0.id == id }) {
            bubbles[index].text = text
        } else {
            bubbles.append(ThreadBubbleItem(id: id, role: .assistant, text: text, recordedAt: .now))
        }
    }

    /// What follow-latest scrolls on: the tail bubble's identity and
    /// content, plus the thought line.
    ///
    /// The tail bubble is rewritten in place while a reply streams, so
    /// the key has to move on content, not just length: a same-length
    /// in-place correction would otherwise never fire the change the
    /// follow scroll waits on.  The hash only distinguishes successive
    /// values within one run, which is all the scroll key needs.
    nonisolated static func scrollKey(bubbles: [ThreadBubbleItem], thoughtLine: String?) -> String {
        "\(bubbles.last?.id ?? "")#\(bubbles.last?.text.hashValue ?? 0)#\(thoughtLine ?? "")"
    }

    var scrollKey: String { Self.scrollKey(bubbles: bubbles, thoughtLine: thoughtLine) }

    // MARK: - The find bar

    /// The matches for the words in the find bar.
    ///
    /// The thread redraws for many reasons — a reply streaming, a row
    /// arriving, a hover — and reading every row on each pass is work
    /// the owner waits for.  The index is kept until the needle or the
    /// thread changes under it.
    func findIndex(needle: String) -> ThreadFindIndex {
        let trimmed = needle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // Nothing to look for:  there is no index to keep and no
            // thread to hash for one.
            return ThreadFindIndex(rows: [], plan: [], needle: "")
        }
        let fingerprint = findFingerprint
        if let cached = findIndexCache, cached.needle == trimmed, cached.fingerprint == fingerprint {
            return cached.index
        }
        let index = ThreadFindIndex(rows: findRows, plan: findPlanEntries, needle: trimmed)
        findIndexCache = (needle: trimmed, fingerprint: fingerprint, index: index)
        return index
    }

    /// The index the thread is holding, and the needle and the thread it
    /// was built for.
    @ObservationIgnored
    private var findIndexCache: (needle: String, fingerprint: Int, index: ThreadFindIndex)?

    /// The transcript as the find bar sees it.
    private var findRows: [ThreadFindIndex.Row] {
        bubbles.map { bubble in
            ThreadFindIndex.Row(
                id: bubble.id,
                text: bubble.text,
                toolInput: bubble.toolInput,
                toolOutput: bubble.toolOutput
            )
        }
    }

    /// The plan as the find bar sees it.
    private var findPlanEntries: [ThreadFindIndex.PlanEntry] {
        plan.map { ThreadFindIndex.PlanEntry(id: $0.id, content: $0.content) }
    }

    /// A fingerprint of what the find bar searches.
    ///
    /// The index is kept until the thread changes under it, and this is
    /// what says whether it has.  Every row is read, because a live
    /// thread moves in more than one place:  a reply grows at its end, a
    /// tool card fills in behind it, and the engine replaces the plan
    /// whole.  The words are hashed and not copied, so the cost is one
    /// pass over the thread and not a second copy of it.
    private var findFingerprint: Int {
        var hasher = Hasher()
        for bubble in bubbles {
            hasher.combine(bubble.id)
            hasher.combine(bubble.text)
            hasher.combine(bubble.toolInput)
            hasher.combine(bubble.toolOutput)
        }
        for entry in plan {
            hasher.combine(entry.id)
            hasher.combine(entry.content)
        }
        return hasher.finalize()
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    /// The parents map: which call each tool call ran under.
    ///
    /// Built once for the whole transcript, because a row is asked for its
    /// depth and a thread can carry hundreds of rows.
    var toolParents: [String: String] {
        var parents: [String: String] = [:]
        for bubble in bubbles where bubble.role == .tool {
            guard let id = bubble.toolCallId, let parent = bubble.toolParentId else { continue }
            parents[id] = parent
        }
        return parents
    }

    /// The words of the reader's own prompts in a transcript.
    ///
    /// A bubble may be left out, and it is:  the failed turn's own
    /// bubble is the local copy of the attempt, so counting it would
    /// count the attempt against itself.
    private static func userPromptTexts(
        in bubbles: [ThreadBubbleItem],
        excluding bubbleId: String? = nil
    ) -> [String] {
        bubbles.compactMap { bubble in
            guard bubble.role == .user else { return nil }
            if let bubbleId, bubble.id == bubbleId { return nil }
            return bubble.text
        }
    }

    /// The transcript as bubbles, from a loaded history.
    ///
    /// A tool card keeps the call it ran under and what it was asked, so a
    /// reloaded thread shows the same tree the live turn did.
    static func bubbles(from history: [AcpHistoryEntry]) -> [ThreadBubbleItem] {
        history.enumerated().compactMap { index, entry in
            if entry.isTool {
                return ThreadBubbleItem(
                    id: "history-\(index)-tool-\(entry.toolCallId ?? entry.text)",
                    role: .tool,
                    text: entry.text,
                    toolStatus: entry.toolStatus ?? "completed",
                    toolParentId: entry.parentToolCallId,
                    toolCallId: entry.toolCallId,
                    toolInput: entry.toolInput,
                    toolOutput: entry.toolOutput,
                    recordedAt: entry.recordedDate,
                    toolResultAt: entry.recordedToolResultDate
                )
            }
            guard entry.isVisible else { return nil }
            return ThreadBubbleItem(
                id: "history-\(index)-\(entry.sessionId)-\(entry.kind)",
                role: entry.isUser ? .user : .assistant,
                text: entry.text,
                recordedAt: entry.recordedDate
            )
        }
    }

    /// ACP replay has no prompt IDs. A real tool call ID can identify its turn
    /// across both streams. Without one, require a one-to-one match on the
    /// prompt and full reply, and only use a replay that includes the full history.
    static func metricsAfterReload(
        _ reports: [String: AcpTurnMetrics],
        previous: [ThreadBubbleItem],
        replay: [ThreadBubbleItem],
        historyMayBeTruncated: Bool
    ) -> [String: AcpTurnMetrics] {
        guard !reports.isEmpty else { return [:] }
        let previousByPrompt = Dictionary(grouping: transcriptTurns(previous), by: \.prompt.text)
        let replayedByPrompt = Dictionary(grouping: transcriptTurns(replay), by: \.prompt.text)
        var retained: [String: AcpTurnMetrics] = [:]
        for (prompt, sources) in previousByPrompt {
            guard let candidates = replayedByPrompt[prompt] else { continue }
            for source in sources {
                guard let report = reports[source.prompt.id] else { continue }
                let byTool = candidates.filter { source.sharesToolCall(with: $0) }
                if !byTool.isEmpty {
                    if byTool.count == 1, let match = byTool.first,
                       sources.filter({ match.sharesToolCall(with: $0) }).count == 1 {
                        retained[match.prompt.id] = report
                    }
                    continue
                }
                // An interrupted or remote turn can repeat the prompt without
                // replaying the same reply. Only compare text when both prompts
                // are unique and neither turn names a different tool call.
                if !historyMayBeTruncated, sources.count == 1, candidates.count == 1,
                   let match = candidates.first, source.hasSameReply(as: match) {
                    retained[match.prompt.id] = report
                }
            }
        }
        return retained
    }

    private struct TranscriptTurn {
        var prompt: ThreadBubbleItem
        var reply = ""
        var toolCallIDs: Set<String> = []

        func sharesToolCall(with other: Self) -> Bool {
            !toolCallIDs.isDisjoint(with: other.toolCallIDs)
        }

        func hasSameReply(as other: Self) -> Bool {
            reply == other.reply &&
                !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                (toolCallIDs.isEmpty || other.toolCallIDs.isEmpty)
        }
    }

    private static func transcriptTurns(_ transcript: [ThreadBubbleItem]) -> [TranscriptTurn] {
        var turns: [TranscriptTurn] = []
        for bubble in transcript {
            if bubble.role == .user {
                turns.append(TranscriptTurn(prompt: bubble))
                continue
            }
            guard let index = turns.indices.last else { continue }
            switch bubble.role {
            case .user:
                break
            case .assistant:
                turns[index].reply += bubble.text
            case .tool:
                if let id = bubble.toolCallId, !id.isEmpty {
                    turns[index].toolCallIDs.insert(id)
                }
            }
        }
        return turns
    }

    /// How deep one bubble's call sits under the call that made it.
    ///
    /// A tool that runs other tools is the parent of them, and the children
    /// hang under it, the way the web canvas shows them.
    func toolDepth(of bubble: ThreadBubbleItem, parents: [String: String]) -> Int {
        guard bubble.role == .tool else { return 0 }
        return ToolCallDepth.depth(of: bubble.toolCallId, parents: parents)
    }

    /// The engine's owner-facing name, when the catalog has not loaded yet.
    var engineLabel: String {
        catalog?.descriptor(engine)?.label ?? EngineLabels.label(for: engine)
    }
}

public struct SessionThreadView: View {
    private let host: ClutchHost
    private let engine: String
    let session: AcpSessionInfo
    @State private var model: SessionThreadModel
    @State private var showFind = DebugLaunch.showsFind
    @State private var findText = DebugLaunch.findText ?? ""
    /// Keep the selected result by identity while a turn streams.
    ///
    /// The words of a row change under the find bar, so the result is
    /// held by the row or the plan entry it belongs to and not by the
    /// range it happened to match.
    @State private var findSelection = ThreadFindSelection()
    /// How many times the find bar asked the plan to open itself.
    @State private var planExpansionRequest = 0
    @FocusState private var findFocused: Bool
    @FocusState private var composerFocused: Bool
    /// Whether the transcript should chase the stream.  It turns off the
    /// moment the user scrolls up to read, and the jump-to-latest pill
    /// turns it back on.
    @State private var followLatest = true
    /// The pending follow scroll, coalesced so a stream cannot force a
    /// layout pass per chunk.
    @State private var scrollTask: Task<Void, Never>?
    @StateObject private var dictation = DictationController()
    /// The attachment the owner has open for preview.
    @StateObject private var previewSession = AttachmentPreviewSession()
    @State private var draftBase = ""
    /// The words the composer holds, kept in the scene.
    ///
    /// The scene survives a relaunch, so the draft the owner typed comes
    /// back with it.  The store keeps the durable copy on disk;  this one
    /// is the newer of the two, because it holds what the owner has typed
    /// this session.
    @SceneStorage("clutch.thread.draft") private var sceneDraft: String = ""
    /// The thread this view shows, as the scene and the store key it.
    private var draftThread: String {
        DraftStore.key(hostId: host.id, sessionId: session.sessionId)
    }

    /// Puts the scene's draft back into the composer.
    ///
    /// The scene holds the newest words for the thread they were typed in,
    /// and the store holds the older copy on disk, so the scene wins where
    /// it belongs to this thread.  A scene that holds nothing for this
    /// thread leaves the store's copy alone.
    private func restoreDraft() {
        guard let text = DraftStore.sceneDraft(stored: sceneDraft, thread: draftThread) else { return }
        guard model.draft != text else { return }
        model.draft = text
    }    /// The photo the user picked for the next turn.
    @State private var pickedPhoto: PhotosPickerItem?
    /// The attach sheet: photo, file, or paste behind one control.
    @State private var showAttachMenu = false
    /// The photo library, opened from the attach sheet.
    @State private var showPhotoPicker = false
    /// The file picker for images and text files outside the photo library.
    @State private var showFilePicker = false
    /// Whether a drag is hovering the composer.
    @State private var isDropTargeted = false
    @State private var showMuseSignIn = false
    /// The handoff’s own notice, when there is one.
    ///
    /// A handoff that did not reach the phone says so here, in the shared
    /// banner, instead of passing for a send that happened.
    @State private var handoffBanner: ClutchErrorBannerState?
    @State private var handoffMode: ClutchHandoffMode = .handoff
    @State private var showsHandoff = false
    @State private var destination: ThreadHandoffDestination?
    @State private var selectedPreset: ThreadRolePreset?
    @AppStorage(RolePresetPreferences.storageKey) private var rolePresetJSON = ""
    @AppStorage(ModelVisibilityPreferences.storageKey) private var modelVisibilityJSON = ""
    /// Whether the user asked for reduced motion.  The scroll to the latest
    /// turn is the one animation here, and it is skipped when it is on.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(host: ClutchHost, session: AcpSessionInfo, engine: String = "mcode") {
        self.host = host
        self.engine = engine
        self.session = session
        _model = State(initialValue: SessionThreadModel(host: host, session: session, engine: engine))
    }

    public var body: some View {
        VStack(spacing: 0) {
            // The plan is the cockpit's header, not a strip under the
            // transcript: "what is it doing now" is the first question a
            // supervisor asks, so it stays pinned above the reading pane.
            if !model.plan.isEmpty {
                PlanPanel(
                    entries: model.plan,
                    expansionRequest: planExpansionRequest,
                    highlightedEntryID: selectedPlanMatch?.planID,
                    highlightNeedle: findIndex.needle
                )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                Divider()
            }
            if showFind {
                findBar
                Divider()
            }
            transcript
            Divider()
            if let started = model.runStartedAt {
                activeRun(started: started)
            }
            // The approval sits directly above the composer, so the question
            // the engine is asking is answered where the next turn is
            // written — and it can never scroll out of the conversation.
            approvalPanel
            if !model.queuedTurns.isEmpty {
                queuedTurnsPanel
            }
            if let breakdown = model.contextBreakdown {
                VStack(spacing: ClutchSpacing.tight) {
                    ContextPanel(breakdown: breakdown)
                    if model.canCompactContext {
                        HStack {
                            Spacer()
                            Button("Compact Context", systemImage: "arrow.down.right.and.arrow.up.left") {
                                model.compactContext()
                            }
                            .buttonStyle(.bordered)
                            .help("Ask the engine to compact this thread's context")
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            modelBar
            composer
        }
        .navigationTitle(session.displayTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await sendToPhone() }
                } label: {
                    Image(systemName: "iphone")
                }
                .clutchTapTarget()
                .accessibilityLabel("Send To Phone")
                .help("Send this thread to the phone")
                Button {
                    if showFind { closeFind() } else { openFind() }
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .clutchTapTarget()
                .accessibilityLabel(showFind ? "Hide Find" : "Find In Thread")
                if !model.bubbles.isEmpty {
                    Menu {
                        Button("Continue With…", systemImage: "arrow.right.circle") {
                            reviewHandoff(.handoff)
                        }
                        Button("Fork Thread…", systemImage: "arrow.triangle.branch") {
                            reviewHandoff(.fork)
                        }
                    } label: {
                        Label("Continue Or Fork", systemImage: "ellipsis")
                            .labelStyle(.iconOnly)
                    }
                    .clutchTapTarget()
                    .disabled(model.isSending || model.phase != .ready || model.committedMessageIDs.isEmpty)
                    .accessibilityLabel("Continue Or Fork")
                    ShareLink(item: exportMarkdown) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .clutchTapTarget()
                    .accessibilityLabel("Share Transcript")
                }
            }
        }
        .task { await model.load() }
        .onReceive(NotificationCenter.default.publisher(for: PermissionReviewSettlement.notification)) { note in
            guard let settlement = note.object as? PermissionReviewSettlement else { return }
            model.acceptPermissionSettlement(settlement)
        }
        .sheet(isPresented: $showsHandoff) {
            ClutchThreadHandoffSheet(
                sourceHost: host,
                hosts: HostStore.shared.hosts,
                sourceEngine: engine,
                sourceFolder: session.cwd,
                entries: handoffEntries,
                mode: handoffMode
            ) { destinationHost, destinationEngine, destinationSession in
                showsHandoff = false
                destination = ThreadHandoffDestination(
                    host: destinationHost, engine: destinationEngine, session: destinationSession
                )
            }
        }
        .navigationDestination(item: $destination) { target in
            SessionThreadView(host: target.host, session: target.session, engine: target.engine)
        }
        .sheet(isPresented: $showMuseSignIn) {
            EngineSignInView(host: host) { Task { await model.load() } }
        }
        .onChange(of: dictation.transcript) { _, text in
            guard dictation.isRecording || !text.isEmpty else { return }
            model.draft = draftBase + (draftBase.isEmpty || text.isEmpty ? "" : " ") + text
        }
        .onChange(of: model.pendingRestore) { _, pending in
            guard let pending else { return }
            model.pendingRestore = nil
            applyRestore(pending)
        }
        .onAppear {
            restoreDraft()
        }
        .onChange(of: model.draft) { _, text in
            // The words travel with the thread they were typed in, so a
            // restored draft lands in the conversation it belongs to.
            sceneDraft = DraftStore.sceneValue(text: text, thread: draftThread)
        }
        .onDisappear {
            model.flushDraft()
            scrollTask?.cancel()
            scrollTask = nil
        }
        // Haptics keyed on counters so each event lands once.
        .onChange(of: model.turnTick) { _, _ in
            ClutchHaptics.play(.turnCompleted)
        }
        .onChange(of: model.permissionTick) { _, _ in
            ClutchHaptics.play(.permissionArrived)
        }
        .onChange(of: model.sendTick) { _, _ in
            ClutchHaptics.play(.messageSent)
        }
        .onChange(of: model.stopTick) { _, _ in
            ClutchHaptics.play(.turnStopped)
        }
        .onChange(of: model.sendError) { _, error in
            // A cleared error is not a failure, so only the message that
            // names one gets the buzz.
            guard error != nil else { return }
            ClutchHaptics.play(.sendFailed)
        }
        // The find key of a hardware keyboard.
        //
        // The toolbar button opens the find bar by touch;  this one
        // opens it by key, and it never closes it, because a find bar
        // that is already open stays open.
        .background {
            Button("Open Find") {
                openFindFromKeyboard()
            }
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onChange(of: selectedPlanID) { _, planID in
            // A match in the plan is not a row, so the plan opens to show
            // it rather than the transcript scrolling to nothing.
            guard planID != nil else { return }
            planExpansionRequest += 1
        }
    }

    private var modelBar: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ClutchSpacing.snug) {
                    routeLabel
                    Spacer(minLength: ClutchSpacing.tight)
                    modelMenu
                    runDetails
                }
                VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
                    routeLabel
                    HStack(spacing: ClutchSpacing.snug) {
                        modelMenu
                        runDetails
                    }
                }
            }
            if let resolution = presetResolution {
                Text(resolution.explanation)
                    .foregroundStyle(resolution.canSend ? Color.secondary : ClutchColor.danger)
                    .accessibilityIdentifier("clutch-role-resolution")
            }
        }
        .font(.caption)
        .padding(.horizontal, ClutchSpacing.base)
        .padding(.vertical, ClutchSpacing.tight)
        .background(Color.clutchSecondaryBackground)
        .task { await model.loadCatalog() }
    }

    private var routeLabel: some View {
        Label("\(host.name) · \(model.engineLabel)", systemImage: "desktopcomputer")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var modelMenu: some View {
        Menu {
            Picker("Role Preset", selection: $selectedPreset) {
                Text("No Preset").tag(nil as ThreadRolePreset?)
                ForEach(ThreadRolePreset.allCases) { preset in
                    Text(preset.label).tag(Optional(preset))
                }
            }
            .accessibilityIdentifier("clutch-role-preset")
            Picker("Model For Next Turn", selection: Binding(get: { nextModel }, set: setNextModel)) {
                Text("Keep Session Model").tag(nil as String?)
                ForEach(modelsForPicker) { entry in
                    Text(entry.displayLabel).tag(Optional(entry.id))
                }
            }
            if !effortsForPicker.isEmpty {
                Picker("Reasoning Effort", selection: Binding(get: { nextEffort }, set: setNextEffort)) {
                    Text(selectedPreset?.remembersOverrides == true ? "Use Preset Effort" : "Keep Session Effort")
                        .tag(nil as String?)
                    ForEach(effortsForPicker, id: \.self) { level in
                        Text(level.capitalized).tag(Optional(level))
                    }
                }
            }
        } label: {
            Label(nextModelLabel, systemImage: "cpu")
                .fontWeight(.semibold)
                .lineLimit(2)
        }
        .disabled(model.models.isEmpty && model.effortLevels.isEmpty)
        .accessibilityLabel("Next Turn Model, \(nextModelLabel)")
    }

    private var presetResolution: RolePresetResolution? {
        RolePresetPreferences.resolve(
            selectedPreset, descriptor: model.catalog?.descriptor(model.engine),
            engineID: model.engine, hostKey: host.id.uuidString,
            preferencesJSON: rolePresetJSON, visibilityJSON: modelVisibilityJSON,
            requiresImages: !model.attachments.isEmpty
        )
    }

    private var nextModel: String? {
        if let presetResolution { return presetResolution.modelId }
        return model.modelId
    }

    private var nextModelLabel: String {
        guard let nextModel else { return model.reportedModel ?? "Session Model" }
        return model.models.first(where: { $0.id == nextModel })?.displayLabel ?? nextModel
    }

    private var nextEffort: String? {
        if let presetResolution { return presetResolution.effort }
        return model.effort
    }

    private var modelsForPicker: [EngineModel] {
        guard selectedPreset?.remembersOverrides == true else { return model.models }
        return ModelVisibilityPreferences.visibleModels(
            all: model.models, engineID: model.engine, hostKey: host.id.uuidString, preferencesJSON: modelVisibilityJSON
        )
    }

    private var effortsForPicker: [String] {
        guard selectedPreset?.remembersOverrides == true else { return model.effortLevels }
        return model.catalog?.descriptor(model.engine)?.advertisedEffortLevels ?? []
    }

    private func setNextModel(_ id: String?) {
        if !rememberPresetChange({ choice in
            choice.modelId = id
            choice.keepSessionModel = id == nil
        }) {
            model.modelId = id
        }
    }

    private func setNextEffort(_ effort: String?) {
        if !rememberPresetChange({ $0.effort = effort }) {
            model.effort = effort
        }
    }

    private func rememberPresetChange(_ edit: (inout RolePresetChoice) -> Void) -> Bool {
        guard let preset = selectedPreset, preset.remembersOverrides else {
            selectedPreset = nil
            return false
        }
        rolePresetJSON = RolePresetPreferences.updating(
            preset: preset, engineID: model.engine, hostKey: host.id.uuidString, preferencesJSON: rolePresetJSON, edit
        )
        return true
    }

    private var runDetails: some View {
        Menu {
            Text("Session Model: \(model.reportedModel ?? "Unreported")")
            Text("Provider: \(model.reportedProvider ?? "Unreported")")
            Text("Account: Unreported")
            Text("Requested Effort: \(nextEffort?.capitalized ?? "Session Default")")
            if let modelId = nextModel,
               let images = model.catalog?.model(engineId: model.engine, modelId: modelId)?.images {
                Text(images ? "Selected Model Supports Images" : "Selected Model Does Not Support Images")
            } else {
                Text("Image Support: Unreported")
            }
            if model.isSending {
                Text(model.supportsSteering ? "Steering Available" : "Messages Queue For Next Turn")
            }
            if let note = model.catalog?.descriptor(model.engine)?.note {
                Text(note)
            }
        } label: {
            Image(systemName: "info.circle")
        }
        .accessibilityLabel("Model And Engine Details")
        .clutchTapTarget()
    }

    private func activeRun(started: Date) -> some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
            HStack(alignment: .firstTextBaseline, spacing: ClutchSpacing.snug) {
                Label(
                    model.pendingPermission == nil ? "Turn In Progress" : "Waiting For Approval",
                    systemImage: model.pendingPermission == nil ? "bolt.horizontal" : "hand.raised"
                )
                .font(.caption.weight(.semibold))
                Spacer()
                Text(started, style: .timer)
                    .font(.caption.monospacedDigit())
                    .accessibilityLabel("Elapsed \(started, style: .timer)")
            }
            if let thought = model.thoughtLine, !thought.isEmpty {
                Text(thought)
                    .font(.caption)
                    .lineLimit(2, reservesSpace: true)
                    .textSelection(.enabled)
            }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, ClutchSpacing.base)
        .padding(.vertical, ClutchSpacing.snug)
    }

    private func openFind() {
        followLatest = false
        showFind = true
        findFocused = true
    }

    /// Opens the find bar for the hardware keyboard.
    ///
    /// The key is a way in and not a way out:  a find bar that is
    /// already open stays open, and the owner who pressed it again
    /// keeps the words they had typed.
    private func openFindFromKeyboard() {
        guard !showFind else { return }
        openFind()
    }

    private func closeFind() {
        findFocused = false
        showFind = false
        findText = ""
        findSelection = findSelection.cleared()
    }

    @ViewBuilder
    private var approvalPanel: some View {
        if let request = model.pendingPermission {
            approvalCard(request)
        }
    }

    private func approvalCard(_ request: AcpPermissionRequest) -> some View {
        PermissionCard(
            request: request,
            queuedCount: max(model.pendingPermissions.count - 1, 0),
            canAnswer: model.canAnswerPermissions,
            answerFailures: model.permissionAnswerFailures,
            staleAnswers: model.permissionStaleAnswers
        ) { answer in
            model.answerPermission(answer)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var findBar: some View {
        let index = findIndex
        let hits = index.hits
        let position = findSelection.position(in: hits)
        return HStack(spacing: ClutchSpacing.tight) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Find In Thread", text: $findText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($findFocused)
                .submitLabel(.search)
                .onSubmit { selectMatch(by: 1, in: hits) }
            if !index.needle.isEmpty {
                Text(hits.isEmpty ? "No Matches" : "\((position ?? 0) + 1) of \(hits.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if index.planMatchCount > 0 {
                    // The plan is drawn above the transcript and is not a
                    // row of it, so the counter says how many matches are
                    // up there rather than letting them pass for rows.
                    Text("\(index.planMatchCount) In Plan")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(selectedPlanMatch == nil ? Color.secondary : Color.accentColor)
                }
            }
            if !hits.isEmpty {
                Button("Previous Match", systemImage: "chevron.up") {
                    selectMatch(by: -1, in: hits)
                }
                .labelStyle(.iconOnly)
                .clutchTapTarget()
                .keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Next Match", systemImage: "chevron.down") {
                    selectMatch(by: 1, in: hits)
                }
                .labelStyle(.iconOnly)
                .clutchTapTarget()
                .keyboardShortcut("g", modifiers: .command)
            }
            Button("Close Find", systemImage: "xmark") { closeFind() }
                .labelStyle(.iconOnly)
                .clutchTapTarget()
                .keyboardShortcut(.escape)
        }
        .padding(.horizontal, ClutchSpacing.base)
        .background(Color.clutchSecondaryBackground)
        .onChange(of: findText) { _, _ in selectFirstMatch(in: findIndex.hits) }
    }

    private func selectMatch(by offset: Int, in hits: [ThreadFindIndex.Hit]) {
        guard !hits.isEmpty else { return }
        findSelection = findSelection.moved(by: offset, in: hits)
    }

    /// Puts the find bar on the first result, when there is one.
    private func selectFirstMatch(in hits: [ThreadFindIndex.Hit]) {
        guard let first = hits.first else {
            findSelection = findSelection.cleared()
            return
        }
        findSelection = findSelection.selecting(first, at: 0)
    }

    /// The matches for the words in the find bar.
    ///
    /// The index belongs to the model, so the transcript is read once per
    /// needle and not once per redraw of the view.
    private var findIndex: ThreadFindIndex {
        model.findIndex(needle: findText)
    }

    /// The plan entry the find bar is on, when it is on one.
    private var selectedPlanMatch: ThreadFindIndex.PlanMatch? {
        guard case .plan(let match)? = selectedHit else { return nil }
        return match
    }

    /// The result the find bar is on, found again among the hits.
    ///
    /// It is found by identity, so a row whose words grew under the
    /// find bar is still the row the owner chose.
    private var selectedHit: ThreadFindIndex.Hit? {
        findSelection.hit(in: findIndex.hits)
    }

    /// The plan entry the find bar is on, when it is on one.
    private var selectedPlanID: String? {
        guard case .plan(let match)? = selectedHit else { return nil }
        return match.planID
    }

    /// The row the find bar is on, when it is on one.
    private var selectedRowID: String? {
        guard case .row(let match)? = selectedHit else { return nil }
        return match.rowID
    }

    /// The words to mark inside a row, when the row's own text holds
    /// them.
    ///
    /// A tool card draws its own input and its own output, so a match
    /// there keeps the mark around the row rather than a mark inside
    /// words the card does not draw with them.
    private func findNeedle(for bubble: ThreadBubbleItem, in index: ThreadFindIndex) -> String? {
        guard bubble.role != .tool else { return nil }
        guard let match = index.match(forRow: bubble.id), match.field == .text else { return nil }
        return index.needle
    }

    private func reviewHandoff(_ mode: ClutchHandoffMode) {
        handoffMode = mode
        showsHandoff = true
    }

    /// Hands this thread to the phone.
    ///
    /// The host is the only always-on channel the two devices share, so
    /// the handoff rides the host:  the host keeps it and the phone takes
    /// it on its next poll.  A handoff that did not reach the phone says
    /// so in the shared banner, rather than passing for a send.
    private func sendToPhone() {
        let payload = PhoneHandoffPayload(
            hostOrigin: host.origin.absoluteString,
            engine: engine,
            sessionId: session.sessionId,
            title: session.displayTitle
        )
        Task { @MainActor in
            do {
                let delivery = try await PhoneHandoffClient.send(payload, to: host)
                handoffBanner = delivery.phoneReachable
                    ? ClutchErrorBannerState(severity: .info, message: "The thread is on the host, waiting for the phone to pick it up.")
                    : ClutchErrorBannerState(
                        severity: .error,
                        message: Copy.gap(
                            "The phone has not checked in with this host.",
                            "The thread is waiting on the host for it."
                        )
                    )
            } catch {
                handoffBanner = ClutchErrorBannerState(
                    severity: .error,
                    message: PhoneHandoffClient.failureMessage(error)
                )
            }
        }
    }

    private var handoffEntries: [ClutchHandoffMessage] {
        model.bubbles.compactMap { bubble in
            guard model.committedMessageIDs.contains(bubble.id),
                  !bubble.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return ClutchHandoffMessage(id: bubble.id, role: bubble.role == .user ? "You" : "Assistant", text: bubble.text)
        }
    }

    private var exportMarkdown: String {
        let entries = model.bubbles.map { bubble in
            TranscriptExport.Entry(
                role: bubble.role == .user ? .user : bubble.role == .tool ? .tool : .assistant,
                text: bubble.text
            )
        }
        return TranscriptExport.markdown(title: session.displayTitle, cwd: session.cwd, entries: entries)
    }

    @ViewBuilder
    private var transcript: some View {
        switch model.phase {
        case .idle, .loading:
            // The thread holds the shape of the messages that are coming
            // while it loads, so the transcript does not jump when they
            // arrive.
            ClutchSkeletonTranscript(label: "Loading Thread")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't Open Session", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                if engine == "muse", EngineAuthenticationAttempt.isRequired(message) {
                    Button("Sign In To Muse") { showMuseSignIn = true }
                }
                Button("Try Again") { Task { await model.load() } }
            }
        case .ready:
            let parents = model.toolParents
            let index = findIndex
            let matched = Set(index.rowIDs)
            // The chosen row is read once for the whole transcript and
            // not once for every bubble in it.
            let selectedRow = selectedRowID
            GeometryReader { outer in
                // The reading measure: the column stops where a book
                // would and centres in what the pane has left, so a line
                // of prose is never a screen wide.  A phone is narrower
                // than the measure, so the column fills it and nothing
                // moves.
                let available = outer.size.width - 2 * ClutchSpacing.gutter
                let columnWidth = ClutchReadingColumn.width(in: available)
                let columnInset = ClutchReadingColumn.inset(in: available)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            // A capped load used to look like a thread that
                            // simply began mid-sentence; say so instead.
                            if model.historyCount >= SessionThreadModel.historyLimit {
                                Text(Copy.gap(
                                    "This thread has more history than the app loads.",
                                    "Showing the most recent \(model.historyCount) events."
                                ))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.bottom, 2)
                            }
                            ForEach(model.bubbles) { bubble in
                                ThreadBubbleRow(
                                    bubble: bubble,
                                    isMatch: matched.contains(bubble.id),
                                    isSelectedMatch: selectedRow == bubble.id,
                                    findNeedle: findNeedle(for: bubble, in: index),
                                    depth: model.toolDepth(of: bubble, parents: parents),
                                    isStreamingTail: model.isSending && bubble.id == model.activeReplyId,
                                    failedTurnDelivery: model.failedTurnDelivery(for: bubble.id),
                                    onRetry: { model.retryFailedTurn() },
                                    onCheckThread: { Task { await model.checkFailedTurnAgainstThread() } }
                                )
                                    .id(bubble.id)
                                if let metrics = model.turnMetrics[bubble.id] {
                                    ClutchTurnMetricsDisclosure(metrics: metrics)
                                }
                            }
                            if let handoff = handoffBanner {
                                ClutchErrorBanner(state: handoff)
                            }
                            if let error = model.sendError {
                                ClutchErrorBanner(
                                    state: ClutchErrorBannerState(severity: .error, message: error)
                                )
                                if engine == "muse", EngineAuthenticationAttempt.isRequired(error) {
                                    Button("Sign In To Muse") { showMuseSignIn = true }
                                }
                            }
                            // Sentinel to scroll to: the transcript grows during a
                            // stream, and ScrollViewProxy has no content size to
                            // measure against.
                            Color.clear
                                .frame(height: 1)
                                .id("bottom")
                                .background(GeometryReader { sentinel in
                                    Color.clear.preference(
                                        key: TranscriptBottomVisibility.self,
                                        value: sentinel.frame(in: .named("threadScroll")).maxY
                                    )
                                })
                        }
                        // The column keeps the reading measure, and the
                        // gutter around it keeps the row clear of the
                        // pane's edge.
                        .frame(width: columnWidth, alignment: .leading)
                        .padding(.leading, columnInset)
                        .padding(.trailing, columnInset)
                        .padding(ClutchSpacing.gutter)
                    }
                    .coordinateSpace(name: "threadScroll")
                    .simultaneousGesture(
                        DragGesture().onChanged { gesture in
                            if gesture.translation.height > 0,
                               abs(gesture.translation.height) > abs(gesture.translation.width) {
                                followLatest = false
                            }
                        }
                    )
                    .onPreferenceChange(TranscriptBottomVisibility.self) { bottomY in
                        if followLatest && bottomY > outer.size.height + ClutchMetric.minTapTarget {
                            scheduleFollow(using: proxy)
                        }
                    }
                    .onAppear {
                        if showFind {
                            followLatest = false
                            selectFirstMatch(in: findIndex.hits)
                        } else {
                            scheduleFollow(using: proxy)
                        }
                    }
                    .onChange(of: model.scrollKey) { _, _ in scheduleFollow(using: proxy) }
                    .onChange(of: findIndex.hits) { _, hits in
                        guard showFind else { return }
                        // The selection is kept by identity, so a row
                        // whose words grew stays the result the owner
                        // chose.  A result that is gone keeps the place
                        // it held, so the walk carries on from there.
                        findSelection = findSelection.reconciled(with: hits)
                    }
                    .onChange(of: selectedRowID, initial: true) { _, rowID in
                        // A match in the plan is not a row, so there is
                        // nothing in the transcript to scroll to:  the
                        // plan opens itself instead.
                        guard showFind, let rowID else { return }
                        proxy.scrollTo(rowID, anchor: .center)
                    }
                    .refreshable { await model.reload() }
                    .overlay(alignment: .bottomTrailing) {
                        if !followLatest {
                            Button {
                                closeFind()
                                followLatest = true
                                withAnimation(reduceMotion ? nil : ClutchMotion.quick) {
                                    proxy.scrollTo("bottom", anchor: .bottom)
                                }
                            } label: {
                                Label("Latest", systemImage: "arrow.down")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(.thinMaterial, in: Capsule())
                            }
                            .padding(12)
                            .accessibilityLabel("Jump To Latest")
                        }
                    }
                }
            }
        }
    }

    private func scheduleFollow(using proxy: ScrollViewProxy) {
        guard followLatest, !showFind, !composerFocused, scrollTask == nil else { return }
        scrollTask = Task { @MainActor in
            defer { scrollTask = nil }
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, followLatest, !showFind, !composerFocused else { return }
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    /// What the composer says about dictation right now.
    ///
    /// The strip is the one the chat and the Mac use, so a refused
    /// permission reads the same everywhere.
    private var dictationState: DictationAffordanceState {
        DictationAffordance.state(of: dictation)
    }

    /// The composer dock.  The field closes only when the thread itself is
    /// unusable (failed or still loading) — never while a turn runs, where
    /// text steers or queues instead.
    private var composer: some View {
        VStack(spacing: 6) {
            if !model.attachments.isEmpty {
                attachmentStrip
            }
            // The dictation strip sits with the composer, so a refused
            // permission or a failed recogniser is read right above the
            // mic that caused it.
            if dictationState.isVisible {
                DictationAffordanceBanner(state: dictationState, horizontalInset: 0)
            }
            HStack(alignment: .bottom, spacing: 8) {
            Button {
                if !dictation.isRecording { draftBase = model.draft }
                dictation.toggle()
            } label: {
                Image(systemName: dictation.isRecording ? "mic.fill" : "mic")
                    .font(.title3)
                    .foregroundStyle(dictation.isRecording ? ClutchColor.danger : Color.secondary)
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .disabled(!composerEnabled)
            .clutchTapTarget()
            .accessibilityLabel(dictation.isRecording ? "Stop Dictation" : "Dictate")
            // One attach control: photo, file, and paste share a sheet, so
            // the field keeps its width on a phone.
            Button {
                showAttachMenu = true
            } label: {
                Image(systemName: "paperclip")
                    .font(.title3)
                    .foregroundStyle(Color.secondary)
            }
            .disabled(!composerEnabled)
            .clutchTapTarget()
            .accessibilityLabel("Attach Image Or File")
            TextField("Message", text: $model.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .accessibilityIdentifier("clutch-thread-draft")
                .focused($composerFocused)
                .onChange(of: composerFocused) { _, focused in
                    if focused && model.isSending { followLatest = false }
                }
                .lineLimit(1...6)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.clutchSecondaryBackground)
                .clipShape(RoundedRectangle(cornerRadius: ClutchRadius.composer))
                .disabled(!composerEnabled)
            if model.isSending {
                Button {
                    model.stop()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.title2)
                        .foregroundStyle(ClutchColor.danger)
                }
                .frame(minWidth: ClutchMetric.minTapTarget, minHeight: ClutchMetric.minTapTarget)
                .accessibilityLabel("Stop")
                busyComposerAction
            } else {
                Button {
                    composerFocused = false
                    if !showFind { followLatest = true }
                    model.send(preset: presetResolution)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .frame(minWidth: ClutchMetric.minTapTarget, minHeight: ClutchMetric.minTapTarget)
                .disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || presetResolution?.canSend == false)
                .accessibilityLabel("Send Message")
            }
            }
            // A thread that is not open has no transcript to carry the
            // refusal, so the dock says what the refused tap did.
            if !composerEnabled, let refusal = model.sendError {
                ClutchErrorBanner(
                    state: ClutchErrorBannerState(severity: .error, message: refusal)
                )
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if !composerEnabled, !composerEnabledMessage.isEmpty {
                Text(composerEnabledMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // Paste and drop take the same providers: files keep their names,
        // image data becomes attachments, text files inline into the draft.
        // No keyboard shortcut on the paste button: it would steal text
        // pastes from the field, while the paste command only fires for
        // the image and file types the field ignores.  The paste command
        // is macOS-only; on iOS the paste button reads the clipboard.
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
                    .padding(.horizontal, 8)
            }
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.data],
            allowsMultipleSelection: true
        ) { result in
            // Any file is pickable; what Clutch cannot use is refused out
            // loud by the dispatcher rather than greyed out here.
            if case .success(let urls) = result {
                let outcome = AttachmentPaste.outcomeForFileURLs(urls)
                Task { @MainActor in applyOutcome(outcome) }
            }
        }
        .confirmationDialog("Attach", isPresented: $showAttachMenu, titleVisibility: .hidden) {
            // The pickers open after the dialog dismisses: presenting
            // synchronously from the action can drop the second
            // presentation while the dismissal is still in flight.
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
    }

    @ViewBuilder
    private var busyComposerAction: some View {
        let emptyDraft = model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if model.supportsSteering && model.attachments.isEmpty {
            Menu {
                Button("Steer Current Turn", systemImage: "paperplane") { model.steerDraft() }
                Button("Queue For Next Turn", systemImage: "tray.and.arrow.down") {
                    model.queueDraft(preset: presetResolution)
                }
                .disabled(presetResolution?.canSend == false)
            } label: {
                Label("Steer Or Queue", systemImage: "ellipsis.circle.fill")
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .frame(minWidth: ClutchMetric.minTapTarget, minHeight: ClutchMetric.minTapTarget)
            }
            .disabled(emptyDraft)
        } else {
            Button {
                model.queueDraft(preset: presetResolution)
            } label: {
                Label("Queue For Next Turn", systemImage: "tray.and.arrow.down.circle.fill")
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .frame(minWidth: ClutchMetric.minTapTarget, minHeight: ClutchMetric.minTapTarget)
            }
            .disabled(emptyDraft || presetResolution?.canSend == false)
        }
    }

    /// Whether the composer can send at all: a failed or unloaded thread
    /// has nowhere to send to, and the dock says so instead of swallowing
    /// the tap the way the send guard used to.
    private var composerEnabled: Bool {
        model.phase == .ready
    }

    private var composerEnabledMessage: String {
        switch model.phase {
        case .failed:
            return "Reopen this thread to continue — the last load failed."
        case .idle, .loading:
            return "Opening the thread…"
        case .ready:
            return ""
        }
    }

    /// Folds restored text into the composer, ahead of anything typed
    /// since.  While dictation records, the field is rebuilt from
    /// `draftBase` plus the transcript on every change, so the text joins
    /// the base and the field is rebuilt the way the observer rebuilds it,
    /// exactly as Agent Chat restores its own.
    private func applyRestore(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if dictation.isRecording {
            draftBase = draftBase.isEmpty ? value : value + "\n\n" + draftBase
            let spoken = dictation.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            model.draft = draftBase + (draftBase.isEmpty || spoken.isEmpty ? "" : " ") + spoken
            return
        }
        let current = model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        model.draft = current.isEmpty ? value : value + "\n\n" + model.draft
    }

    private var queuedTurnsPanel: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
            HStack {
                Label(
                    model.queuePaused ? "Queue Paused" : "Queued Messages (\(model.queuedTurns.count))",
                    systemImage: model.queuePaused ? "pause.circle" : "tray.and.arrow.down"
                )
                .font(.caption.weight(.semibold))
                Spacer()
                if model.queuePaused {
                    Button("Send Next", systemImage: "arrow.up") { model.sendNextQueuedTurn() }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .disabled(model.isSending || !composerEnabled)
                }
            }

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(model.queuedTurns) { queued in
                        queuedTurnRow(queued)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: CGFloat(min(model.queuedTurns.count, 3)) * ClutchMetric.minTapTarget)
            .defaultScrollAnchor(.top)
        }
        .clutchCard(insets: EdgeInsets(
            top: ClutchSpacing.base,
            leading: ClutchSpacing.gutter,
            bottom: 0,
            trailing: ClutchSpacing.gutter
        ))
        .padding(.horizontal, 12)
    }

    private func queuedTurnRow(_ queued: SessionThreadModel.QueuedTurn) -> some View {
        let modelLabel = queued.choice.modelId.map { id in
            model.models.first(where: { $0.id == id })?.displayLabel ?? id
        } ?? "Session Model"
        return HStack(spacing: ClutchSpacing.tight) {
            VStack(alignment: .leading, spacing: 2) {
                Text(queued.text)
                    .font(.caption)
                    .lineLimit(1)
                HStack(spacing: ClutchSpacing.tight) {
                    Text(modelLabel)
                        .lineLimit(1)
                    if let effort = queued.choice.effort {
                        Text(effort.capitalized)
                    }
                    if !queued.images.isEmpty {
                        Label(queued.images.count == 1 ? "1 Image" : "\(queued.images.count) Images", systemImage: "photo")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if queued.id == model.submittingQueuedTurn {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Sending Queued Message")
            } else {
                Menu {
                    Button("Edit Draft", systemImage: "square.and.pencil") {
                        if model.editQueuedTurn(queued.id) {
                            selectedPreset = nil
                            composerFocused = true
                        }
                    }
                    .disabled(!model.canEditQueuedTurn || dictation.isRecording)
                    Button(role: .destructive) {
                        model.removeQueuedTurn(queued.id)
                    } label: {
                        Label("Remove From Queue", systemImage: "trash")
                    }
                } label: {
                    Label("Queued Message Options", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: ClutchMetric.minTapTarget, minHeight: ClutchMetric.minTapTarget)
                }
            }
        }
        .frame(minHeight: ClutchMetric.minTapTarget)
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

    /// Fold a paste, drop, or pick into the composer: images join the next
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
            model.sendError = outcome.errors.joined(separator: " ")
        } else if !outcome.images.isEmpty || !outcome.textInserts.isEmpty {
            model.sendError = nil
        }
    }

    /// The images waiting on the next turn, each removable.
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
            .padding(.horizontal, 12)
        }
        .attachmentPreview(previewSession)
    }

    /// Read a picked photo into an attachment.  A photo the engines cannot
    /// take (an unsupported type, or one over the size cap) is reported
    /// instead of failing silently at the send.
    private func loadAttachment(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            model.sendError = "Could not read that photo."
            return
        }
        let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "png"
        switch AttachmentPaste.fate(data: data, name: "attachment.\(ext)") {
        case .image(let attachment):
            model.attachments.append(attachment)
        case .text(let insert):
            if model.draft.isEmpty {
                model.draft = insert
            } else {
                model.draft += "\n\n" + insert
            }
        case .rejected(let message):
            model.sendError = message
        }
    }
}

private struct ThreadHandoffDestination: Hashable {
    var host: ClutchHost
    var engine: String
    var session: AcpSessionInfo

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.host.id == rhs.host.id && lhs.engine == rhs.engine && lhs.session.id == rhs.session.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(host.id)
        hasher.combine(engine)
        hasher.combine(session.id)
    }
}

/// The sentinel's distance from the viewport top, reported so the
/// transcript can tell "user is at the bottom" from "user scrolled up"
/// without polling scroll offsets.
struct TranscriptBottomVisibility: PreferenceKey {
    static var defaultValue: CGFloat = .infinity

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

/// Copies a message to the pasteboard, on whichever platform the app runs.
enum MessageClipboard {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

struct ThreadBubbleRow: View {
    let bubble: ThreadBubbleItem
    var isMatch: Bool = false
    var isSelectedMatch: Bool = false
    /// The words to mark inside the row, when the row's own text holds
    /// them.
    var findNeedle: String? = nil
    /// How deep the call sits under the call that made it.
    var depth: Int = 0
    /// Whether this bubble is the reply still streaming.  Its markdown
    /// re-parses at most four times a second instead of per chunk, which
    /// would make a long reply quadratic; the settled text parses fully.
    var isStreamingTail: Bool = false
    /// The delivery of the turn that failed on this bubble, or nil when
    /// this bubble is not the turn that failed.  A failure that
    /// certainly never reached the sidecar can be sent again; one that
    /// may have reached it cannot, and the row offers a check of the
    /// thread instead.
    var failedTurnDelivery: FailedTurnDelivery?
    /// Puts the failed turn back out, through the model's own send path.
    var onRetry: () -> Void = {}
    /// Reloads the thread, so the owner can see whether the sidecar took
    /// the turn that failed.
    var onCheckThread: () -> Void = {}
    @State private var renderedText: String?
    @State private var pendingText: String?
    @State private var renderTask: Task<Void, Never>?
    /// Whether the last copy landed, so the button says so for a moment.
    @State private var copied = false
    /// The task that clears the copy mark, held so a later copy or the
    /// row going away can cancel it before it fires.
    @State private var copyResetTask: Task<Void, Never>?

    private var shownText: String {
        isStreamingTail ? (renderedText ?? bubble.text) : bubble.text
    }

    /// The row's own words, with the find match marked inside them.
    ///
    /// A user message is plain text, so the mark goes on the words
    /// themselves rather than on a parsed markdown run.
    private var markedText: AttributedString {
        guard let needle = findNeedle, !needle.isEmpty else { return AttributedString(bubble.text) }
        return ThreadFindHighlight.mark(needle, in: AttributedString(bubble.text))
    }

    /// The words VoiceOver reads for this bubble, without the markup.
    ///
    /// The agent's answer is drawn as markdown, so the words on the
    /// screen are the words a reader hears, and not the markup around
    /// them.  The owner's own message is drawn as it was written.
    private var spokenText: String {
        switch bubble.role {
        case .user: return bubble.text
        case .assistant: return ClutchMarkdownText.spokenText(for: shownText)
        case .tool: return bubble.text
        }
    }

    var body: some View {
        if bubble.role == .tool {
            ThreadToolCard(
                name: bubble.text,
                status: bubble.toolStatus ?? "completed",
                depth: depth,
                input: bubble.toolInput,
                output: bubble.toolOutput,
                recordedAt: bubble.recordedAt,
                resultAt: bubble.toolResultAt,
                revealDetails: isSelectedMatch
            )
                .overlay(
                    RoundedRectangle(cornerRadius: ClutchRadius.control)
                        .stroke(isMatch ? Color.accentColor : Color.clear, lineWidth: isSelectedMatch ? 2 : 1)
                )
        } else {
            VStack(alignment: bubble.role == .user ? .trailing : .leading, spacing: ClutchSpacing.tight) {
                rowHeader
                // Assistant prose renders as markdown, like the Mac: a
                // coding client that shows literal backticks and hashes
                // makes the agent's answer harder to read than it was.
                Group {
                    if bubble.role == .assistant {
                        ClutchMarkdownText(
                            text: shownText,
                            font: .body,
                            color: .primary,
                            expandsHorizontally: false,
                            highlightNeedle: findNeedle
                        )
                    } else {
                        Text(markedText)
                    }
                }
                    .textSelection(.enabled)
                    .padding(.horizontal, ClutchSpacing.base)
                    .padding(.vertical, ClutchSpacing.snug)
                    .background(bubble.role == .user ? Color.accentColor.opacity(0.18) : Color.clutchSecondaryBackground)
                    .clipShape(RoundedRectangle(cornerRadius: ClutchRadius.bubble))
                    .overlay(
                        // The match is marked inside the words themselves.
                        // The row only carries the ring of the match the
                        // owner is on right now.
                        RoundedRectangle(cornerRadius: ClutchRadius.bubble)
                            .stroke(isSelectedMatch ? Color.accentColor : Color.clear, lineWidth: isSelectedMatch ? 2 : 1)
                    )
                    // VoiceOver reads the bubble as one piece, with the
                    // role named first:  a message read on its own says
                    // nothing about who sent it.  The row header stays
                    // outside of it, so the actions stay pressable.
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(bubble.role.messageRole.spokenSummary(of: spokenText))
            }
            .frame(maxWidth: .infinity, alignment: bubble.role == .user ? .trailing : .leading)
            .onDisappear {
                copyResetTask?.cancel()
                copyResetTask = nil
            }
            .onAppear {
                if isStreamingTail, renderedText == nil { renderedText = bubble.text }
            }
            .onChange(of: bubble.text) { _, newText in
                guard isStreamingTail else { return }
                pendingText = newText
                scheduleRender()
            }
            .onChange(of: isStreamingTail) { _, streaming in
                if !streaming {
                    renderTask?.cancel()
                    pendingText = nil
                    renderedText = bubble.text
                } else if renderedText == nil {
                    renderedText = bubble.text
                }
            }
        }
    }
    private var rowHeader: some View {
        HStack(spacing: ClutchSpacing.tight) {
            Text(bubble.role == .user ? "You" : "Agent")
                .font(.caption.weight(.semibold))
                // The bubble says who is speaking, so this word is
                // decoration for the eye and stays out of the ear's way.
                .accessibilityHidden(true)
            if let time = bubble.recordedAt {
                Text(time, style: .time)
                    .font(.caption)
                    .environment(\.timeZone, TimeZone(identifier: "America/Chicago") ?? .current)
            }
            copyButton
            failedTurnAction
        }
        .foregroundStyle(.secondary)
    }

    /// The copy action every message carries.
    private var copyButton: some View {
        Button {
            copyMessage()
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.caption)
        }
        .buttonStyle(.plain)
        .clutchFocusRing()
        .clutchTapTarget()
        .accessibilityLabel(copied ? "Copied" : "Copy Message")
        .help(copied ? "Copied" : "Copy Message")
    }

    /// The action the turn that failed carries:  a retry when the
    /// failure certainly never reached the sidecar, and a check of the
    /// thread when it may have been taken and be running now.
    @ViewBuilder
    private var failedTurnAction: some View {
        if let delivery = failedTurnDelivery {
            if delivery == .uncertain {
                checkThreadButton
            } else {
                retryButton
            }
        }
    }

    /// The action a turn of uncertain delivery carries:  the owner is
    /// sent to the thread, because the sidecar may have taken the turn
    /// and be running it now.
    private var checkThreadButton: some View {
        Button {
            onCheckThread()
        } label: {
            Image(systemName: "list.bullet.rectangle")
                .font(.caption)
        }
        .buttonStyle(.plain)
        .clutchFocusRing()
        .clutchTapTarget()
        .foregroundStyle(ClutchColor.warning)
        .accessibilityLabel("Check Thread")
        .help("Check The Thread")
    }

    /// The retry action the turn that failed carries.
    private var retryButton: some View {
        Button {
            onRetry()
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.caption)
        }
        .buttonStyle(.plain)
        .clutchFocusRing()
        .clutchTapTarget()
        .foregroundStyle(ClutchColor.danger)
        .accessibilityLabel("Retry Message")
        .help("Retry This Message")
    }

    /// Puts the message on the pasteboard and says so for a moment.
    private func copyMessage() {
        MessageClipboard.copy(bubble.text)
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    private func scheduleRender() {
        guard renderTask == nil else { return }
        renderTask = Task { @MainActor in
            defer { renderTask = nil }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let pendingText else { return }
            renderedText = pendingText
        }
    }
}

#if os(iOS)
@Observable @MainActor
final class PermissionReviewPresentation {
    private var modal: UUID?
    private var destination: (target: PermissionReviewTarget, presenter: UUID?)?

    func open(_ target: PermissionReviewTarget) {
        destination = (target, modal)
    }

    func registerModal(_ id: UUID) {
        modal = id
    }

    func unregisterModal(_ id: UUID) {
        guard modal == id else { return }
        modal = nil
        if let destination, destination.presenter == id {
            self.destination = (destination.target, nil)
        }
    }

    func binding(for presenter: UUID?) -> Binding<PermissionReviewTarget?> {
        Binding {
            guard let destination = self.destination, destination.presenter == presenter else { return nil }
            return destination.target
        } set: { target in
            if target == nil, self.destination?.presenter == presenter {
                self.destination = nil
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var permissionReviewPresentation: PermissionReviewPresentation? = nil
}

/// Present over a live New Thread sheet so its running turn stays in place.
struct NewThreadPermissionReview: ViewModifier {
    @Environment(\.permissionReviewPresentation) private var presentation
    @State private var presenter = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { presentation?.registerModal(presenter) }
            .onDisappear { presentation?.unregisterModal(presenter) }
            .sheet(item: presentation?.binding(for: presenter) ?? .constant(nil)) { target in
                PermissionReviewSheet(target: target)
            }
    }
}

struct PermissionReviewTarget: Identifiable {
    let id = UUID()
    let host: ClutchHost
    let threadId: String
    let engine: String
    let requestId: String

    func fetch() async throws -> PermissionReview {
        try await ChatSessionClient.reviewPermission(
            host: host, threadId: threadId, engine: engine, requestId: requestId
        )
    }
}

struct PermissionReviewSheet: View {
    let target: PermissionReviewTarget
    @Environment(\.dismiss) private var dismiss
    @State private var review: PermissionReview?
    @State private var connectionFailed = false
    @State private var refreshCount = 0
    @State private var isAnswering = false
    @State private var answerFailures = 0
    @State private var answerNotice: String?
    @State private var isVisible = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ClutchSpacing.cozy) {
                    content
                    if let answerNotice {
                        Text(answerNotice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: 600, alignment: .leading)
                .padding(ClutchSpacing.gutter)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Review Approval")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .task(id: refreshCount) {
            review = nil
            connectionFailed = false
            answerNotice = nil
            do {
                let response = try await target.fetch()
                guard !Task.isCancelled else { return }
                review = response
            } catch {
                guard !Task.isCancelled else { return }
                connectionFailed = true
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch review {
        case .ready(_, let request, let queuedCount, let denyOptionId):
            PermissionCard(
                request: request,
                queuedCount: queuedCount,
                answerFailures: answerFailures,
                offersCancellation: denyOptionId == nil
            ) { answer in
                submit(answer)
            }
        case .waiting(_, let denyOptionId):
            notice("Approval Is Waiting", message: "An earlier request is ahead of this one.")
            HStack {
                Button("Check Again") { refreshCount += 1 }
                    .buttonStyle(.bordered)
                Button("Deny", role: .destructive) {
                    submit(AcpPermissionAnswer(requestId: target.requestId, optionId: denyOptionId))
                }
                .buttonStyle(.bordered)
                if isAnswering { ProgressView() }
            }
            .disabled(isAnswering)
        case .unavailable:
            notice("Approval Unavailable", message: "The host has no active approval for this request.")
        case nil:
            if connectionFailed {
                notice("Couldn’t Load Approval", message: "Check the host connection and try again.")
                Button("Try Again") { refreshCount += 1 }
                    .buttonStyle(.bordered)
            } else {
                ProgressView("Loading Approval…")
                    .padding(.vertical)
            }
        }
    }

    private func notice(_ title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("clutch-approval-review-status")
    }

    private func submit(_ answer: AcpPermissionAnswer) {
        guard isVisible, !isAnswering, let review, let refusal = review.refusal,
              answer.requestId == target.requestId else { return }
        switch review {
        case .ready(_, let request, _, _):
            guard request.accepts(answer) else { return }
        case .waiting:
            guard answer.optionId == refusal.optionId else { return }
        case .unavailable:
            return
        }

        isAnswering = true
        answerNotice = nil
        Task {
            defer { isAnswering = false }
            do {
                let latest = try await target.fetch()
                guard isVisible else { return }
                guard latest == review else {
                    self.review = latest
                    answerNotice = Copy.gap("The approval changed.", "Review its current status before answering.")
                    answerFailures += 1
                    return
                }
                guard await ChatSessionClient.answerPermission(
                    host: target.host,
                    sessionId: refusal.chatId,
                    requestId: answer.requestId,
                    optionId: answer.optionId
                ) else {
                    answerNotice = Copy.gap("The permission answer could not be confirmed.", "Try again.")
                    answerFailures += 1
                    return
                }
                PermissionReviewSettlement.record(
                    hostId: target.host.id, engine: target.engine,
                    chatId: refusal.chatId, requestId: target.requestId
                )
                if isVisible { dismiss() }
            } catch {
                answerNotice = Copy.gap("The permission answer could not be confirmed.", "Try again.")
                answerFailures += 1
            }
        }
    }
}
#endif
