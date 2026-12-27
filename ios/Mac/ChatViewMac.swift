import SwiftUI
import Foundation
import AppKit

/// Stable device UID for this Mac's 1:1 agent thread (the relay receiver).
/// iOS uses the vendor id; macOS has none, so one is minted once and kept.
enum MacChatIdentity {
    private static let key = "codes.clutch.mac-device-uid"

    static var deviceUid: String {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: key), !saved.isEmpty { return saved }
        let uid = "clutch-mac-\(UUID().uuidString.prefix(8).lowercased())"
        defaults.set(uid, forKey: key)
        return uid
    }
}

/// The thread rail's width, persisted so the window reopens the way it was
/// left.  Clamped on read as well as on drag, so a stale or hand-edited value
/// can never open a rail that swallows the chat.
enum MacSidebarWidth {
    private static let key = "codes.clutch.mac-sidebar-width"
    static let fallback: CGFloat = 248
    static let range: ClosedRange<CGFloat> = 180 ... 460

    static var current: CGFloat {
        let saved = UserDefaults.standard.double(forKey: key)
        guard saved > 0 else { return fallback }
        return min(max(saved, range.lowerBound), range.upperBound)
    }

    static func save(_ width: CGFloat) {
        UserDefaults.standard.set(min(max(width, range.lowerBound), range.upperBound), forKey: key)
    }

    /// Forgets the saved width, so the rail opens at its default again.
    static func reset() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// How much of the transcript the Mac shows, kept between launches.
///
/// The reader picks this once and it stays:  a reader who wants the
/// transcript short should not have to say so again on every thread.
enum MacTranscriptVerbosity {
    private static let key = "codes.clutch.mac-transcript-verbosity"

    static var current: MacTranscriptModel.Verbosity {
        let saved = UserDefaults.standard.string(forKey: key) ?? ""
        return MacTranscriptModel.Verbosity(rawValue: saved) ?? .normal
    }

    static func save(_ verbosity: MacTranscriptModel.Verbosity) {
        UserDefaults.standard.set(verbosity.rawValue, forKey: key)
    }
}

/// One bubble from `GET /clutch/v1/thread`.
struct ThreadBubble: Identifiable, Equatable, Decodable {
    var id: String
    var senderUid: String
    var text: String
    /// Unix milliseconds, as the sidecar sends them.
    var sentAt: Double
    var kind: String

    var date: Date { Date(timeIntervalSince1970: sentAt / 1000) }
}

/// A prompt sent from this Mac, kept client-side: the relay only ever posts
/// agent bubbles to the cloud thread, so user turns would otherwise vanish
/// on relaunch. Capped; same device only.
struct LocalPrompt: Identifiable, Equatable, Codable {
    var id: UUID = UUID()
    var text: String
    var at: Date
}

/// Minimal client for `GET /clutch/v1/thread` (see `chat-bridge.ts`). Same
/// chat-token gate as the send path; the CometChat key never leaves the
/// sidecar.
struct ChatThreadClient {
    var host: ClutchHost

    func fetch(deviceUid: String, limit: Int = 50) async throws -> [ThreadBubble] {
        guard let token = host.chatToken, !token.isEmpty else { throw ChatClientError.missingToken }
        var comps = URLComponents()
        comps.scheme = host.origin.scheme
        comps.host = host.origin.host
        comps.port = host.chatPort
        comps.path = "/clutch/v1/thread"
        comps.queryItems = [
            URLQueryItem(name: "uid", value: deviceUid),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let url = comps.url else { throw ChatClientError.badHost }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let status = (resp as? HTTPURLResponse)?.statusCode, status == 200 else {
            throw ChatClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        struct Payload: Decodable { var messages: [ThreadBubble] }
        return (try? JSONDecoder().decode(Payload.self, from: data))?.messages ?? []
    }
}

/// Which backend a Mac chat turn runs through. DeepSeek and MiniMax route
/// by model on the sidecar; MiniMax Code and Muse Code resume a direct
/// thread of that engine.
enum ChatEngine: String, CaseIterable, Identifiable {
    case deepseek
    case minimax
    case mcode
    case muse
    case zcode

    var id: String { rawValue }

    /// The engine id the sidecar knows this one by.
    var sidecarId: String { rawValue }

    var label: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .minimax: return "MiniMax"
        case .mcode: return "MiniMax Code"
        case .muse: return "Muse Code"
        case .zcode: return "Z Code"
        }
    }
}

/// Which conversation the Mac surface shows.
///
/// The workspace is the coding surface: an engine, the threads it owns, and
/// the transcript.  The agent chat is the relay conversation, where a paired
/// agent answers through the sidecar.  They are two kinds of conversation
/// rather than two engines, so the owner picks one and the engine picker
/// then says which engine runs it.
public enum MacSurface: String {
    case workspace
    case agent
}

/// A native macOS conversation surface: the agent thread renders from the sidecar
/// thread endpoint (the CometChat kit SDK is iOS-only), the native input bar
/// owns the send path through `ChatSessionClient`, and the turn streams back
/// live into a pending bubble before the authoritative refresh.
public struct ChatView: View {
    @Environment(\.openWindow) private var openWindow
    /// The commands the menu bar offers.
    ///
    /// The window registers what its commands do, so the menu bar can reach
    /// them whether the thread rail is showing or hidden.
    @Environment(MacWorkspaceCommands.self) private var commands
    /// The window this view is in, so the menu bar can find the window in
    /// front when two are open.
    @State private var commandWindow: NSWindow?
    /// What this window's commands do, held by the menu bar.
    @State private var commandRegistration: MacWorkspaceCommands.Registration?
    /// Whether the user asked for reduced motion.  The sidebar slide is the
    /// one animation here, and it is skipped when it is on.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    /// The rows the transcript shows.
    ///
    /// The rows are derived by `MacTranscriptModel`, so this view renders a
    /// transcript instead of being one.
    typealias Row = MacTranscriptModel.Row

    @State private var phase: Phase = .loading
    @State private var showingMuseSignIn = false
    /// Fixed by the top-level tab, so Workspace and Quick Chat stay distinct.
    private let surface: MacSurface
    @State private var engine: ChatEngine = .deepseek
    @State private var agentBubbles: [ThreadBubble] = []
    @State private var localPrompts: [LocalPrompt] = MacChatStore.loadPrompts()
    @State private var codeChatId: String?
    @State private var codeRemoteId: String?
    @State private var codeCwd: String?
    @State private var codeLoaded: [AcpHistoryEntry] = []
    @State private var codePending: [LocalPrompt] = []
    @State private var showingSessions = false
    /// Whether the thread rail is showing.
    ///
    /// The rail comes back as it was left:  the choice is kept in the Mac's
    /// own preferences, the same place the rail's width is kept.
    @State private var showingSidebar = MacWindowPreferences.isRailVisible()
    @State private var sidebarSessions: [AcpSessionInfo] = []
    @State private var sidebarLoading = false
    @State private var sidebarError: String?
    @State private var sidebarLoadingId: String?
    @State private var failedSidebarSession: AcpSessionInfo?
    @State private var sessionLoadTask: Task<Void, Never>?
    @State private var sessionLoadToken = UUID()
    /// User-resized rail width.  Persisted so the window comes back the way it
    /// was left; the drag itself lives in `ThreadSidebar`'s trailing edge.
    @State private var sidebarWidth: CGFloat = MacSidebarWidth.current
    @State private var sidebarProjects: [SessionsClient.Project] = []
    @State private var sidebarFolderScope: String?
    @State private var sidebarFolders: Set<String> = []
    @State private var sidebarLimit = MacThreadFolderScope.pageSize
    @State private var sidebarHasMore = false
    /// True when the sidebar page is already as wide as the sidecar serves and
    /// older threads still exist beyond it.
    @State private var sidebarLoadMoreCapReached = false
    @State private var loadingMoreSidebar = false
    @State private var previewSession: SessionsClient.PreviewSession?
    @State private var previewTarget: AcpSessionInfo?
    @State private var previewLoadingId: String?
    @State private var previewError: String?
    @State private var previewToken = UUID()
    @State private var previewSteerText = ""
    @State private var previewSteering = false
    @State private var previewSteerNote: String?
    @State private var didConsumeInitialThreadRequest = false
    @State private var runningSessionRegistry = MacRunningSessionRegistry.shared
    @State private var runningRegistryOwner = UUID()
    /// When true the sidebar also lists archived threads so they can be
    /// restored; archiving a thread would otherwise make it unreachable.
    @State private var showArchived = false
    /// Newest real usage record for the open thread, pushed by the sidecar's
    /// SSE stream.  Nil until the engine reports one.
    @State private var activeUsage: AcpSessionUsage?
    @State private var turnMetrics: [String: AcpTurnMetrics] = [:]
    @State private var latestTurnMetrics: AcpTurnMetrics?
    @State private var runningModel: String?
    @State private var handoffMode: ClutchHandoffMode?
    @State private var showingQuickOpen = false
    @State private var quickOpenQuery = ""
    @State private var scrollingTranscript = false
    @State private var nearTranscriptEnd = true
    @State private var activeContextControls: MuseContextControls?
    @State private var contextControlsRevision = UUID()
    @State private var draft: String = ""
    @State private var sessionId: String?
    @State private var sending: Bool = false
    @State private var liveTurn = ChatTurnBuffer()
    @State private var turnGeneration = UUID()
    @State private var queuedMessages: [QueuedMessage] = []
    @State private var queuePaused = false
    @State private var steering = false
    @State private var steeringSupported = false
    @State private var followLatest = true
    @State private var verbosity: MacTranscriptModel.Verbosity = MacTranscriptVerbosity.current
    /// Whether the panel on the right is showing.
    @State private var showingInspector = false
    /// The turns the reader folded away.
    ///
    /// The turns are held by their stable identity, so a turn the reader
    /// folded stays folded when the thread grows and the turn numbers move.
    @State private var collapsedTurns: Set<String> = []

    private struct QueuedMessage: Identifiable {
        let id = UUID()
        let text: String
        let images: [ChatAttachment]
        let model: String
        let effort: String?
        let museOptions: MuseLaunchOptions?
        let contextPolicy: MuseContextPolicy?
        let hostId: UUID?
        let engine: ChatEngine
        let surface: MacSurface
        let remoteId: String?
    }
    @State private var thoughtLine: String?
    @State private var sendError: String?
    /// The handoff’s own notice, when there is one.
    @State private var handoffBanner: ClutchErrorBannerState?
    /// The engine's execution plan, as it last reported it.
    @State private var plan: [AcpPlanEntry] = []
    /// The permission requests the engine is waiting on, oldest first.
    ///
    /// The engine asks one question at a time, but a second request can land
    /// before the first is answered.  The queue keeps the earlier one on
    /// screen instead of dropping it behind the newer card.
    @State private var pendingPermissions = PermissionRequests()
    /// How many answers were dropped because the request they named was no
    /// longer the one on screen.
    @State private var permissionStaleAnswers = 0
    @State private var approvalActivityThread: TurnThreadKey?

    /// The request on screen.
    private var pendingPermission: AcpPermissionRequest? { pendingPermissions.first }
    /// What the surface knows about the host, and when it looks again.
    ///
    /// The rail and the host's health used to be a snapshot taken when the
    /// window opened, so a thread that started or finished elsewhere never
    /// appeared in the rail, and a host that had gone away still looked
    /// reachable.  The surface asks the host again, and holds the answer.
    @State private var hostWatch = MacHostWatch()
    @State private var mcodeAvailable: Bool = true
    @State private var sendTask: Task<Void, Never>?
    @State private var showingCwdEditor = false
    /// Whether the file browser is open.
    @State private var showingFiles = false
    @State private var showingProjects = false
    /// The host project open in the cross-tool workspace.
    @State private var hostProject: SessionsClient.Project?
    /// Filed onto the next thread this window creates.
    @State private var pendingHostProjectID: String?
    /// Whether the working-folder picker is open.
    @State private var showingFolderPicker = false
    /// The tree the file browser is rooted at; nil browses the working
    /// folder, while a set root deep-links the browser somewhere else.
    @State private var filesBrowseRoot: String?
    @State private var cwdDraft: String = ""
    @State private var pinnedIds: Set<String> = []
    /// Tool calls from the in-flight turn; folded into the transcript on done.
    private var streamingText: String { liveTurn.text }
    private var liveTools: [ChatTurnBuffer.Tool] { liveTurn.tools }

    /// What the composer says about dictation right now.
    ///
    /// The strip is the one the phone composers use, so a refused
    /// permission reads the same everywhere.
    private var dictationState: DictationAffordanceState {
        DictationAffordance.state(of: dictation)
    }

    @State private var showFind = false
    @State private var findText = ""
    @State private var findFocusId: String?
    @State private var findNonce = 0
    @StateObject private var dictation = DictationController()
    @State private var draftBase = ""
    /// Images attached to the next turn, the way the web canvas attaches
    /// files to a message.
    @State private var attachments: [ChatAttachment] = []
    /// The host's engine catalog: which engines it runs, which models each
    /// offers, and which effort levels it accepts.
    @State private var catalog: EngineCatalog?
    /// The model the owner picked, if any.  Nil means "the engine's own
    /// default": a thread keeps the model it was created with unless the
    /// owner picks another one.
    @State private var selectedModel: String?
    /// The reasoning effort the owner picked, if any.
    @State private var selectedEffort: String?
    @AppStorage(ChatModelChoicePreferences.storageKey)
    private var chatModelChoicesJSON = ""
    @State private var showingModelVisibility = false
    @State private var selectedPreset: ThreadRolePreset?
    @AppStorage(RolePresetPreferences.storageKey)
    private var rolePresetPreferencesJSON = ""
    @AppStorage(ModelVisibilityPreferences.storageKey)
    private var modelVisibilityPreferencesJSON = ""
    @AppStorage(MuseLaunchPreferences.storageKey)
    private var museLaunchPreferencesJSON = ""
    @AppStorage(MuseContextPreferences.storageKey)
    private var museContextPreferencesJSON = ""

    let activeHost: ClutchHost?

    /// The paired-host store.  The Mac app pairs the same way the phone
    /// does, so the chat surface can point at another machine — a Linux
    /// server running Muse Code, for example — instead of only this Mac.
    let store: HostStore?
    private let initialThreadRequest: MacThreadWindowRequest?

    public init(
        activeHost: ClutchHost? = nil,
        store: HostStore? = nil,
        initialSurface: MacSurface = .workspace,
        initialThreadRequest: MacThreadWindowRequest? = nil
    ) {
        self.activeHost = activeHost
        self.store = store
        self.surface = initialSurface
        self.initialThreadRequest = initialThreadRequest
    }

    private var deviceUid: String { MacChatIdentity.deviceUid }

    /// True when the coding workspace is showing.
    ///
    /// The workspace keeps an engine's threads and its transcript; the agent
    /// chat keeps the relay conversation instead.  Everything that used to
    /// ask whether an engine had threads now asks this, because every engine
    /// Clutch can run has them.
    private var isWorkspace: Bool { surface == .workspace }

    /// The name of an engine, from the catalog when the host published one.
    ///
    /// The catalog is the source of truth for these names, so a host that
    /// calls an engine something else is shown as it calls it, which is what
    /// the phone already does.  The built-in name stands in when there is no
    /// catalog, or when the catalog does not mention this engine.
    private func engineName(_ candidate: ChatEngine) -> String {
        catalog?.descriptor(candidate.sidecarId)?.label ?? candidate.label
    }

    /// The engines this host can run, from its catalog.  A host that answers
    /// with no catalog falls back to the built-in list, so the picker is
    /// never empty.
    private var availableEngines: [ChatEngine] {
        guard let catalog else { return ChatEngine.allCases }
        let listed = ChatEngine.allCases.filter { candidate in
            guard let descriptor = catalog.descriptor(candidate.sidecarId) else { return false }
            return descriptor.available
        }
        return listed.isEmpty ? ChatEngine.allCases : listed
    }

    /// The engines the engine picker offers right now.
    ///
    /// The workspace offers every engine the host runs, because every one of
    /// them keeps a thread log.  The agent chat offers the hosted engines,
    /// because that is what the relay answers with.
    private var offeredEngines: [ChatEngine] {
        guard !isWorkspace else { return availableEngines }
        let relay = availableEngines.filter { $0 == .deepseek || $0 == .minimax }
        // A host that runs neither hosted engine still gets a picker.
        return relay.isEmpty ? availableEngines : relay
    }

    /// The models the picked engine offers, from the catalog.
    private var engineModels: [EngineModel] {
        catalog?.descriptor(engine.sidecarId)?.models ?? []
    }

    private var visibleEngineModels: [EngineModel] {
        ModelVisibilityPreferences.visibleModels(
            all: engineModels,
            engineID: engine.sidecarId,
            hostKey: modelVisibilityHostKey,
            preferencesJSON: modelVisibilityPreferencesJSON
        )
    }

    private var modelVisibilityHostKey: String {
        activeHost?.id.uuidString ?? "unpaired"
    }

    private var presetResolution: RolePresetResolution? {
        RolePresetPreferences.resolve(
            selectedPreset, descriptor: catalog?.descriptor(engine.sidecarId),
            engineID: engine.sidecarId, hostKey: modelVisibilityHostKey,
            preferencesJSON: rolePresetPreferencesJSON, visibilityJSON: modelVisibilityPreferencesJSON,
            requiresImages: !attachments.isEmpty
        )
    }

    private var nextModel: String? {
        if let presetResolution { return presetResolution.modelId }
        return selectedModel
    }

    private var nextEffort: String? {
        if let presetResolution { return presetResolution.effort }
        return selectedEffort
    }

    private func setNextModel(_ model: String?) {
        if !rememberPresetChange({ choice in
            choice.modelId = model
            choice.keepSessionModel = model == nil
        }) {
            selectedModel = model
            rememberAgentModelChoice()
        }
    }

    private func setNextEffort(_ effort: String?) {
        if !rememberPresetChange({ $0.effort = effort }) {
            selectedEffort = effort
            rememberAgentModelChoice()
        }
    }

    private func rememberAgentModelChoice() {
        guard !isWorkspace, let host = activeHost else { return }
        chatModelChoicesJSON = ChatModelChoicePreferences.setting(
            .init(modelID: selectedModel, effort: selectedEffort),
            engineID: engine.sidecarId,
            hostKey: host.id.uuidString,
            preferencesJSON: chatModelChoicesJSON
        )
    }

    private func restoreAgentModelChoice() {
        guard !isWorkspace, let host = activeHost else { return }
        let choice = ChatModelChoicePreferences.choice(
            engineID: engine.sidecarId,
            hostKey: host.id.uuidString,
            preferencesJSON: chatModelChoicesJSON
        )
        selectedModel = choice?.modelID
        selectedEffort = choice?.effort
    }

    private func rememberPresetChange(_ edit: (inout RolePresetChoice) -> Void) -> Bool {
        guard let preset = selectedPreset, preset.remembersOverrides else {
            selectedPreset = nil
            return false
        }
        rolePresetPreferencesJSON = RolePresetPreferences.updating(
            preset: preset, engineID: engine.sidecarId, hostKey: modelVisibilityHostKey,
            preferencesJSON: rolePresetPreferencesJSON, edit
        )
        return true
    }

    private var museLaunchOptions: MuseLaunchOptions? {
        guard engine == .muse, activeHost != nil else { return nil }
        return MuseLaunchPreferences.options(
            hostKey: modelVisibilityHostKey,
            preferencesJSON: museLaunchPreferencesJSON
        )
    }

    private var museContextPolicy: MuseContextPolicy? {
        guard engine == .muse, activeHost != nil else { return nil }
        return MuseContextPreferences.policy(
            hostKey: modelVisibilityHostKey,
            preferencesJSON: museContextPreferencesJSON
        )
    }

    private var canManuallyCompactContext: Bool {
        isWorkspace && engine == .muse && codeRemoteId != nil && codeChatId != nil
            && !sending && !isPreviewingThread && activeContextControls?.supportsCompaction == true
    }

    private var sidebarFolderOptions: [String] {
        MacThreadFolderScope.folderOptions(from: sidebarFolders)
    }

    /// The effort levels the picked engine accepts, from the catalog.
    private var engineEfforts: [String] {
        let descriptor = catalog?.descriptor(engine.sidecarId)
        return (selectedPreset?.remembersOverrides == true ? descriptor?.advertisedEffortLevels : descriptor?.effortLevels) ?? []
    }

    /// Load the host's catalog.
    ///
    /// The catalog's first row is only what the picker shows by default; it
    /// is not sent with a turn unless the owner picked it, because a
    /// resumed thread keeps the model and effort it was created with.
    private func loadCatalog(expectedGeneration: UUID? = nil, for requestedEngine: ChatEngine? = nil) async {
        guard let host = activeHost else { return }
        let generation = expectedGeneration ?? turnGeneration
        let targetEngine = requestedEngine ?? engine
        let loaded = try? await EngineCatalogClient(host: host).fetch(engine: targetEngine.sidecarId)
        guard activeHost?.id == host.id,
              engine == targetEngine,
              turnGeneration == generation else { return }
        guard let loaded else { return }
        catalog = loaded
        let descriptor = loaded.descriptor(engine.sidecarId)
        if isWorkspace {
            // Workspace choices belong to the selected thread and are never
            // restored from Quick Chat preferences.
            if let selectedModel, descriptor?.models.contains(where: { $0.id == selectedModel }) != true {
                self.selectedModel = nil
            }
            if let selectedEffort, descriptor?.effortLevels.contains(selectedEffort) != true {
                self.selectedEffort = nil
            }
        } else {
            guard let descriptor else { return }
            restoreAgentModelChoice()
            let supportedChoice = ChatModelChoicePreferences.validated(
                .init(modelID: selectedModel, effort: selectedEffort),
                models: descriptor.models,
                efforts: descriptor.effortLevels
            )
            selectedModel = supportedChoice?.modelID
            selectedEffort = supportedChoice?.effort
            rememberAgentModelChoice()
        }
    }

    /// What the model picker shows when the owner has not picked one: the
    /// engine itself.  Naming a model would claim the thread runs it, and
    /// an untouched thread keeps whatever model it was created with —
    /// which the client does not know.
    private var displayModel: String {
        if let nextModel {
            return engineModels.first(where: { $0.id == nextModel })?.displayLabel ?? nextModel
        }
        if let reported = activeUsage?.model ?? sidebarSessions.first(where: { $0.sessionId == codeRemoteId })?.model {
            return engineModels.first(where: { $0.id == reported })?.displayLabel ?? reported
        }
        return "Default Model"
    }

    /// The last derivation and the inputs it came from.  A reference box,
    /// so reading the cache never counts as a state change.
    private final class TranscriptDerivationCache {
        var key: Int?
        var rows: [Row] = []
        var turns: [MacTranscriptModel.Turn] = []
    }

    @State private var transcriptCache = TranscriptDerivationCache()

    /// The rows and turns, derived once per distinct input set.
    ///
    /// Every access used to rebuild the whole model — stable-identifier
    /// hashing per history entry, turn numbering, grouping — and a body
    /// pass touches rows, the ledger, and find several times, so a long
    /// thread paid the full derivation several times per frame and again
    /// per streamed chunk.  The key hashes every input the derivation
    /// reads; a hit returns the last derivation untouched.
    private var derivedTranscript: (rows: [Row], turns: [MacTranscriptModel.Turn]) {
        let key = derivationKey
        if transcriptCache.key == key {
            return (transcriptCache.rows, transcriptCache.turns)
        }
        let model = buildTranscriptModel()
        let rows = model.rows
        let turns = model.turns
        transcriptCache.key = key
        transcriptCache.rows = rows
        transcriptCache.turns = turns
        return (rows, turns)
    }

    /// Every input the derivation reads, hashed.  Text hashes are the
    /// process-seeded kind on purpose: the key only has to tell this
    /// run's inputs apart, unlike row identity, which must be stable.
    /// Optionals hash as themselves, never through a default: a missing
    /// value and an empty one are different inputs, and a key that
    /// conflates them serves a stale transcript after a real change.
    private var derivationKey: Int {
        var hasher = Hasher()
        hasher.combine(isWorkspace)
        hasher.combine(verbosity.rawValue)
        hasher.combine(deviceUid)
        hasher.combine(localPrompts.count)
        for prompt in localPrompts {
            hasher.combine(prompt.id)
            hasher.combine(prompt.text)
            hasher.combine(prompt.at)
        }
        hasher.combine(agentBubbles.count)
        for bubble in agentBubbles {
            hasher.combine(bubble.id)
            hasher.combine(bubble.senderUid)
            hasher.combine(bubble.text)
            hasher.combine(bubble.sentAt)
            hasher.combine(bubble.kind)
        }
        hasher.combine(codeLoaded.count)
        for entry in codeLoaded {
            hasher.combine(entry.sessionId)
            hasher.combine(entry.kind)
            hasher.combine(entry.text)
            hasher.combine(entry.toolCallId)
            hasher.combine(entry.toolStatus)
            hasher.combine(entry.parentToolCallId)
            hasher.combine(entry.toolInput)
            hasher.combine(entry.toolOutput)
            hasher.combine(entry.at)
        }
        hasher.combine(codePending.count)
        for prompt in codePending {
            hasher.combine(prompt.id)
            hasher.combine(prompt.text)
            hasher.combine(prompt.at)
        }
        hasher.combine(liveTools.count)
        for tool in liveTools {
            hasher.combine(tool.id)
            hasher.combine(tool.name)
            hasher.combine(tool.status)
            hasher.combine(tool.parentId)
            hasher.combine(tool.input)
            hasher.combine(tool.output)
        }
        hasher.combine(streamingText)
        hasher.combine(thoughtLine)
        hasher.combine(sendError)
        hasher.combine(sending)
        return hasher.finalize()
    }

    /// The transcript inputs, derived from the state this view holds.
    ///
    /// The derivation lives in `MacTranscriptModel`, so this view renders a
    /// transcript instead of being one, and the turn that is running is
    /// part of that transcript rather than a pane beside it.
    private func buildTranscriptModel() -> MacTranscriptModel {
        var model = MacTranscriptModel()
        model.workspace = isWorkspace
        model.verbosity = verbosity
        model.prompts = localPrompts.map {
            MacTranscriptModel.Prompt(id: $0.id.uuidString, text: $0.text, at: $0.at)
        }
        model.messages = agentBubbles.map {
            MacTranscriptModel.Message(
                id: $0.id,
                text: $0.text,
                date: $0.date,
                fromAgent: $0.senderUid != deviceUid,
                isCard: $0.kind == "card"
            )
        }
        // The parent map is built once for this derivation.  A tool that
        // runs other tools is the parent of them, and the map is the same
        // for every row, so building it per row would make a long thread
        // cost more the longer it gets.
        let parents = toolParents
        model.history = codeLoaded.enumerated().map { index, entry in
            MacTranscriptModel.HistoryEntry(
                id: Self.historyRowID(entry, at: index),
                text: entry.text,
                at: entry.at.map { Date(timeIntervalSince1970: $0 / 1000) },
                fromAgent: entry.kind != "user_message_chunk",
                isThought: entry.kind == "agent_thought_chunk",
                isTool: entry.isTool,
                toolStatus: entry.isTool ? (entry.toolStatus ?? "completed") : nil,
                toolDepth: entry.isTool ? ToolCallDepth.depth(of: entry.toolCallId, parents: parents) : 0,
                toolInput: entry.toolInput,
                toolOutput: entry.toolOutput
            )
        }
        model.pending = codePending.map {
            MacTranscriptModel.Prompt(id: $0.id.uuidString, text: $0.text, at: $0.at)
        }
        model.tools = liveTools.map { tool in
            MacTranscriptModel.ToolCall(
                id: tool.id,
                name: tool.name,
                status: tool.status,
                depth: ToolCallDepth.depth(of: tool.id, parents: parents),
                input: tool.input,
                output: tool.output
            )
        }
        model.live = MacTranscriptModel.Live(
            text: streamingText,
            thought: thoughtLine,
            failure: sendError,
            running: sending
        )
        return model
    }

    private static func historyRowID(_ entry: AcpHistoryEntry, at index: Int) -> String {
        MacTranscriptModel.stableIdentifier([
            entry.sessionId,
            entry.toolCallId ?? "entry",
            String(index),
            entry.at.map { String($0) } ?? "",
        ])
    }

    /// The rows the transcript shows.
    private var rows: [Row] { derivedTranscript.rows }

    /// The transcript as the ledger shows it:  a header for each turn, then
    /// the rows of that turn.
    ///
    /// The header comes before the first row of the turn, so a reader sees
    /// where a turn began before they read what it did.
    private var ledger: [MacLedgerItem] {
        // The derivation is cached behind derivedTranscript and the turn
        // headers are looked up in a table, so a long thread costs one
        // derivation per input change and one lookup per row.
        let derived = derivedTranscript
        let headers = Dictionary(
            derived.turns.map { ($0.number, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var out: [MacLedgerItem] = []
        var seen: Set<Int> = []
        for row in derived.rows {
            let number = row.turn ?? 1
            let header = headers[number]
            if !seen.contains(number) {
                seen.insert(number)
                if let header { out.append(.header(header)) }
            }
            // A folded turn keeps its header and loses its rows.
            if let header, collapsedTurns.contains(header.id) { continue }
            out.append(.row(row))
        }
        return out
    }

    /// Folds a turn away, or opens it again.
    private func toggleTurn(_ id: String) {
        if collapsedTurns.contains(id) {
            collapsedTurns.remove(id)
        } else {
            collapsedTurns.insert(id)
        }
    }

    /// The name of the open thread, for the titlebar.
    ///
    /// A window called Workspace says nothing about what is in it, and a
    /// thread has a name the engine gave it.
    private var threadName: String {
        if let preview = previewSession, let title = preview.title, !title.isEmpty {
            return title
        }
        if let remoteId = codeRemoteId,
           let session = sidebarSessions.first(where: { $0.sessionId == remoteId }) {
            let title = session.displayTitle
            if !title.isEmpty { return title }
        }
        return isWorkspace ? "Workspace" : "Quick Chat"
    }

    /// The session id of the thread on screen, when there is one.
    ///
    /// The Mac shows a thread three ways:  a preview of a stored thread, a
    /// code thread that is running, and a live chat.  Each one names the
    /// thread differently, and the handoff needs the id the host knows
    /// the thread by.
    private var handoffSessionId: String? {
        previewTarget?.sessionId ?? previewSession?.remoteSessionId ?? codeRemoteId ?? sessionId
    }

    /// Hands the thread on screen to the phone.
    ///
    /// The host is the only always-on channel the two devices share, so
    /// the handoff rides the host, and a handoff that did not reach the
    /// phone says so in the shared banner rather than passing for a send.
    private func sendToPhone() {
        guard let host = activeHost else {
            handoffBanner = ClutchErrorBannerState(
                severity: .error,
                message: "No host is paired on this Mac."
            )
            return
        }
        guard let sessionId = handoffSessionId else {
            handoffBanner = ClutchErrorBannerState(
                severity: .error,
                message: "This thread has no session to hand off yet."
            )
            return
        }
        let payload = PhoneHandoffPayload(
            hostOrigin: host.origin.absoluteString,
            engine: engine.sidecarId,
            sessionId: sessionId,
            title: threadName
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

    /// Tells the menu bar what this window's commands do.
    ///
    /// A menu item cannot reach the state of a view it does not own, so the
    /// window says here what New Thread and Refresh Thread mean while it is
    /// in front.
    private func registerCommands() {
        let registration = commandRegistration ?? MacWorkspaceCommands.Registration()
        registration.window = commandWindow
        registration.newThread = {
            if isWorkspace {
                startMcodeThread()
            } else {
                draft = ""
            }
        }
        registration.refresh = {
            Task { await refreshThread() }
        }
        registration.newWindow = {
            openNewThreadWindow()
        }
        registration.sendToPhone = {
            sendToPhone()
        }
        registration.threadName = threadName
        commandRegistration = registration
        commands.register(registration)
    }

    /// Where the focused match sits, in the words a reader uses.
    private var findLocation: String? {
        // Find is the one reader left on the uncached path: it runs only
        // while find is open, where one derivation per keystroke is the
        // price already paid there.
        guard let focus = findFocusId, let location = buildTranscriptModel().location(of: focus) else { return nil }
        if let tool = location.tool { return "Turn \(location.turn), tool \(tool)" }
        return "Turn \(location.turn)"
    }

    /// Which call each tool call ran under.
    ///
    /// A tool that runs other tools is the parent of them, and the clients
    /// show that as a tree: the children hang under the call that made them.
    private var toolParents: [String: String] {
        var parents: [String: String] = [:]
        for entry in codeLoaded where entry.isTool {
            guard let id = entry.toolCallId, let parent = entry.parentToolCallId else { continue }
            parents[id] = parent
        }
        for tool in liveTools {
            guard let parent = tool.parentId else { continue }
            parents[tool.id] = parent
        }
        return parents
    }

    public var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let maximumSidebarWidth = max(
                    0,
                    min(MacSidebarWidth.range.upperBound, geometry.size.width - 486)
                )
                let visibleSidebarWidth = min(sidebarWidth, maximumSidebarWidth)

                HStack(spacing: 0) {
                    if isWorkspace && showingSidebar {
                        threadSidebar(maximumSidebarWidth: maximumSidebarWidth, visibleSidebarWidth: visibleSidebarWidth)
                        Divider()
                    }
                    chatPane
                        .frame(minWidth: 480)
                }
            }
            .navigationTitle(threadName)
            .inspector(isPresented: $showingInspector) {
                MacInspector(
                    plan: plan,
                    isLoading: phase == .loading,
                    usage: activeUsage,
                    lastTurn: latestTurnMetrics,
                    changes: threadChanges,
                    onShowChange: showTranscriptRow,
                    contextLabel: currentContextOccupancyLabel,
                    pendingApproval: pendingPermission,
                    onAnswer: { answerPermission($0) }
                )
                .inspectorColumnWidth(min: 220, ideal: 260, max: 340)
            }
            .toolbar {
                mainToolbar
            }
        }
        .onAppear {
            registerCommands()
        }
        .onChange(of: threadName) { _, name in
            guard let registration = commandRegistration else { return }
            registration.threadName = name
            // The registry is published again, because a name that is set
            // on a registration nobody reads is not a change.
            commands.register(registration)
        }
        .task(id: activeHost?.pairingKey) {
            await prepare()
        }
        // The thread list is read again when the host changes as well as when
        // the engine does.  Switching host clears the list (see the host change
        // handler below) and `prepare()` does not read it in the workspace, so a
        // key of the engine alone left the rail empty or on the old machine's
        // threads until the app was quit and reopened.
        .task(id: "\(activeHost?.pairingKey ?? "unpaired")|\(engine.sidecarId)") {
            if isWorkspace { await loadSidebarSessions() }
        }
        // The rail and the host's health are the host's truth, not this
        // window's memory of it:  a thread that started or finished
        // elsewhere, and a host that went away, are both noticed when the
        // app comes forward.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshFromHost() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let window = note.object as? NSWindow, window === commandWindow else { return }
            Task { await refreshFromHost() }
        }
        // The host is asked about its health on a timer, so a sidecar that
        // came back or went away is noticed without the owner doing
        // anything.
        .task(id: "host-health|\(activeHost?.pairingKey ?? "unpaired")") {
            guard activeHost != nil else { return }
            await watchHostHealth()
        }
        .sheet(isPresented: $showingQuickOpen) {
            quickOpenSheet
        }
        .sheet(item: $handoffMode) { mode in
            if let host = activeHost {
                ClutchThreadHandoffSheet(
                    sourceHost: host,
                    hosts: store?.hosts ?? [host],
                    sourceEngine: engine.sidecarId,
                    sourceFolder: previewSession?.cwd ?? codeCwd,
                    entries: handoffEntries,
                    mode: mode
                ) { destination, engineID, session in
                    openWindow(value: MacThreadWindowRequest(
                        hostID: destination.id,
                        engineID: engineID,
                        sessionID: session.sessionId,
                        cwd: session.cwd,
                        title: session.title
                    ))
                }
            }
        }
        .sheet(isPresented: $showingMuseSignIn) {
            if let host = activeHost {
                EngineSignInView(host: host) {
                    sendError = nil
                    sidebarError = nil
                    Task {
                        await loadCatalog()
                        await loadSidebarSessions()
                    }
                }
            }
        }
        .sheet(isPresented: $showingSessions) {
            if let host = activeHost {
                MacSessionsSheet(host: host, engine: engine.sidecarId) { _, chatId, remoteId, cwd, history, contextControls in
                    adopt(chatId: chatId, remoteId: remoteId, cwd: cwd, history: history, for: engine, contextControls: contextControls)
                }
            }
        }
        .sheet(item: $hostProject, onDismiss: {
            Task { await loadSidebarSessions() }
        }) { project in
            if let host = activeHost {
                HostProjectWorkspace(
                    host: host,
                    project: project,
                    onOpen: { engineID, session in
                        hostProject = nil
                        openHostProjectThread(engineID, session)
                    },
                    onStartNew: { engineID in
                        let projectID = project.id
                        hostProject = nil
                        startProjectThread(engineID, projectID)
                    }
                )
                .onExitCommand { hostProject = nil }
            }
        }
        .sheet(isPresented: $showingProjects) {
            if let store {
                ThreadProjectsView(hosts: store) { thread, previewCwd in
                    guard let host = thread.pairedHost(in: store.hosts) else { return }
                    let session = thread.session(usingPreviewCwd: previewCwd)
                    showingProjects = false
                    openWindow(value: MacThreadWindowRequest(
                        hostID: host.id,
                        engineID: thread.id.engineID,
                        sessionID: session.sessionId,
                        cwd: session.cwd,
                        title: session.title
                    ))
                }
                // Escape closes the Projects sheet whatever inside it holds
                // the keyboard focus.  The list takes the focus as soon as
                // the sheet opens on macOS 26, and the key is spent there
                // before the sheet's own cancel shortcut can act on it, so
                // the sheet stayed open and the reader had to reach for the
                // mouse to get rid of it.
                .onExitCommand { showingProjects = false }
            }
        }
        .sheet(isPresented: $showingFiles) {
            if let host = activeHost {
                FilesView(host: host, root: filesBrowseRoot ?? codeCwd ?? "")
                    .frame(minWidth: 480, minHeight: 420)
            }
        }
        .sheet(isPresented: $showingFolderPicker) {
            if let host = activeHost {
                FolderPickerView(host: host, root: codeCwd ?? "") { chosen in
                    useWorkingFolder(chosen.isEmpty ? nil : chosen)
                }
                .frame(minWidth: 480, minHeight: 420)
            }
        }
        .onChange(of: activeHost?.id) { _, _ in
            cancelSessionLoad()
            catalog = nil
            selectedPreset = nil
            selectedModel = nil
            selectedEffort = nil
            // A different host means a different engine catalog and a
            // different thread list; both are re-read by prepare(), and the
            // stale list goes first so the rail never shows another
            // machine's threads.
            sidebarSessions = []
            sessionId = nil
            codeChatId = nil
            codeRemoteId = nil
            codeLoaded = []
            codePending = []
            previewSession = nil
            previewTarget = nil
            setContextControls(nil)
            previewError = nil
            previewLoadingId = nil
            sidebarFolderScope = nil
            sidebarFolders = []
            sidebarLimit = MacThreadFolderScope.pageSize
            sidebarHasMore = false
            sidebarLoadMoreCapReached = false
            resetTurnState()
            Task { await prepare() }
        }
        .background {
            VStack(spacing: 0) {
                MacWindowReader { window in
                    // The window is what tells the menu bar which
                    // registration belongs to the front of the app.
                    if let window {
                        if let current = commandWindow, current === window { return }
                        commandWindow = window
                        registerCommands()
                    }
                }
                MacWindowCloseObserver {
                    Task { @MainActor in
                        runningSessionRegistry.release(owner: runningRegistryOwner)
                        if let registration = commandRegistration {
                            commands.unregister(registration)
                            commandRegistration = nil
                        }
                    }
                }
            }
            .frame(width: 1, height: 1)
            .opacity(0)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }

    private var quickOpenSheet: some View {
        let matches = AcpSessionInfo.filtered(sidebarSessions, query: quickOpenQuery)
        return VStack(alignment: .leading, spacing: ClutchSpacing.snug) {
            Text("Open a Thread")
                .font(ClutchFont.bodyStrong)
            TextField("Search Loaded Threads", text: $quickOpenQuery)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    if let session = matches.first { openFromQuickSearch(session) }
                }
            if matches.isEmpty {
                ContentUnavailableView.search(text: quickOpenQuery)
            } else {
                List(matches) { session in
                    Button {
                        openFromQuickSearch(session)
                    } label: {
                        VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                            Text(session.displayTitle)
                            if let folder = session.cwd {
                                Text(folder)
                                    .font(ClutchFont.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .clutchFocusRing()
                }
                .listStyle(.plain)
            }
            Button("Cancel", role: .cancel) { showingQuickOpen = false }
                .keyboardShortcut(.cancelAction)
        }
        .padding(ClutchSpacing.base)
        .frame(minWidth: 440, idealWidth: 520, minHeight: 340, idealHeight: 420)
    }

    private func openFromQuickSearch(_ session: AcpSessionInfo) {
        showingQuickOpen = false
        selectSidebarSession(session)
    }

    private var handoffEntries: [ClutchHandoffMessage] {
        let history = previewSession?.history ?? codeLoaded
        return history.suffix(100).enumerated().compactMap { index, entry in
            guard entry.isVisible else { return nil }
            return ClutchHandoffMessage(id: String(index), role: entry.isUser ? "You" : "Assistant", text: entry.text)
        }
    }

    private var threadChanges: [MacInspector.ThreadChange] {
        guard showingInspector, !isPreviewingThread else { return [] }
        var changes: [MacInspector.ThreadChange] = []
        var seenPaths: Set<String> = []
        for (index, entry) in codeLoaded.enumerated().reversed() where entry.isTool {
            let details = TypedToolCard.make(name: entry.text, status: entry.toolStatus, input: entry.toolInput, output: entry.toolOutput)
            guard details.kind == .fileEdit, let path = details.path, seenPaths.insert(path).inserted else { continue }
            changes.append(MacInspector.ThreadChange(
                id: Self.historyRowID(entry, at: index),
                path: path
            ))
            if changes.count >= 24 { break }
        }
        return changes
    }

    private func showTranscriptRow(_ id: String) {
        guard !isPreviewingThread else { return }
        verbosity = .verbose
        if let turn = derivedTranscript.turns.first(where: { $0.rowIDs.contains(id) }) {
            collapsedTurns.remove(turn.id)
        }
        followLatest = false
        findFocusId = id
        findNonce += 1
    }

    @ViewBuilder
    private func threadSidebar(maximumSidebarWidth: CGFloat, visibleSidebarWidth: CGFloat) -> some View {
                        ThreadSidebar(
                            sessions: sidebarSessions,
                            selectedId: previewTarget?.sessionId ?? previewSession?.remoteSessionId ?? codeRemoteId,
                            loading: sidebarLoading,
                            loadingId: previewLoadingId ?? sidebarLoadingId,
                            errorText: sidebarError,
                            projects: sidebarProjects,
                            onLoadDetails: engine == .muse ? { session in
                                guard let host = activeHost else { throw ChatClientError.badHost }
                                return try await SessionsClient(host: host).details(
                                    sessionId: session.sessionId,
                                    cwd: session.cwd
                                )
                            } : nil,
                            onSelect: selectSidebarSession,
                            onNew: { startMcodeThread() },
                            onNewWindow: openNewThreadWindow,
                            onRefresh: { Task { await loadSidebarSessions() } },
                            onRetry: {
                                if let failedSidebarSession {
                                    openSession(failedSidebarSession, fromSidebar: true)
                                } else {
                                    Task { await loadSidebarSessions() }
                                }
                            },
                            onAction: { action, session in handle(action, session) },
                            allowsLocalTitleOverride: engine != .muse,
                            showArchived: showArchived,
                            onToggleArchived: {
                                showArchived.toggle()
                                Task { await loadSidebarSessions() }
                            },
                            pinnedIds: pinnedIds,
                            onTogglePin: { session in
                                guard let host = activeHost else { return }
                                ThreadPinStore.toggle(session.sessionId, forHost: host.id)
                                pinnedIds = ThreadPinStore.pinnedIDs(forHost: host.id)
                            },
                            folderScope: sidebarFolderScope,
                            folders: sidebarFolderOptions,
                            onChooseFolderScope: { folder in
                                guard folder != sidebarFolderScope else { return }
                                sidebarFolderScope = folder
                                sidebarLimit = MacThreadFolderScope.pageSize
                                sidebarHasMore = false
                                sidebarLoadMoreCapReached = false
                                Task { await loadSidebarSessions() }
                            },
                            canLoadMore: sidebarHasMore,
                            isLoadingMore: loadingMoreSidebar,
                            onLoadMore: loadMoreSidebarSessions,
                            loadMoreCapReached: sidebarLoadMoreCapReached,
                            fixedWidth: visibleSidebarWidth,
                            onResize: { width in
                                sidebarWidth = min(width, maximumSidebarWidth)
                            },
                            onResizeEnd: { width in
                                // Persist once when the drag finishes; saving on
                                // every drag event hammered UserDefaults per frame.
                                let clampedWidth = min(width, maximumSidebarWidth)
                                sidebarWidth = clampedWidth
                                MacSidebarWidth.save(clampedWidth)
                            },
                            onOpenHostProject: { hostProject = $0 }
                        )
    }

    @ToolbarContentBuilder
    private var mainToolbar: some ToolbarContent {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showFind.toggle()
                        if !showFind { findText = ""; findFocusId = nil }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel(showFind ? "Hide Find" : "Find In Thread")
                    .help("Find In Thread (⌘F)")
                    .keyboardShortcut("f", modifiers: .command)
                    Menu {
                        Button("Copy Transcript") { copyTranscript() }
                        Button("Save Transcript…") { saveTranscript() }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Export Transcript")
                    .help("Export Transcript")
                    Button {
                        sendToPhone()
                    } label: {
                        Image(systemName: "iphone")
                    }
                    .accessibilityLabel("Send To Phone")
                    .help("Send this thread to the phone")
                    if isWorkspace {
                        if store != nil {
                            Button {
                                showingProjects = true
                            } label: {
                                Label("Projects", systemImage: "folder.badge.plus")
                                    .labelStyle(.iconOnly)
                            }
                            .help("Projects")
                            .accessibilityIdentifier("clutch-projects")
                        }
                        Button {
                            quickOpenQuery = ""
                            showingQuickOpen = true
                        } label: {
                            Image(systemName: "text.magnifyingglass")
                        }
                        .accessibilityLabel("Quick Open Thread")
                        .help("Quick Open Thread (⌘K)")
                        .keyboardShortcut("k", modifiers: .command)
                        Menu {
                            Button("Continue With…") { handoffMode = .handoff }
                            Button("Fork As New Thread…") { handoffMode = .fork }
                        } label: {
                            Image(systemName: "arrow.triangle.branch")
                        }
                        .accessibilityLabel("Conversation Actions")
                        .disabled(sending || activeHost == nil || handoffEntries.isEmpty)
                        Button {
                            filesBrowseRoot = nil
                            showingFiles = true
                        } label: {
                            Image(systemName: "folder")
                        }
                        .accessibilityLabel("Browse Files")
                        .help("Browse the files in the working folder")
                        .keyboardShortcut("f", modifiers: [.command, .option])
                        Button {
                            let showing = !showingSidebar
                            withAnimation(reduceMotion ? nil : .snappy) { showingSidebar = showing }
                            // The rail comes back as it was left.
                            MacWindowPreferences.saveRailVisible(showing)
                        } label: {
                            Image(systemName: "sidebar.leading")
                        }
                        .accessibilityLabel(showingSidebar ? "Hide Threads" : "Show Threads")
                        .help(showingSidebar ? "Hide threads" : "Show threads")
                    }
                    Button {
                        showingInspector.toggle()
                    } label: {
                        Image(systemName: "sidebar.trailing")
                    }
                    .accessibilityLabel(showingInspector ? "Hide Inspector" : "Show Inspector")
                    .help(showingInspector ? "Hide inspector" : "Show inspector")
                }
    }

    private var chatPane: some View {
        VStack(spacing: 0) {
            // Browsing another host or tool must not require starting a thread.
            modelStrip
            if let banner = handoffBanner {
                ClutchErrorBanner(state: banner)
                    .padding(.horizontal, ClutchSpacing.base)
                    .padding(.top, ClutchSpacing.tight)
            }
            if isWorkspace && !isPreviewingThread {
                cwdBar
            }
            if showFind && !isPreviewingThread {
                findBar
            }
            Divider()
            // The turn that is running is part of the transcript.  It used
            // to stream into a pane that appeared mid-turn and then jumped
            // into the transcript when the turn ended, so the reader had to
            // follow the answer across the window to read it.
            if !plan.isEmpty && !isPreviewingThread {
                PlanPanel(entries: plan)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
            }
            threadSurface
            if let request = pendingPermission, !isPreviewingThread {
                PermissionCard(
                    request: request,
                    staleAnswers: permissionStaleAnswers
                ) { answer in
                    answerPermission(answer)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            if !queuedMessages.isEmpty && !isPreviewingThread {
                queuedMessagesPanel
            }
            if let previewSession {
                previewActionBar(for: previewSession)
            }
            if canManuallyCompactContext {
                HStack(spacing: 8) {
                    if let occupancy = activeContextControls?.occupancyPercent {
                        Text("Context \(occupancy, specifier: "%.0f")%")
                            .font(ClutchFont.monoMicro)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Compact Context", systemImage: "arrow.down.right.and.arrow.up.left") {
                        compactContext()
                    }
                    .buttonStyle(.bordered)
                    .help("Ask Muse to compact this thread's context")
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
            }
            if let host = activeHost, !isPreviewingThread {
                ClutchExecutionSummary(
                    host: host.name,
                    engine: engineName(engine),
                    model: runningModel ?? displayModel,
                    status: sending ? "Running" : (nextModel == nil ? nil : "Requested For Next Turn")
                )
                .padding(.horizontal, ClutchSpacing.base)
                .padding(.top, ClutchSpacing.tight)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            MacChatInputBar(
                draft: $draft,
                sending: sending,
                onSend: { send(draft) },
                onStop: { stop() },
                onQueue: { queueDraft() },
                onSteer: { steerDraft() },
                canSteer: steeringSupported,
                isSteering: steering,
                dictationState: dictationState,
                onMic: {
                    if !dictation.isRecording { draftBase = draft }
                    dictation.toggle()
                },
                attachments: attachments,
                onAttach: { attachFiles() },
                onRemoveAttachment: { attachment in
                    attachments.removeAll { $0.id == attachment.id }
                },
                onPaste: { pasteClipboard() },
                onProviders: { handlePasteProviders($0) }
            )
            .disabled(previewSession != nil || previewLoadingId != nil || previewError != nil)
        }
        .onChange(of: dictation.transcript) { _, text in
            guard dictation.isRecording || !text.isEmpty else { return }
            draft = draftBase + (draftBase.isEmpty || text.isEmpty ? "" : " ") + text
        }
    }

    private var isPreviewingThread: Bool {
        previewSession != nil || previewLoadingId != nil || previewError != nil
    }

    private var queuedMessagesPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Queued Messages (\(queuedMessages.count))")
                    .font(ClutchFont.microStrong)
                Spacer()
                if !sending {
                    Button("Send Next") {
                        queuePaused = false
                        sendNextQueuedMessage()
                    }
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(queuedMessages) { message in
                        HStack(spacing: 8) {
                            Text(message.text)
                                .font(ClutchFont.micro)
                                .lineLimit(1)
                            Spacer()
                            Button {
                                queuedMessages.removeAll { $0.id == message.id }
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.plain)
                            .clutchFocusRing()
                            .accessibilityLabel("Remove Queued Message")
                        }
                    }
                }
            }
            .frame(height: CGFloat(min(queuedMessages.count, 4)) * 22)
        }
        .padding(10)
        .background(Color.clutchSecondaryBackground)
    }

    // MARK: - Find In Thread

    private var findMatches: [Row] {
        let needle = findText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        return rows.filter { $0.text.lowercased().contains(needle) }
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Find In Thread", text: $findText)
                .textFieldStyle(.plain)
                .onSubmit { stepFind(forward: true) }
            Text(findText.isEmpty ? "" : "\(findMatches.count) match\(findMatches.count == 1 ? "" : "es")")
                .font(ClutchFont.micro)
                .foregroundStyle(.secondary)
            if let findLocation {
                Text(findLocation)
                    .font(ClutchFont.micro)
                    .foregroundStyle(.secondary)
            }
            Button {
                stepFind(forward: false)
            } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .disabled(findMatches.isEmpty)
            .accessibilityLabel("Previous Match")
            Button {
                stepFind(forward: true)
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .disabled(findMatches.isEmpty)
            .accessibilityLabel("Next Match")
            Button {
                showFind = false
                findText = ""
                findFocusId = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .accessibilityLabel("Close Find")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.clutchSecondaryBackground.opacity(0.6))
    }

    private func stepFind(forward: Bool) {
        let matches = findMatches
        guard !matches.isEmpty else { return }
        let current = matches.firstIndex(where: { $0.id == findFocusId })
        let next: Int
        if let current {
            next = (current + (forward ? 1 : -1) + matches.count) % matches.count
        } else {
            next = forward ? 0 : matches.count - 1
        }
        findFocusId = matches[next].id
        findNonce += 1
    }

    // MARK: - Working Directory

    /// Where a new MiniMax Code thread will start, and the folder the open
    /// thread lives in.  MiniMax Code refuses to resume a thread from a
    /// different folder than the one it was created in, so this is shown
    /// always — not buried — and changing it applies to the next new thread.
    ///
    /// The folder always names the sidecar's machine: browsing runs through
    /// the sidecar's own tree, and this Mac's open panel is only offered
    /// when the sidecar runs here.
    private var cwdBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(ClutchFont.micro)
                .foregroundStyle(.secondary)
            Text(displayCwd)
                .font(ClutchFont.monoMicro)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .help(displayCwd)
            Spacer(minLength: 0)
            // The files of the working folder, the way the web canvas shows
            // them beside the thread rail.
            Button {
                filesBrowseRoot = nil
                showingFiles = true
            } label: {
                Label("Files", systemImage: "folder.badge.plus")
                    .font(ClutchFont.micro)
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .foregroundStyle(.tint)
            .help("Browse the files in the working folder")
            Menu {
                Button {
                    useWorkingFolder(nil)
                } label: {
                    Label("Default (Home Directory)", systemImage: codeCwd == nil ? "checkmark" : "house")
                }
                ForEach(macRecentFolders, id: \.self) { folder in
                    Button {
                        useWorkingFolder(folder)
                    } label: {
                        Label(folder, systemImage: codeCwd == folder ? "checkmark" : "folder")
                    }
                }
                Button {
                    showingFolderPicker = true
                } label: {
                    Label("Browse…", systemImage: "folder.badge.plus")
                }
                if activeHost?.isLocal == true {
                    Button {
                        chooseLocalCwd()
                    } label: {
                        Label("This Mac…", systemImage: "laptopcomputer")
                    }
                }
                Button {
                    cwdDraft = codeCwd ?? ""
                    showingCwdEditor = true
                } label: {
                    Label("Enter Path…", systemImage: "pencil")
                }
            } label: {
                Text("Working Folder")
                    .font(ClutchFont.micro)
                    .foregroundStyle(.tint)
            }
            .help("Choose the working folder for the next new thread")
            .popover(isPresented: $showingCwdEditor) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Working Directory")
                        .font(ClutchFont.captionStrong)
                    TextField("Absolute Path", text: $cwdDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(ClutchFont.mono)
                        .frame(width: 340)
                    Text(Copy.gap(
                        "Applies to the next new thread.",
                        "An open thread keeps the folder it was created in."
                    ))
                        .font(ClutchFont.micro)
                        .foregroundStyle(.secondary)
                        .frame(width: 340, alignment: .leading)
                    HStack {
                        Spacer()
                        Button("Cancel") { showingCwdEditor = false }
                        Button("Use Folder") {
                            let trimmed = cwdDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            useWorkingFolder(trimmed.isEmpty ? nil : trimmed)
                            showingCwdEditor = false
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!cwdDraftIsValid)
                    }
                }
                .padding(12)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.clutchSecondaryBackground.opacity(0.6))
    }

    /// Names the folder the next new thread works in, recording it for the
    /// next choice.  Nil is the sidecar's own home-directory default.
    private func useWorkingFolder(_ folder: String?) {
        codeCwd = folder
        if let folder, let host = activeHost {
            RecentFolderStore.add(folder, forHost: host.id)
        }
    }

    /// The folders this host has recently started threads in, newest first.
    private var macRecentFolders: [String] {
        guard let host = activeHost else { return [] }
        return RecentFolderStore.recent(forHost: host.id)
    }

    /// True when the typed working directory is usable: empty means the
    /// sidecar's default, and anything else must be absolute, because a
    /// relative path would resolve against an unknown folder.
    private var cwdDraftIsValid: Bool {
        let trimmed = cwdDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("/")
    }

    /// The folder a thread really works in, or nil for the sidecar's
    /// default. Display copy may name that default; a path consumer
    /// (an export) must never receive the display text as a path.
    private var realCwd: String? {
        if let cwd = codeCwd, !cwd.isEmpty { return cwd }
        if let selected = sidebarSessions.first(where: { $0.sessionId == codeRemoteId })?.cwd, !selected.isEmpty { return selected }
        return nil
    }

    private var displayCwd: String {
        realCwd ?? "Default (Home Directory)"
    }

    /// Chooses a folder with this Mac's open panel.  Only offered when the
    /// sidecar runs here: on a remote host a local path would name a folder
    /// the sidecar cannot see.
    private func chooseLocalCwd() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if let cwd = codeCwd, !cwd.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: cwd)
        } else {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
        if panel.runModal() == .OK, let url = panel.url {
            useWorkingFolder(url.path)
        }
    }

    /// Attach files to the next turn, the way the web canvas attaches a
    /// file.  Images travel with the prompt as attachments, because the
    /// server has no access to this Mac's filesystem; text files inline
    /// into the draft instead.  Any file is pickable — what Clutch cannot
    /// use is refused out loud rather than greyed out.
    private func attachFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Attach"
        guard panel.runModal() == .OK else { return }
        let outcome = AttachmentPaste.outcomeForFileURLs(panel.urls)
        Task { @MainActor in applyOutcome(outcome) }
    }

    /// Take providers from a paste command or a drop: Finder copies keep
    /// their names, image data becomes attachments, text files inline.
    private func handlePasteProviders(_ providers: [NSItemProvider]) {
        Task { @MainActor in
            applyOutcome(await AttachmentPaste.outcomeForProviders(providers))
        }
    }

    /// Paste whatever the clipboard holds: screenshots and copied pictures
    /// attach as images, copied files attach or inline by type.
    private func pasteClipboard() {
        Task { @MainActor in
            applyOutcome(await AttachmentPaste.pasteFromClipboard())
        }
    }

    /// Fold a paste, drop, or pick into the composer: images join the next
    /// turn, text files splice into the draft, failures say so out loud.
    @MainActor
    private func applyOutcome(_ outcome: PasteOutcome) {
        if !outcome.images.isEmpty {
            attachments.append(contentsOf: outcome.images)
        }
        for insert in outcome.textInserts {
            if draft.isEmpty {
                draft = insert
            } else {
                draft += "\n\n" + insert
            }
        }
        if !outcome.errors.isEmpty {
            sendError = outcome.errors.joined(separator: " ")
        } else if !outcome.images.isEmpty || !outcome.textInserts.isEmpty {
            sendError = nil
        }
    }

    // MARK: - Header

    private var modelStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(offeredEngines) { candidate in
                        Button {
                            selectEngine(candidate)
                        } label: {
                            if candidate == engine {
                                Label(engineName(candidate), systemImage: "checkmark")
                            } else {
                                Text(engineName(candidate))
                            }
                        }
                        .keyboardShortcut(engineShortcut(for: candidate), modifiers: [.command, .option])
                    }
                } label: {
                    pickerLabel(entryLabel: engineName(engine), symbol: "cpu")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Engine: \(engineName(engine))")
                .accessibilityIdentifier("clutch-workspace-tool")
                .help("Choose coding tool (⌘⌥1–4)")

                Spacer(minLength: 8)

                if engine == .muse {
                    Button("Muse Account") { showingMuseSignIn = true }
                        .buttonStyle(.borderless)
                        .help("Open Muse sign-in and account recovery")
                }

                if isWorkspace {
                    Button {
                        Task { await loadSidebarSessions() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(ClutchFont.microStrong)
                    }
                    .buttonStyle(.plain)
                    .clutchFocusRing()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Refresh Threads")
                    .help("Refresh Threads")
                }

                Menu {
                    ForEach(MacTranscriptModel.Verbosity.allCases) { mode in
                        Button {
                            verbosity = mode
                            MacTranscriptVerbosity.save(mode)
                        } label: {
                            if mode == verbosity {
                                Label(mode.title, systemImage: "checkmark")
                            } else {
                                Text(mode.title)
                            }
                        }
                    }
                } label: {
                    pickerLabel(entryLabel: verbosity.title, symbol: "text.alignleft")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Transcript detail: \(verbosity.title)")
                .help(verbosity.detail)

                if let host = activeHost, let store {
                    HostSwitcher(host: host, store: store, compact: true, status: hostWatch.health(of: host.id).pickerStatus, onSelect: { picked in
                        // Switching host in place drops the open thread and its
                        // turn.  While a turn runs or messages are queued the
                        // other host opens in a new window, and this one keeps
                        // running.
                        if picked.id != host.id, sending || !queuedMessages.isEmpty {
                            openWindow(value: MacThreadWindowRequest(hostID: picked.id, engineID: engine.sidecarId))
                        } else {
                            store.activate(picked)
                        }
                    })
                        .accessibilityIdentifier("clutch-workspace-host")
                        .menuStyle(.borderlessButton)
                        .frame(maxWidth: 220, alignment: .trailing)
                        .help(sending || !queuedMessages.isEmpty
                              ? "A turn is running here, so another host opens in a new window."
                              : statusHelp(for: host))
                }
            }

            if !isPreviewingThread && (!engineModels.isEmpty || !engineEfforts.isEmpty) {
                HStack(spacing: 8) {
                    Picker("Role Preset", selection: $selectedPreset) {
                        Text("No Preset").tag(nil as ThreadRolePreset?)
                        ForEach(ThreadRolePreset.allCases) { preset in
                            Text(preset.label).tag(Optional(preset))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .accessibilityLabel("Role Preset")
                    .accessibilityIdentifier("clutch-role-preset")
                    .help("Choose how to request a model and effort for the next turn.")

                    if !engineModels.isEmpty {
                        Menu {
                            Button {
                                setNextModel(nil)
                            } label: {
                                if nextModel == nil {
                                    Label("Default Model", systemImage: "checkmark")
                                } else {
                                    Text("Default Model")
                                }
                            }
                            Divider()
                            ForEach(visibleEngineModels) { entry in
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
                            if visibleEngineModels.isEmpty {
                                Text("No Models Visible")
                            }
                            Divider()
                            Button("Choose Models…") {
                                showingModelVisibility = true
                            }
                        } label: {
                            pickerLabel(entryLabel: displayModel, symbol: "cpu")
                        }
                        .accessibilityLabel("Next Turn Model, \(displayModel)")
                        .menuIndicator(.hidden)
                        .help("Model changes apply to the next turn. The active turn keeps its request.")
                    }

                    if !engineEfforts.isEmpty {
                        Menu {
                            Button(selectedPreset?.remembersOverrides == true ? "Use Preset Effort" : "Use Default Effort") {
                                setNextEffort(nil)
                            }
                            ForEach(engineEfforts, id: \.self) { level in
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
                            pickerLabel(entryLabel: (nextEffort ?? "Default Effort").capitalized, symbol: "gauge.with.dots.needle.50percent")
                        }
                        .accessibilityLabel("Reasoning Effort: \(nextEffort?.capitalized ?? "Default")")
                        .menuIndicator(.hidden)
                    }

                    Spacer(minLength: 0)
                }
                if let resolution = presetResolution {
                    Text(resolution.explanation)
                        .font(ClutchFont.caption)
                        .foregroundStyle(resolution.canSend ? Color.secondary : ClutchColor.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("clutch-role-resolution")
                }
            }

            if !isPreviewingThread && ThreadMetricPresentation.showsUsageStrip(engineID: engine.rawValue) {
                HStack(spacing: 8) {
                    if engine == .mcode && !mcodeAvailable {
                        Label("MiniMax Code Not Found On Host", systemImage: "exclamationmark.triangle")
                            .font(ClutchFont.micro)
                            .foregroundStyle(.orange)
                            .help("MiniMax Code is not installed or signed in on this host.")
                    }
                    usageStrip
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.clutchBackground)
        .sheet(isPresented: $showingModelVisibility) {
            modelVisibilitySheet
        }
    }

    private var modelVisibilitySheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Choose Models")
                        .font(.headline)
                    Text("Choose which models appear in the \(engine.label) picker.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Restore Defaults") {
                    modelVisibilityPreferencesJSON = ModelVisibilityPreferences.restoringDefaultsJSON(
                        engineID: engine.sidecarId,
                        hostKey: modelVisibilityHostKey,
                        preferencesJSON: modelVisibilityPreferencesJSON
                    ) ?? ""
                }
            }

            List {
                ForEach(engineModels) { model in
                    Toggle(isOn: modelVisibilityBinding(for: model)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.displayLabel)
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)
                            if model.id != model.displayLabel {
                                Text(model.id)
                                    .font(ClutchFont.monoMicro)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                    .padding(.vertical, 3)
                }
            }
            .listStyle(.plain)

            HStack {
                Spacer()
                Button("Done") { showingModelVisibility = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 440, minHeight: 380)
    }

    private func modelVisibilityBinding(for model: EngineModel) -> Binding<Bool> {
        Binding(
            get: { visibleEngineModels.contains(where: { $0.id == model.id }) },
            set: { isVisible in
                modelVisibilityPreferencesJSON = ModelVisibilityPreferences.settingVisible(
                    isVisible,
                    modelID: model.id,
                    all: engineModels,
                    engineID: engine.sidecarId,
                    hostKey: modelVisibilityHostKey,
                    preferencesJSON: modelVisibilityPreferencesJSON
                )
            }
        )
    }

    private func engineShortcut(for engine: ChatEngine) -> KeyEquivalent {
        switch engine {
        case .deepseek: return "1"
        case .minimax: return "2"
        case .mcode: return "3"
        case .muse: return "4"
        case .zcode: return "5"
        }
    }

    // MARK: - Usage

    /// Live engine facts for the open thread.
    ///
    /// Every value here came from the engine's own accounting record.  When the
    /// engine has not reported one —  a fresh thread, or a bridge that sends no
    /// usage — the strip says so instead of showing a placeholder percentage
    /// derived from a character count.
    @ViewBuilder
    private var usageStrip: some View {
        let rateLabel = ThreadMetricPresentation.usageStripRateLabel(
            engineID: engine.rawValue,
            usage: activeUsage
        )
        let occupancy = currentContextOccupancyLabel
        HStack(spacing: 8) {
            if let rateLabel {
                metric(icon: "speedometer", value: rateLabel)
            }
            if let occupancy {
                metric(icon: "chart.pie.fill", value: occupancy)
            }
            if rateLabel == nil && occupancy == nil {
                Text("Context and response rate not reported yet")
                    .font(ClutchFont.micro)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var currentContextOccupancyLabel: String? {
        if let usage = activeUsage,
           (usage.contextUsedTokens != nil || usage.totalTokens > 0),
           let occupancy = usage.occupancyLabel {
            return occupancy
        }
        guard let controls = activeContextControls,
              let percent = controls.occupancyPercent,
              let used = controls.contextUsedTokens,
              let window = controls.contextWindow else { return nil }
        return String(
            format: "%.0f%% · %@ / %@",
            percent,
            AcpSessionUsage.compact(used),
            AcpSessionUsage.compact(window)
        )
    }

    private func metric(icon: String, value: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(ClutchFont.micro)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(ClutchFont.monoMicro)
                .foregroundStyle(.secondary)
        }
        .help(value)
    }

    private func pickerLabel(entryLabel: String, symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(ClutchFont.micro)
            Text(entryLabel)
                .font(ClutchFont.captionStrong)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 280, alignment: .leading)
            Image(systemName: "chevron.down")
                .font(ClutchFont.sectionLabel)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.clutchSecondaryBackground)
        .clipShape(RoundedRectangle(cornerRadius: ClutchRadius.control))
    }

    private func selectEngine(_ next: ChatEngine) {
        guard next != engine else { return }
        guard queuedMessages.isEmpty else {
            sidebarError = "Send or remove queued messages before changing engines."
            return
        }
        guard !sending else {
            sidebarError = "Finish or stop the current turn before changing engines."
            return
        }
        cancelSessionLoad()
        engine = next
        selectedPreset = nil
        previewSession = nil
        previewTarget = nil
        setContextControls(nil)
        previewError = nil
        previewLoadingId = nil
        sidebarFolderScope = nil
        sidebarFolders = []
        sidebarLimit = MacThreadFolderScope.pageSize
        sidebarHasMore = false
        sidebarLoadMoreCapReached = false
        // Each surface keeps its own engine: the workspace's choice is what
        // a relaunch returns to, and the agent chat's choice never
        // overwrites it.
        if isWorkspace {
            MacEngineStore.save(next)
        } else {
            MacAgentEngineStore.save(next)
        }
        // The choice is kept per host as well, so the next server does not
        // inherit this one's engine.
        if let host = activeHost {
            EngineChoicePreferences.remember(
                next.sidecarId,
                for: host,
                scope: isWorkspace ? EngineChoicePreferences.threadsScope : EngineChoicePreferences.agentScope
            )
        }
        resetTurnState()
        sessionId = nil
        if isWorkspace {
            // The saved thread belongs to the previous engine: restoring it
            // would adopt its engine back over the choice just made, so it
            // is dropped and prepare() starts the new engine empty.  Moving
            // between engines cannot — one slot holds one thread.  Clearing
            // it is what the sidebar's New Thread button is for
            // (startMcodeThread).
            if let host = activeHost,
               let saved = MacMcodeStore.load(for: host),
               saved.engineId != next.sidecarId {
                MacMcodeStore.clear(for: host)
            }
            codeChatId = nil
            codeRemoteId = nil
            codeCwd = nil
            codeLoaded = []
            codePending = []
            Task { await prepare(preferredEngine: next) }
            return
        }
        // The agent engines keep their own model names; a model chosen for
        // another engine does not carry over.
        selectedModel = nil
        selectedEffort = nil
        restoreAgentModelChoice()
        let generation = turnGeneration
        let hostID = activeHost?.id
        Task {
            await loadCatalog(expectedGeneration: generation, for: next)
            guard turnGeneration == generation, engine == next, activeHost?.id == hostID else { return }
            await prepare(preferredEngine: next)
        }
    }

    private func statusHelp(for host: ClutchHost) -> String {
        switch hostWatch.health(of: host.id) {
        case .reachable: return "\(host.name): sidecar reachable"
        case .needsPairing: return "Pair \(host.name) again using a fresh pairing code."
        case .notServing: return "\(host.name): sidecar answered but is not serving this device — check that the chat bridge is running there"
        case .unreachable: return "\(host.name): sidecar unreachable — check Tailscale and that the chat bridge is running there"
        case .unknown: return host.name
        }
    }

    /// Asks the host whether its chat bridge is still there.
    ///
    /// The surface keeps its latest native health answer for the header.
    private func checkSidecar() async -> MacHostWatch? {
        guard let host = activeHost else { return nil }
        var probe = MacHostProbe.silent
        var available = mcodeAvailable
        do {
            let health = try await SessionsClient(host: host).health()
            guard activeHost?.id == host.id else { return nil }
            probe = health.ok ? .serving : .notServing
            available = health.mcodeAvailable
        } catch ChatClientError.http(401) {
            guard activeHost?.id == host.id else { return nil }
            probe = .needsPairing
        } catch ChatClientError.http(403) {
            guard activeHost?.id == host.id else { return nil }
            probe = .notServing
        } catch ChatClientError.missingToken {
            guard activeHost?.id == host.id else { return nil }
            probe = .needsPairing
        } catch {
            guard activeHost?.id == host.id else { return nil }
            probe = .silent
        }
        let watch = hostWatch.recording(MacHostHealth(probe: probe), for: host.id, at: Date())
        hostWatch = watch
        mcodeAvailable = available
        return watch
    }

    /// Reads the host again, because the window's copy of it goes stale.
    ///
    /// The app comes forward often enough that the reads are gated:  two
    /// reads inside the gate's window are one read, because the host has
    /// not had time to change in between.
    private func refreshFromHost() async {
        let now = Date()
        guard hostWatch.mayRefresh(at: now) else { return }
        hostWatch = hostWatch.recordingRefresh(at: now)
        _ = await checkSidecar()
        await loadSidebarSessions()
    }

    /// Asks the host about its health until the window closes.
    ///
    /// A host that answered is asked every half minute;  one that did not is
    /// asked again in five seconds, because a sidecar that is restarting
    /// answers in seconds rather than minutes.
    private func watchHostHealth() async {
        while !Task.isCancelled {
            guard let watch = await checkSidecar() else { return }
            let delay = watch.nextProbeDelay(from: Date())
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
        }
    }

    // MARK: - Thread

    @ViewBuilder
    private var threadSurface: some View {
        if activeHost == nil {
            Spacer()
            MacChatSetupCard(
                symbol: "laptopcomputer.and.arrow.down",
                title: "No Host Paired",
                message: "Pair with the local sidecar from the Hosts tab to start chatting."
            )
            Spacer()
        } else {
            if let previewSession {
                previewSurface(previewSession)
            } else if let previewLoadingId {
                VStack(spacing: 10) {
                    ProgressView("Loading Thread Preview…")
                    Text(previewLoadingId)
                        .font(ClutchFont.monoMicro)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Return To Current Thread") {
                        returnFromPreview()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let previewError {
                MacChatSetupCard(
                    symbol: "eye.slash",
                    title: "Preview Unavailable",
                    message: previewError
                )
                if let previewTarget {
                    Button("Resume Thread") { resumePreviewTarget(previewTarget) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canResumePreviewTarget(previewTarget))
                        .help(previewResumeHelp(for: previewTarget))
                }
                Button("Return To Current Thread") {
                    returnFromPreview()
                }
                Spacer()
            } else {
                switch phase {
            case .loading:
                // The thread holds the shape of the messages that are
                // coming while it loads, so the transcript does not jump
                // when they arrive.
                ClutchSkeletonTranscript(label: "Loading Thread")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            case .failed(let message):
                Spacer()
                MacChatSetupCard(
                    symbol: "bubble.left.and.exclamationmark",
                    title: "Chat Unavailable",
                    message: message
                )
                Spacer()
            case .ready:
                if rows.isEmpty {
                    Spacer()
                    if isWorkspace {
                        MacChatSetupCard(
                            symbol: "terminal",
                            title: engineName(engine),
                            message: "Resume an existing thread or type below to start one in this Mac's workspace."
                        )
                        Button("Resume Thread…") { showingSessions = true }
                            .padding(.top, 4)
                    } else {
                        MacChatSetupCard(
                            symbol: "bubble.left.and.bubble.right",
                            title: "Start the Thread",
                            message: "Send the first prompt below — the turn streams back live."
                        )
                    }
                    Spacer()
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                ForEach(ledger) { item in
                                    switch item {
                                    case .header(let turn):
                                        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
                                            MacTurnHeader(
                                                turn: turn,
                                                isCollapsed: collapsedTurns.contains(turn.id),
                                                onToggle: { toggleTurn(turn.id) }
                                            )
                                            if !collapsedTurns.contains(turn.id),
                                               let firstRowID = turn.rowIDs.first,
                                               let metrics = turnMetrics[firstRowID] {
                                                ClutchTurnMetricsDisclosure(metrics: metrics)
                                            }
                                        }
                                    case .row(let row):
                                        MacChatRow(row: row, isMatch: showFind && !findText.isEmpty && row.text.lowercased().contains(findText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()))
                                            .id(row.id)
                                    }
                                }
                            }
                            .padding(.horizontal, ClutchSpacing.cozy)
                            .padding(.vertical, ClutchSpacing.snug)
                            .frame(maxWidth: ClutchMetric.readableWidth)
                            .frame(maxWidth: .infinity)
                            Color.clear.frame(height: 1).id("transcript-end")
                        }
                        .modifier(MacTranscriptScrollObserver(
                            scrolling: $scrollingTranscript,
                            nearEnd: $nearTranscriptEnd,
                            followLatest: $followLatest
                        ))
                        .overlay(alignment: .bottomTrailing) {
                            if !followLatest {
                                Button("Jump To Latest", systemImage: "arrow.down") {
                                    followLatest = true
                                    proxy.scrollTo("transcript-end", anchor: .bottom)
                                }
                                .buttonStyle(.borderedProminent)
                                .padding(ClutchSpacing.cozy)
                                .accessibilityIdentifier("clutch-transcript-jump-latest")
                            }
                        }
                        .contextMenu {
                            Toggle("Follow Latest Activity", isOn: $followLatest)
                        }
                        .onChange(of: rows.count) {
                            if followLatest { proxy.scrollTo("transcript-end", anchor: .bottom) }
                        }
                        .onChange(of: liveTools) {
                            if followLatest && !scrollingTranscript { proxy.scrollTo("transcript-end", anchor: .bottom) }
                        }
                        .onChange(of: streamingText.utf8.count / 120) {
                            if followLatest && !scrollingTranscript { proxy.scrollTo("transcript-end", anchor: .bottom) }
                        }
                        .onChange(of: codeLoaded) {
                            if followLatest { proxy.scrollTo("transcript-end", anchor: .bottom) }
                        }
                        .onChange(of: findNonce) {
                            if let focus = findFocusId {
                                followLatest = false
                                proxy.scrollTo(focus, anchor: .center)
                            }
                        }
                        .onAppear {
                            if let last = rows.last { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                        .refreshable {
                            await refreshThread()
                        }
                    }
                }
                }
            }
        }
    }

    private func previewSurface(_ preview: SessionsClient.PreviewSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "eye")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(preview.title ?? "Untitled Session")
                        .font(ClutchFont.callout.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        if let cwd = preview.cwd, !cwd.isEmpty {
                            Label(cwd, systemImage: "folder")
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if let model = preview.model, !model.isEmpty {
                            Text(model).lineLimit(1).truncationMode(.middle)
                        }
                        if preview.running {
                            Label("Running In Clutch", systemImage: "circle.fill")
                                .foregroundStyle(.orange)
                                .help("This Clutch sidecar reports an active turn; other processes may not be visible.")
                        }
                    }
                    .font(ClutchFont.micro)
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            if preview.truncated {
                Label("Showing The Most Recent Messages", systemImage: "info.circle")
                    .font(ClutchFont.micro)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(Array(preview.history.enumerated()), id: \.offset) { index, entry in
                        if entry.isVisible || entry.isTool {
                            MacChatRow(row: Row(
                                id: "preview-\(index)",
                                kind: entry.isTool ? .tool : .message,
                                text: entry.text,
                                date: entry.recordedDate,
                                fromAgent: !entry.isUser,
                                isCard: false,
                                toolStatus: entry.isTool ? (entry.toolStatus ?? "completed") : nil,
                                toolInput: entry.toolInput,
                                toolOutput: entry.toolOutput
                            ), previewTimestamp: entry.previewTimestamp)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
    }

    /// The bar at the bottom of a previewed thread.
    ///
    /// The buttons have to stay reachable in a narrow window.  A row that
    /// does not fit is not squeezed by the layout:  it is clipped by the
    /// window, and a clipped button cannot be clicked at all, so the thread
    /// cannot be resumed and the surface is broken rather than ugly.  The
    /// row is therefore the first choice and a stacked layout is what the
    /// bar falls back to.
    private func previewActionBar(for preview: SessionsClient.PreviewSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if preview.running, let liveId = preview.liveSessionId {
                liveSteerRow(for: preview, liveSessionId: liveId)
            }
            ViewThatFits(in: .horizontal) {
                previewActionRow(for: preview, stacked: false)
                previewActionRow(for: preview, stacked: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.clutchSecondaryBackground.opacity(0.7))
    }

    /// Steering for a thread whose turn another window or client is running.
    ///
    /// Resume stays off while that turn runs, so two windows never drive one
    /// turn.  The running turn can still be steered, which is what the
    /// sidecar already offers its own window.
    @ViewBuilder
    private func liveSteerRow(
        for preview: SessionsClient.PreviewSession,
        liveSessionId: String
    ) -> some View {
        HStack(spacing: 8) {
            TextField("Steer the running turn", text: $previewSteerText)
                .textFieldStyle(.roundedBorder)
                .onSubmit { sendPreviewSteer(preview, liveSessionId: liveSessionId) }
            Button("Steer") { sendPreviewSteer(preview, liveSessionId: liveSessionId) }
                .buttonStyle(.borderedProminent)
                .disabled(previewSteerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || previewSteering)
            Button("Refresh") {
                if let target = previewTarget { Task { await loadPreview(target) } }
            }
            .buttonStyle(.bordered)
            .disabled(previewSteering)
        }
        if let note = previewSteerNote {
            Text(note)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func sendPreviewSteer(_ preview: SessionsClient.PreviewSession, liveSessionId: String) {
        let text = previewSteerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !previewSteering, let host = activeHost else { return }
        previewSteering = true
        previewSteerNote = nil
        Task {
            defer { previewSteering = false }
            do {
                try await ChatSessionClient.steer(host: host, sessionId: liveSessionId, text: text)
                guard activeHost?.id == host.id,
                      previewSession?.remoteSessionId == preview.remoteSessionId else { return }
                previewSteerText = ""
                previewSteerNote = "Sent to the running turn."
            } catch {
                guard activeHost?.id == host.id,
                      previewSession?.remoteSessionId == preview.remoteSessionId else { return }
                previewSteerNote = (error as? ChatClientError)?.localizedDescription ?? error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func previewActionRow(
        for preview: SessionsClient.PreviewSession,
        stacked: Bool
    ) -> some View {
        if stacked {
            VStack(alignment: .leading, spacing: 8) {
                previewHint
                previewButtons(for: preview)
            }
        } else {
            HStack(spacing: 8) {
                previewHint
                previewButtons(for: preview)
            }
        }
    }

    /// What the bar says while the thread is only being previewed.
    private var previewHint: some View {
        HStack(spacing: 8) {
            Label("Preview Only", systemImage: "eye")
                .font(ClutchFont.micro.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Resume to send messages in this thread.")
                .font(ClutchFont.micro)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
    }

    /// What the bar can be done with.
    private func previewButtons(for preview: SessionsClient.PreviewSession) -> some View {
        HStack(spacing: 8) {
            Button(codeRemoteId == nil ? "New Thread" : "Current Thread") {
                returnFromPreview()
            }
            .buttonStyle(.bordered)
            Button("Open In New Window") {
                openPreviewInNewWindow(preview)
            }
            .buttonStyle(.bordered)
            Button("Resume") { resumePreview(preview) }
                .buttonStyle(.borderedProminent)
                .disabled(!queuedMessages.isEmpty || preview.running || isSessionRunning(preview.remoteSessionId))
                .help(
                    !queuedMessages.isEmpty
                        ? "Send or remove queued messages before resuming another thread"
                        : preview.running || isSessionRunning(preview.remoteSessionId)
                            ? "This thread is already running in another window"
                            : "Resume this thread"
                )
        }
    }

    // MARK: - Flow

    /// Open a project thread on its own tool.
    private func openHostProjectThread(_ engineID: String, _ session: AcpSessionInfo) {
        if let next = ChatEngine(rawValue: engineID), next != engine {
            selectEngine(next)
            guard engine == next else { return }
        }
        openSession(session, fromSidebar: true)
    }

    /// Start a thread on the chosen tool and file it in the project once it exists.
    private func startProjectThread(_ engineID: String, _ projectID: String) {
        if let next = ChatEngine(rawValue: engineID), next != engine {
            selectEngine(next)
            guard engine == next else { return }
        }
        guard queuedMessages.isEmpty, !sending else { return }
        pendingHostProjectID = projectID
        startMcodeThread()
    }

    /// Start a fresh thread on the current engine.
    ///
    /// The engine is not changed: the sidebar's New Thread button must not
    /// move a Muse Code thread over to MiniMax Code.
    private func startMcodeThread() {
        guard isWorkspace else { return }
        guard queuedMessages.isEmpty else {
            sidebarError = "Send or remove queued messages before starting another thread."
            return
        }
        guard !sending else {
            sidebarError = "Finish or stop the current turn before starting another thread."
            return
        }
        cancelSessionLoad()
        previewSession = nil
        previewTarget = nil
        previewError = nil
        previewLoadingId = nil
        setContextControls(nil)
        MacEngineStore.save(engine)
        resetTurnState()
        // A fresh conversation keeps the user's current model, effort, and
        // working-directory choices; only thread-owned content is cleared.
        selectedPreset = nil
        sessionId = nil
        codeChatId = nil
        codeRemoteId = nil
        codeLoaded = []
        codePending = []
        plan = []
        pendingPermissions.clearAll()
        queuePaused = false
        draft = ""
        draftBase = ""
        attachments = []
        showFind = false
        findText = ""
        findFocusId = nil
        findNonce += 1
        phase = .ready
        if let host = activeHost {
            MacMcodeStore.clear(for: host)
        }
        // The rail is shown because a thread needs it, not because the
        // owner asked for it:  the choice the owner made is left alone, so
        // the window still comes back the way it was left.
        if !showingSidebar { showingSidebar = true }
    }

    /// Adopt a freshly loaded code-engine thread into the chat pane.
    private func adopt(chatId: String, remoteId: String, cwd: String?, history: [AcpHistoryEntry], for engine: ChatEngine, model: String? = nil, provider: String? = nil, contextControls: MuseContextControls? = nil) {
        self.engine = engine
        MacEngineStore.save(engine)
        resetTurnState()
        // The picked model and effort belong to the thread that was open,
        // so they are cleared here: a new thread must not inherit the
        // previous thread's choice.
        selectedPreset = nil
        selectedModel = nil
        selectedEffort = nil
        codeChatId = chatId
        codeRemoteId = remoteId
        if let index = sidebarSessions.firstIndex(where: { $0.sessionId == remoteId }) {
            sidebarSessions[index].model = model ?? sidebarSessions[index].model
            sidebarSessions[index].provider = provider ?? sidebarSessions[index].provider
        }
        codeCwd = cwd
        codeLoaded = history
        codePending = []
        setContextControls(contextControls)
        previewSession = nil
        previewTarget = nil
        previewError = nil
        previewLoadingId = nil
        // The plan belongs to the thread that was open, so the thread being
        // adopted brings its own: the last one the engine reported in that
        // thread's history, and none when that thread never had one.
        plan = history.last(where: { $0.isPlan })?.plan ?? []
        phase = .ready
        if let host = activeHost {
            MacMcodeStore.save(remoteId: remoteId, cwd: cwd, engine: engine.sidecarId, for: host)
            if contextControls == nil && engine == .muse {
                let expectedRevision = contextControlsRevision
                Task {
                    guard let controls = try? await SessionsClient(host: host).contextControls(sessionId: chatId),
                          contextControlsRevision == expectedRevision,
                          activeHost?.id == host.id,
                          self.engine == engine,
                          codeRemoteId == remoteId,
                          codeChatId == chatId else { return }
                    setContextControls(controls)
                }
            }
        }
    }

    /// Resume one thread.  `cwd` must travel with the session id: the sidecar
    /// defaults a missing cwd to `$HOME`, and the ACP bridge then refuses any
    /// thread whose persisted workspace is elsewhere.
    private func openSession(_ session: AcpSessionInfo, fromSidebar: Bool) {
        guard let host = activeHost else { return }
        guard !isSessionRunning(session.sessionId, engineID: engine.sidecarId, hostID: host.id) else {
            sidebarError = "This thread is already running in another window."
            return
        }
        guard queuedMessages.isEmpty else {
            sidebarError = "Send or remove queued messages before opening another thread."
            return
        }
        guard !sending else {
            sidebarError = "Finish or stop the current turn before opening another thread."
            return
        }
        guard sidebarLoadingId != session.sessionId else { return }
        cancelSessionLoad()
        let loadToken = sessionLoadToken
        if fromSidebar {
            sidebarLoadingId = session.sessionId
            sidebarError = nil
        }
        let target = engine
        // A resumed thread keeps the model and effort it was created with,
        // so the load carries none.  The local picks are cleared only once
        // the load succeeds (in `adopt`), so a failed load leaves the
        // visible thread's choices untouched.
        sessionLoadTask = Task {
            defer {
                if sessionLoadToken == loadToken {
                    sidebarLoadingId = nil
                    sessionLoadTask = nil
                }
            }
            do {
                let loaded = try await SessionsClient(host: host).load(
                    sessionId: session.sessionId,
                    cwd: session.cwd,
                    engine: target.sidecarId
                )
                guard !Task.isCancelled, sessionLoadToken == loadToken,
                      activeHost?.id == host.id, engine == target else { return }
                adopt(chatId: loaded.chatId, remoteId: loaded.remoteSessionId, cwd: loaded.cwd, history: loaded.history, for: target, model: loaded.model, provider: loaded.provider, contextControls: loaded.contextControls)
            } catch {
                guard !Task.isCancelled, sessionLoadToken == loadToken else { return }
                if fromSidebar {
                    failedSidebarSession = session
                    sidebarError = codeLoadErrorMessage(error, session: session)
                } else {
                    sendError = codeLoadErrorMessage(error, session: session)
                }
            }
        }
    }

    private func selectSidebarSession(_ session: AcpSessionInfo) {
        guard let host = activeHost else { return }
        if sending {
            openWindow(value: MacThreadWindowRequest(
                hostID: host.id,
                engineID: engine.sidecarId,
                sessionID: session.sessionId,
                cwd: session.cwd,
                title: session.title
            ))
            return
        }
        Task { await loadPreview(session) }
    }

    private func loadPreview(_ session: AcpSessionInfo) async {
        guard let host = activeHost else { return }
        let requestedEngine = engine
        previewToken = UUID()
        let token = previewToken
        previewSession = nil
        // A draft belongs to the thread it was typed for.  Reloading the same
        // thread (Refresh) keeps it; opening another thread drops it.
        if previewTarget?.sessionId != session.sessionId { previewSteerText = "" }
        previewTarget = session
        previewError = nil
        previewSteerNote = nil
        previewLoadingId = session.sessionId
        do {
            let preview = try await SessionsClient(host: host).preview(
                sessionId: session.sessionId,
                cwd: session.cwd,
                engine: requestedEngine.sidecarId,
                limit: 200
            )
            guard previewToken == token, activeHost?.id == host.id, engine == requestedEngine else { return }
            previewSession = preview
            previewLoadingId = nil
        } catch {
            guard previewToken == token, activeHost?.id == host.id, engine == requestedEngine else { return }
            previewLoadingId = nil
            previewError = (error as? ChatClientError)?.localizedDescription ?? error.localizedDescription
        }
    }

    private func resumePreview(_ preview: SessionsClient.PreviewSession) {
        guard queuedMessages.isEmpty, !isSessionRunning(preview.remoteSessionId) else { return }
        openSession(
            AcpSessionInfo(
                sessionId: preview.remoteSessionId,
                cwd: MacThreadPreviewWorkspace.cwd(
                    previewCwd: preview.cwd,
                    previewSessionID: preview.remoteSessionId,
                    targetSessionID: previewTarget?.sessionId,
                    targetCwd: previewTarget?.cwd
                ),
                title: preview.title,
                provider: preview.provider,
                model: preview.model,
                usage: preview.usage
            ),
            fromSidebar: true
        )
    }

    private func canResumePreviewTarget(_ target: AcpSessionInfo) -> Bool {
        queuedMessages.isEmpty && !sending && !isSessionRunning(target.sessionId)
    }

    private func previewResumeHelp(for target: AcpSessionInfo) -> String {
        if !queuedMessages.isEmpty { return "Send or remove queued messages before resuming another thread" }
        if sending { return "Finish or stop the current turn before resuming another thread" }
        if isSessionRunning(target.sessionId) { return "This thread is already running in another window" }
        return "Resume this thread"
    }

    private func resumePreviewTarget(_ target: AcpSessionInfo) {
        guard canResumePreviewTarget(target) else { return }
        openSession(target, fromSidebar: true)
    }

    private func returnFromPreview() {
        previewToken = UUID()
        previewSession = nil
        previewTarget = nil
        previewLoadingId = nil
        previewError = nil
    }

    private func isSessionRunning(_ sessionID: String, engineID: String? = nil, hostID: UUID? = nil) -> Bool {
        guard let host = activeHost else { return false }
        return runningSessionRegistry.isRunning(
            hostID: hostID ?? host.id,
            engineID: engineID ?? engine.sidecarId,
            sessionID: sessionID
        )
    }

    private func openNewThreadWindow() {
        guard let host = activeHost else { return }
        openWindow(value: MacThreadWindowRequest(
            hostID: host.id,
            engineID: engine.sidecarId,
            cwd: previewSession?.cwd ?? codeCwd
        ))
    }

    private func openSessionInNewWindow(_ session: AcpSessionInfo) {
        guard let host = activeHost else { return }
        openWindow(value: MacThreadWindowRequest(
            hostID: host.id,
            engineID: engine.sidecarId,
            sessionID: session.sessionId,
            cwd: session.cwd,
            title: session.title
        ))
    }

    private func openPreviewInNewWindow(_ preview: SessionsClient.PreviewSession) {
        guard let host = activeHost else { return }
        openWindow(value: MacThreadWindowRequest(
            hostID: host.id,
            engineID: engine.sidecarId,
            sessionID: preview.remoteSessionId,
            cwd: MacThreadPreviewWorkspace.cwd(
                previewCwd: preview.cwd,
                previewSessionID: preview.remoteSessionId,
                targetSessionID: previewTarget?.sessionId,
                targetCwd: previewTarget?.cwd
            ),
            title: preview.title
        ))
    }

    private func cancelSessionLoad() {
        sessionLoadTask?.cancel()
        sessionLoadTask = nil
        sessionLoadToken = UUID()
        sidebarLoadingId = nil
        failedSidebarSession = nil
        sidebarError = nil
    }

    private func loadSidebarSessions() async {
        guard let host = activeHost, isWorkspace else { return }
        let requestedEngine = engine
        let requestedArchived = showArchived
        let requestedFolder = sidebarFolderScope
        let requestedLimit = sidebarLimit
        sidebarLoading = true
        defer {
            if activeHost?.id == host.id,
               engine == requestedEngine,
               showArchived == requestedArchived,
               sidebarFolderScope == requestedFolder,
               sidebarLimit == requestedLimit {
                sidebarLoading = false
            }
        }
        do {
            let client = SessionsClient(host: host)
            let page = try await client.listPage(
                engine: requestedEngine.sidecarId,
                limit: requestedLimit,
                includingArchived: requestedArchived,
                folder: requestedFolder,
                includeDescendants: true
            )
            guard activeHost?.id == host.id, engine == requestedEngine,
                  showArchived == requestedArchived,
                  sidebarFolderScope == requestedFolder,
                  sidebarLimit == requestedLimit else { return }
            sidebarSessions = page.sessions
            // The sidecar says whether older threads exist beyond this page.
            // A local guess at it offers a Load More with nothing to load, or
            // hides one that does, so the flag the sidecar sent is the one
            // that decides.
            let nextLimit = MacThreadFolderScope.nextLimit(after: requestedLimit)
            sidebarHasMore = page.hasMore && nextLimit != nil
            // At the cap there is no wider page to ask for, so a Load More
            // would be a button that does nothing.  The sidebar says the
            // window out loud instead of reading as a complete list.
            sidebarLoadMoreCapReached = page.hasMore && nextLimit == nil
            sidebarFolders.formUnion(page.sessions.compactMap { session in
                guard let cwd = session.cwd, !cwd.isEmpty else { return nil }
                return cwd
            })
            sidebarError = nil
            // Project names live only in the metadata store, so the sidebar
            // needs its own read.  A failure here must not blank the thread
            // list, which is the thing the user actually asked for.
            if let meta = try? await client.meta() {
                guard activeHost?.id == host.id, engine == requestedEngine else { return }
                sidebarProjects = meta.projects
            }
        } catch {
            guard activeHost?.id == host.id,
                  engine == requestedEngine,
                  showArchived == requestedArchived,
                  sidebarFolderScope == requestedFolder,
                  sidebarLimit == requestedLimit else { return }
            // Keep whatever list we already have; a retry is one click away.
            if sidebarSessions.isEmpty {
                sidebarError = (error as? ChatClientError)?.localizedDescription ?? error.localizedDescription
            }
        }
    }

    private func loadMoreSidebarSessions() {
        guard let nextLimit = MacThreadFolderScope.nextLimit(after: sidebarLimit), !loadingMoreSidebar else { return }
        sidebarLimit = nextLimit
        loadingMoreSidebar = true
        Task {
            await loadSidebarSessions()
            loadingMoreSidebar = false
        }
    }

    // MARK: - Sidebar actions

    private func handle(_ action: ThreadSidebarAction, _ session: AcpSessionInfo) {
        switch action {
        case let .revealInFinder(session):
            if let cwd = session.cwd, !cwd.isEmpty {
                revealWorkingFolder(cwd)
            }
        case let .renameThread(session):
            guard let title = ThreadSidebar.promptForThreadTitle(currentTitle: session.title) else { return }
            Task { await applyMeta(sessionId: session.sessionId, title: title, engine: engine.sidecarId) }
        case let .openInNewWindow(session):
            openSessionInNewWindow(session)
        case let .assignProject(session, projectId):
            // `.some(projectId)` keeps the key on the wire even when the inner
            // value is nil (unassign sends null); a plain nil would mean
            // "leave the assignment alone".
            Task { await applyMeta(sessionId: session.sessionId, projectId: .some(projectId), archived: nil, engine: engine.sidecarId) }

        case let .createProject(name, session):
            Task { await createProject(name: name, assigning: session.sessionId) }

        case let .setArchived(session, archived):
            // No projectId argument: archiving must not touch the assignment.
            Task { await applyMeta(sessionId: session.sessionId, archived: archived, engine: engine.sidecarId) }
        }
    }

    /// Shows a thread's working folder.  On a local host that is the Finder;
    /// on a remote host the path names a folder on the sidecar's machine, so
    /// the path is copied and the Files browser opens there instead of
    /// pointing the Finder at a folder that is not on this Mac.
    private func revealWorkingFolder(_ cwd: String) {
        guard activeHost?.isLocal == true else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cwd, forType: .string)
            filesBrowseRoot = cwd
            showingFiles = true
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: cwd)])
    }

    private func applyMeta(sessionId: String, projectId: String?? = nil, archived: Bool? = nil, title: String?? = nil, engine: String? = nil) async {
        guard let host = activeHost else { return }
        do {
            let meta = try await SessionsClient(host: host).updateMeta(
                sessionId: sessionId,
                projectId: projectId,
                archived: archived,
                title: title,
                engine: engine ?? self.engine.sidecarId
            )
            sidebarProjects = meta.projects
            await loadSidebarSessions()
        } catch {
            sidebarError = (error as? ChatClientError)?.localizedDescription ?? error.localizedDescription
        }
    }

    private func createProject(name: String, assigning sessionId: String) async {
        guard let host = activeHost else { return }
        let client = SessionsClient(host: host)
        do {
            let result = try await client.createProject(name: name)
            // Assign through the returned id whether the project was just
            // created or already existed, and take the sidecar's project list
            // from the response instead of appending locally — appending an
            // already-existing project duplicated it in the sidebar.
            let meta = try await client.updateMeta(sessionId: sessionId, projectId: result.project.id, engine: engine.sidecarId)
            sidebarProjects = meta.projects
            await loadSidebarSessions()
        } catch {
            sidebarError = (error as? ChatClientError)?.localizedDescription ?? error.localizedDescription
        }
    }

    /// Keep a failed resume actionable without surfacing an engine's raw ACP
    /// reason, which can contain an entire prompt or other long payload.
    private func codeLoadErrorMessage(_ error: Error, session: AcpSessionInfo) -> String {
        let detail = (error as? ChatClientError)?.localizedDescription ?? error.localizedDescription
        if engine == .muse && EngineAuthenticationAttempt.isRequired(detail) {
            return Copy.gap("Sign in to Muse to open this thread.", "Open Muse Account above, then select the thread again.")
        }
        if engine == .muse, detail.range(of: "open in another process", options: .caseInsensitive) != nil {
            return "This Muse thread is open in another process; choose another thread or wait until it is released."
        }
        let title = session.displayTitle
        let boundedTitle = title.count > 70 ? String(title.prefix(69)) + "…" : title
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return Copy.gap("Opening \"\(boundedTitle)\" timed out.", "Retry to open this thread again.")
        }
        return Copy.gap(
            "Could not resume \"\(boundedTitle)\".",
            "Retry to open this thread again."
        )
    }

    private func resetTurnState() {
        clearApprovalActivity()
        turnGeneration = UUID()
        runningSessionRegistry.release(owner: runningRegistryOwner)
        setContextControls(nil)
        sendTask?.cancel()
        sendTask = nil
        sending = false
        steering = false
        steeringSupported = false
        liveTurn = ChatTurnBuffer()
        activeUsage = nil
        turnMetrics.removeAll()
        latestTurnMetrics = nil
        runningModel = nil
        followLatest = true
        thoughtLine = nil
        sendError = nil
    }

    private func setContextControls(_ controls: MuseContextControls?) {
        contextControlsRevision = UUID()
        activeContextControls = controls
    }

    private func prepare(preferredEngine: ChatEngine? = nil) async {
        guard let host = activeHost else { return }
        let generation = turnGeneration
        pinnedIds = ThreadPinStore.pinnedIDs(forHost: host.id)
        // The catalog can take a while on a cold server, so the thread list
        // and the health check do not wait for it.
        _ = await checkSidecar()
        guard turnGeneration == generation, activeHost?.id == host.id else { return }
        // Select a known window or restored-thread engine before requesting
        // its catalog, so an unrelated cold engine probe cannot delay it.
        // An explicitly supplied engine still has first priority.
        let requestEngine = isWorkspace && !didConsumeInitialThreadRequest
            ? initialThreadRequest.flatMap { ChatEngine(rawValue: $0.engineID) }
            : nil
        let restoredEngine = isWorkspace
            ? MacMcodeStore.load(for: host).flatMap { ChatEngine(rawValue: $0.engine ?? "mcode") }
            : nil
        let storedEngine = isWorkspace ? MacEngineStore.load() : MacAgentEngineStore.load()
        // The engine the owner picked is remembered per host, so a second
        // server does not inherit the first one's engine.
        let rememberedEngine = EngineChoicePreferences.engine(
            for: host,
            scope: isWorkspace ? EngineChoicePreferences.threadsScope : EngineChoicePreferences.agentScope
        ).flatMap { ChatEngine(rawValue: $0) }
        if let target = preferredEngine ?? requestEngine ?? restoredEngine ?? rememberedEngine ?? storedEngine {
            engine = target
        }
        async let catalogTask = loadCatalog(expectedGeneration: generation, for: engine)
        _ = await catalogTask
        guard turnGeneration == generation, activeHost?.id == host.id else { return }
        // The host's catalog decides which engines this Mac can offer: a
        // server with Muse Code but no MiniMax Code shows Muse Code only.
        if !offeredEngines.contains(where: { $0 == engine }), let first = offeredEngines.first {
            engine = first
            await loadCatalog(expectedGeneration: generation, for: first)
        }
        if isWorkspace {
            if let request = initialThreadRequest {
                guard !didConsumeInitialThreadRequest else {
                    phase = .ready
                    return
                }
                didConsumeInitialThreadRequest = true
                guard let requestedEngine = ChatEngine(rawValue: request.engineID),
                      offeredEngines.contains(requestedEngine) else {
                    phase = .failed("The requested engine is unavailable on \(host.name).")
                    return
                }
                engine = requestedEngine
                await loadCatalog(expectedGeneration: generation, for: requestedEngine)
                guard turnGeneration == generation, activeHost?.id == host.id else { return }
                codeCwd = request.cwd
                phase = .ready
                if let sessionID = request.sessionID {
                    await loadPreview(AcpSessionInfo(
                        sessionId: sessionID,
                        cwd: request.cwd,
                        title: request.title
                    ))
                }
                return
            }
            // Show the last thread after relaunch without taking ownership.
            // Sending in it requires an explicit Resume action.
            if let saved = MacMcodeStore.load(for: host) {
                let savedEngine = ChatEngine(rawValue: saved.engine ?? "mcode") ?? .mcode
                if offeredEngines.contains(savedEngine) {
                    engine = savedEngine
                    await loadCatalog(expectedGeneration: generation, for: savedEngine)
                    codeCwd = saved.cwd
                    phase = .ready
                    await loadPreview(AcpSessionInfo(
                        sessionId: saved.remoteId,
                        cwd: saved.cwd,
                        title: sidebarSessions.first(where: { $0.sessionId == saved.remoteId })?.title
                    ))
                    guard turnGeneration == generation,
                          activeHost?.id == host.id,
                          MacMcodeStore.load(for: host)?.remoteId == saved.remoteId else { return }
                    return
                }
            }
            guard turnGeneration == generation, activeHost?.id == host.id else { return }
            codeChatId = nil
            codeRemoteId = nil
            codeLoaded = []
            codePending = []
            phase = .ready
            return
        }
        phase = .loading
        do {
            let loaded = try await ChatThreadClient(host: host).fetch(deviceUid: deviceUid)
            guard turnGeneration == generation, activeHost?.id == host.id else { return }
            agentBubbles = loaded
            phase = .ready
        } catch {
            guard turnGeneration == generation, activeHost?.id == host.id else { return }
            phase = .failed(chatErrorMessage(error))
        }
    }

    private func refreshThread() async {
        guard let host = activeHost, phase == .ready, !sending else { return }
        let generation = turnGeneration
        let requestedEngine = engine
        if isWorkspace {
            guard let remoteId = codeRemoteId else { return }
            let requestedChatId = codeChatId
            let requestedCwd = codeCwd
            do {
                let loaded = try await SessionsClient(host: host).load(
                    sessionId: remoteId,
                    cwd: requestedCwd,
                    engine: requestedEngine.sidecarId
                )
                guard turnGeneration == generation,
                      activeHost?.id == host.id,
                      engine == requestedEngine,
                      codeRemoteId == remoteId,
                      codeChatId == requestedChatId,
                      codeCwd == requestedCwd else { return }
                codeChatId = loaded.chatId
                codeCwd = loaded.cwd
                codeLoaded = loaded.history
                codePending = []
                if requestedEngine == .muse, let controls = loaded.contextControls {
                    setContextControls(controls)
                }
            } catch {
                // Keep the in-view thread; the next send or pull retries.
            }
            return
        }
        do {
            let loaded = try await ChatThreadClient(host: host).fetch(deviceUid: deviceUid)
            guard turnGeneration == generation,
                  activeHost?.id == host.id,
                  engine == requestedEngine else { return }
            agentBubbles = loaded
        } catch {
            // Keep the existing thread on a failed refresh; the next send or
            // pull retries. A failed first load reports through prepare().
        }
    }

    private func chatErrorMessage(_ error: Error) -> String {
        if let clientError = error as? ChatClientError {
            switch clientError {
            case .missingToken:
                return Copy.gap(
                    "Chat is not paired on this Mac yet.",
                    "Reopen Clutch after the sidecar restarts, or run \(Copy.pairCommand) and paste the link it copies."
                )
            case .http(401):
                return "The sidecar rejected this chat token — reopen Clutch or pair again to refresh it."
            case .http(501):
                return "The sidecar has no chat relay configured yet — MiniMax Code threads work now; DeepSeek and MiniMax threads need the relay."
            default:
                return clientError.localizedDescription
            }
        }
        return error.localizedDescription
    }

    private func queueDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard sending else { send(text); return }
        guard queuedMessages.count < 16 else {
            sendError = "The queue is full; remove a queued message before adding another."
            return
        }
        let resolution = presetResolution
        if let resolution, !resolution.canSend {
            sendError = resolution.explanation
            return
        }
        // A newly created queue resumes automatic delivery; a paused queue
        // that still contains messages keeps its explicit review boundary.
        if queuedMessages.isEmpty { queuePaused = false }
        queuedMessages.append(QueuedMessage(
            text: text,
            images: attachments,
            model: nextModel ?? "",
            effort: nextEffort,
            museOptions: museLaunchOptions,
            contextPolicy: museContextPolicy,
            hostId: activeHost?.id,
            engine: engine,
            surface: surface,
            remoteId: isWorkspace ? codeRemoteId : sessionId
        ))
        draft = ""
        attachments = []
    }

    private func compactContext() {
        guard canManuallyCompactContext else { return }
        let savedDraft = draft
        let savedAttachments = attachments
        draft = "/compact"
        attachments = []
        send("/compact", usesPreset: false)
        draft = savedDraft
        attachments = savedAttachments
    }

    private func sendNextQueuedMessage() {
        guard !sending, !queuePaused, !queuedMessages.isEmpty else { return }
        let message = queuedMessages[0]
        guard message.hostId == activeHost?.id, message.engine == engine, message.surface == surface else {
            sendError = "Return to the original host and engine to send this queued message."
            queuePaused = true
            return
        }
        if let expected = message.remoteId, expected != (isWorkspace ? codeRemoteId : sessionId) {
            sendError = "Return to the original thread to send this queued message."
            queuePaused = true
            return
        }
        send(message.text, queued: message)
        if sending { queuedMessages.removeFirst() }
    }

    private func steerDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !steering else { return }
        guard sending else { send(text); return }
        guard steeringSupported else {
            sendError = "This engine has not enabled steering for this turn; queue the message instead."
            return
        }
        guard attachments.isEmpty else {
            sendError = "Queue image attachments for the next turn; steering currently accepts text."
            return
        }
        guard let host = activeHost, let chatId = isWorkspace ? codeChatId : sessionId else {
            sendError = "Wait for the turn to connect before steering."
            return
        }
        let generation = turnGeneration
        steering = true
        Task {
            defer { if generation == turnGeneration { steering = false } }
            do {
                try await ChatSessionClient.steer(host: host, sessionId: chatId, text: text)
                guard generation == turnGeneration, sending else { return }
                retainTurnOutput(finishing: false, includeInHandoff: false)
                if isWorkspace {
                    codeLoaded.append(AcpHistoryEntry(sessionId: "local", kind: "user_message_chunk", text: text))
                } else {
                    localPrompts.append(LocalPrompt(text: text, at: Date()))
                    MacChatStore.savePrompts(localPrompts)
                }
                if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
                sendError = nil
            } catch {
                guard generation == turnGeneration else { return }
                sendError = error.localizedDescription
            }
        }
    }

    private func send(_ text: String, queued: QueuedMessage? = nil, usesPreset: Bool = true) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard previewSession == nil, previewLoadingId == nil, previewError == nil else { return }
        guard !prompt.isEmpty, !sending else { return }
        guard sidebarLoadingId == nil else {
            sendError = "Wait for the selected thread to open before sending."
            return
        }
        guard let host = activeHost else { return }
        guard host.chatToken?.isEmpty == false else {
            sendError = chatErrorMessage(ChatClientError.missingToken)
            return
        }
        let resolution = queued == nil && usesPreset ? presetResolution : nil
        if let resolution, !resolution.canSend {
            sendError = resolution.explanation
            return
        }
        let requestedModel = queued?.model ?? (resolution.map(\.modelId) ?? selectedModel) ?? ""
        let requestedEffort = queued == nil ? (resolution.map(\.effort) ?? selectedEffort) : queued?.effort
        if isWorkspace, let remoteID = codeRemoteId {
            guard runningSessionRegistry.claim(
                hostID: host.id,
                engineID: engine.sidecarId,
                sessionID: remoteID,
                owner: runningRegistryOwner
            ) else {
                sendError = "This thread is already running in another window."
                return
            }
        }
        let outgoingImages = queued?.images ?? attachments
        if queued == nil {
            draft = ""
            attachments = []
        }
        sendError = nil
        sending = true
        // The turn is away, so the composer answers with a tap of its own.
        ClutchHaptics.play(.messageSent)
        steering = false
        steeringSupported = false
        liveTurn = ChatTurnBuffer()
        turnGeneration = UUID()
        let generation = turnGeneration
        plan = []
        let localPrompt = LocalPrompt(text: prompt, at: Date())
        let currentTurnHistoryStartIndex = codeLoaded.count
        let reportRowID: String
        if isWorkspace {
            codePending.append(localPrompt)
            reportRowID = Self.historyRowID(Self.localHistory(for: localPrompt), at: currentTurnHistoryStartIndex)
        } else {
            localPrompts.append(localPrompt)
            MacChatStore.savePrompts(localPrompts)
            reportRowID = localPrompt.id.uuidString
        }
        runningModel = requestedModel.isEmpty
            ? (activeUsage?.model ?? "Engine Default")
            : (engineModels.first(where: { $0.id == requestedModel })?.displayLabel ?? requestedModel)
        let client = ChatSessionClient(
            host: host,
            model: requestedModel,
            sessionId: isWorkspace ? codeChatId : sessionId,
            relayReceiverUid: deviceUid,
            // The engine always rides along: without it the sidecar routes
            // by model name, and a MiniMax turn with no model named would
            // land on DeepSeek.
            engine: engine.sidecarId,
            cwd: isWorkspace ? codeCwd : nil,
            effort: requestedEffort,
            museOptions: queued == nil ? museLaunchOptions : queued?.museOptions,
            contextPolicy: queued == nil ? museContextPolicy : queued?.contextPolicy,
            images: outgoingImages
        )
        sendTask = Task {
            var completedTurnMetrics: AcpTurnMetrics?
            do {
                for try await event in client.stream(prompt: prompt) {
                    guard !Task.isCancelled, turnGeneration == generation else { return }
                    switch event {
                    case .started(let id, _):
                        if isWorkspace {
                            codeChatId = id
                        } else {
                            sessionId = id
                        }
                    case .capabilities(let supportsSteering):
                        steeringSupported = supportsSteering
                    case .message(let chunk):
                        thoughtLine = nil
                        liveTurn.append(chunk)
                    case .thought(let text):
                        thoughtLine = String(text.prefix(220))
                    case .tool(let call):
                        if let index = ChatTurnBuffer.latestToolIndex(
                            in: codeLoaded,
                            matching: call.id,
                            from: currentTurnHistoryStartIndex
                        ) {
                            codeLoaded[index].toolStatus = call.status
                            if !call.name.isEmpty { codeLoaded[index].text = call.name }
                            if let parent = call.parentId { codeLoaded[index].parentToolCallId = parent }
                            if let input = call.input { codeLoaded[index].toolInput = input }
                            if let output = call.output { codeLoaded[index].toolOutput = output }
                        } else {
                            liveTurn.updateTool(
                                id: call.id,
                                name: call.name,
                                status: call.status,
                                parentId: call.parentId,
                                input: call.input,
                                output: call.output
                            )
                        }
                    case .permission(let request):
                        // The engine is blocked on this request until the
                        // answer goes back, so it is held on screen.
                        pendingPermissions.arrive(request)
                        if isWorkspace, pendingPermissions.request(for: request.requestId) != nil,
                           let threadID = codeRemoteId ?? codeChatId {
                            let key = TurnThreadKey(hostId: host.id, engine: engine.sidecarId, sessionId: threadID)
                            approvalActivityThread = key
                            TurnActivity.shared.approvalArrived(
                                hostId: key.hostId, engine: key.engine, sessionId: key.sessionId,
                                requestId: request.requestId, title: threadName
                            )
                        }
                    case .plan(let entries):
                        plan = entries
                    case .contextControls(let controls):
                        setContextControls(controls)
                    case .done(let stop, let id, let remoteId):
                        if isWorkspace {
                            codeChatId = id
                            if let remoteId, !remoteId.isEmpty {
                                codeRemoteId = remoteId
                                MacMcodeStore.save(remoteId: remoteId, cwd: codeCwd, engine: engine.sidecarId, for: host)
                                if let projectID = pendingHostProjectID {
                                    pendingHostProjectID = nil
                                    Task {
                                        await applyMeta(
                                            sessionId: remoteId,
                                            projectId: .some(projectID),
                                            engine: engine.sidecarId
                                        )
                                    }
                                }
                            }
                        } else {
                            sessionId = id
                        }
                        retainTurnOutput(includeInHandoff: stop == "endTurn" || stop == "end_turn")
                        let isNormalEnd = stop == "endTurn" || stop == "end_turn"
                        let transcriptId = isWorkspace ? codeRemoteId : remoteId
                        if isNormalEnd, let transcriptId, !transcriptId.isEmpty, let report = completedTurnMetrics {
                            TurnUsageLedger.record(TurnUsageRecord(
                                hostKey: host.id.uuidString,
                                engine: engine.sidecarId,
                                sessionId: transcriptId,
                                promptId: localPrompt.id.uuidString,
                                recordedAt: .now,
                                metrics: report
                            ))
                        }
                        if stop != "cancelled" {
                            let threadTitle = isWorkspace
                                ? sidebarSessions.first(where: { $0.sessionId == codeRemoteId })?.displayTitle ?? engine.label
                                : runningModel ?? engine.label
                            TurnNotifier.turnFinished(
                                threadTitle: threadTitle, failed: !isNormalEnd,
                                payload: TurnNotificationPayload.make(
                                    hostId: host.id, sessionId: transcriptId, engine: engine.sidecarId
                                )
                            )
                        }
                        if stop != "endTurn" && stop != "end_turn" && stop != "cancelled" {
                            sendError = "Turn ended: \(stop)"
                        } else if !isWorkspace {
                            await refreshThread()
                        }
                        if stop == "endTurn" || stop == "end_turn" {
                            sendNextQueuedMessage()
                        } else {
                            queuePaused = true
                        }
                        return
                    case .turnMetrics(let report):
                        completedTurnMetrics = report
                        latestTurnMetrics = report
                        turnMetrics[reportRowID] = report
                    case .usage(let usage):
                        activeUsage = usage
                        if engine == .muse, var controls = activeContextControls {
                            controls.contextUsedTokens = usage.contextUsedTokens ?? controls.contextUsedTokens
                            controls.contextWindow = usage.contextWindow ?? controls.contextWindow
                            setContextControls(controls)
                        }
                        if let index = sidebarSessions.firstIndex(where: { $0.sessionId == codeRemoteId }) {
                            sidebarSessions[index].usage = usage
                            sidebarSessions[index].model = usage.model ?? sidebarSessions[index].model
                            sidebarSessions[index].provider = usage.provider ?? sidebarSessions[index].provider
                        }
                    case .failed(let message):
                        retainTurnOutput(includeInHandoff: false)
                        queuePaused = true
                        sendError = message
                        ErrorReporting.turnFailed(engine: engine.sidecarId, message: message)
                        TurnNotifier.turnFinished(
                            threadTitle: isWorkspace ? engine.label : runningModel ?? engine.label, failed: true,
                            payload: TurnNotificationPayload.make(
                                hostId: host.id, sessionId: isWorkspace ? codeRemoteId : nil, engine: engine.sidecarId
                            )
                        )
                        return
                    }
                }
                guard !Task.isCancelled, turnGeneration == generation else { return }
                retainTurnOutput(includeInHandoff: false)
                queuePaused = true
                sendError = "The connection closed before a completion update arrived."
                ErrorReporting.turnTransportFailed(engine: engine.sidecarId, reason: "stream-closed-before-completion")
            } catch {
                guard !Task.isCancelled, turnGeneration == generation else { return }
                retainTurnOutput(includeInHandoff: false)
                queuePaused = true
                sendError = error.localizedDescription
                ErrorReporting.turnTransportFailed(engine: engine.sidecarId, error: error)
            }
        }
    }

    private static func localHistory(for prompt: LocalPrompt) -> AcpHistoryEntry {
        AcpHistoryEntry(
            sessionId: "local",
            kind: "user_message_chunk",
            text: prompt.text,
            at: prompt.at.timeIntervalSince1970 * 1_000
        )
    }

    private func retainTurnOutput(finishing: Bool = true, includeInHandoff: Bool = true) {
        if finishing {
            clearApprovalActivity()
            runningSessionRegistry.release(owner: runningRegistryOwner)
        }
        let output: ChatTurnBuffer.Snapshot
        if finishing {
            guard let finished = liveTurn.finish() else { return }
            output = finished
        } else {
            output = liveTurn.drain()
        }
        if isWorkspace {
            codeLoaded += codePending.map(Self.localHistory(for:))
            codePending = []
            for tool in output.tools {
                // The relation and the input travel with the call, so a turn
                // that has finished still shows its tree.
                codeLoaded.append(AcpHistoryEntry(
                    sessionId: "local",
                    kind: "tool_call",
                    text: tool.name,
                    toolCallId: tool.id,
                    toolStatus: tool.status,
                    parentToolCallId: tool.parentId,
                    toolInput: tool.input,
                    toolOutput: tool.output
                ))
            }
            if !output.text.isEmpty {
                codeLoaded.append(AcpHistoryEntry(
                    sessionId: "local",
                    kind: includeInHandoff ? "agent_message_chunk" : "agent_partial_message_chunk",
                    text: output.text
                ))
            }
        } else if !output.text.isEmpty {
            agentBubbles.append(ThreadBubble(id: "local-\(turnGeneration)", senderUid: "agent", text: output.text, sentAt: Date().timeIntervalSince1970 * 1000, kind: "text"))
        }
        if finishing {
            sending = false
            steering = false
            runningModel = nil
            turnGeneration = UUID()
            thoughtLine = nil
            pendingPermissions.clearAll()
        }
    }

    /// The role a row plays in an exported transcript.
    private func exportRole(for row: Row) -> TranscriptExport.Entry.Role {
        switch row.kind {
        case .tool, .toolGroup: return .tool
        case .thought: return .thought
        case .live: return .assistant
        case .failure: return .assistant
        case .message: return row.fromAgent ? .assistant : .user
        }
    }

    private var transcriptMarkdown: String {
        let entries = rows.map { row in
            TranscriptExport.Entry(role: exportRole(for: row), text: row.text)
        }
        let title = isWorkspace
            ? (sidebarSessions.first(where: { $0.sessionId == codeRemoteId })?.displayTitle ?? "\(engine.label) Thread")
            : "\(selectedModel ?? engine.label) Thread"
        return TranscriptExport.markdown(title: title, cwd: isWorkspace ? realCwd : nil, entries: entries)
    }

    private func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcriptMarkdown, forType: .string)
    }

    private func saveTranscript() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "minimax-code-thread.md"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? transcriptMarkdown.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Stop the in-flight turn: tell the sidecar to cancel the ACP session,
    /// then drop the local stream (whose close cancels a second time on the
    /// server, harmlessly).  The partial reply stays out of the transcript —
    /// a stopped turn is not a finished answer.
    /// Answer the permission request the engine is waiting on.
    ///
    /// The answer goes to the sidecar, which hands it to the engine.  The
    /// card is cleared either way: a request the sidecar could not answer
    /// is not one the engine will take an answer for later.
    private func answerPermission(_ answer: AcpPermissionAnswer) {
        guard let request = pendingPermissions.first, let host = activeHost else { return }
        // Without a chat id the sidecar has nothing to answer against, so the
        // card stays and the turn keeps waiting rather than losing the answer.
        guard let chatId = isWorkspace ? codeChatId : sessionId, !chatId.isEmpty else { return }
        // The request the owner was answering can turn over while they
        // confirm it.  An answer for a request that is no longer the one on
        // screen is dropped, so it cannot approve whatever replaced it.
        guard request.accepts(answer) else {
            permissionStaleAnswers += 1
            return
        }
        let generation = turnGeneration
        let activityThread = approvalActivityThread
        Task {
            let answered = await ChatSessionClient.answerPermission(
                host: host,
                sessionId: chatId,
                requestId: answer.requestId,
                optionId: answer.optionId
            )
            guard turnGeneration == generation else { return }
            if answered {
                // The card only goes away once the answer is on its way, so a
                // failed answer can be tried again instead of stranding the
                // engine on a question nobody can see any more.
                //
                // The card that goes is the card the answer named, and the
                // "Needs You" row in the inspector goes with it, because
                // both are the same request:  the request id says which one
                // it is.
                pendingPermissions.acknowledge(requestId: answer.requestId)
                if let activityThread {
                    TurnActivity.shared.approvalAcknowledged(
                        hostId: activityThread.hostId, engine: activityThread.engine,
                        sessionId: activityThread.sessionId, requestId: answer.requestId
                    )
                }
            } else {
                sendError = "The permission answer did not reach the engine."
            }
        }
    }

    private func clearApprovalActivity() {
        guard let key = approvalActivityThread else { return }
        TurnActivity.shared.approvalsCleared(hostId: key.hostId, engine: key.engine, sessionId: key.sessionId)
        approvalActivityThread = nil
    }

    private func stop() {
        guard sending else { return }
        // The owner means it, so the stop answers with a firmer tap.
        ClutchHaptics.play(.turnStopped)
        queuePaused = true
        if let host = activeHost, let chatId = isWorkspace ? codeChatId : sessionId {
            Task { await ChatSessionClient.cancel(host: host, sessionId: chatId) }
        }
        sendTask?.cancel()
        sendTask = nil
        retainTurnOutput(includeInHandoff: false)
        turnGeneration = UUID()
        // A stopped turn cannot answer a question any more, so the card goes
        // with it rather than sitting there inviting an answer that lands
        // nowhere.
        pendingPermissions.clearAll()
    }
}

/// Reports the window a view is in.
///
/// The menu bar belongs to the application and not to a window, so a window
/// has to say which one it is for the menu bar to reach the right commands.
private struct MacWindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.view = view
        context.coordinator.onWindow = onWindow
        DispatchQueue.main.async { context.coordinator.report() }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.view = nsView
        context.coordinator.onWindow = onWindow
        // The window is reported without a hop through the run loop here:
        // the view is already in its window by the time the view updates,
        // and a hop on every update would queue work on every streaming
        // token.
        context.coordinator.report()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        weak var view: NSView?
        var onWindow: ((NSWindow?) -> Void)?
        private var reported: NSWindow?

        func report() {
            guard let window = view?.window else { return }
            guard reported !== window else { return }
            reported = window
            onWindow?(window)
        }
    }
}

private struct MacWindowCloseObserver: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> MacWindowCloseObservingView {
        let view = MacWindowCloseObservingView()
        view.onClose = onClose
        return view
    }

    func updateNSView(_ view: MacWindowCloseObservingView, context: Context) {
        view.onClose = onClose
    }
}

private final class MacWindowCloseObservingView: NSView {
    var onClose: (() -> Void)?
    private weak var observedWindow: NSWindow?
    private var closeObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Keep observing the owning window when SwiftUI temporarily detaches an inactive tab's view; a new window replaces the old registration, and its close notification releases the lease.
        guard let window, observedWindow !== window else { return }
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        observedWindow = window
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.onClose?()
        }
    }

    deinit {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
    }
}

/// MiniMax Code thread browser: list, resume, and hand the replayed
/// history back to the Chat tab.
struct MacSessionsSheet: View {
    var host: ClutchHost
    /// The engine whose threads the sheet lists.
    var engine: String = "mcode"
    /// Carries the listed session so the resume can send its own `cwd`.
    var onLoaded: (AcpSessionInfo, String, String, String?, [AcpHistoryEntry], MuseContextControls?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [AcpSessionInfo]?
    @State private var error: String?
    @State private var loadingId: String?
    /// The newest threads asked for so far.
    ///
    /// The sidecar serves the newest threads in one page, so a wider page is
    /// how the older ones are reached.
    @State private var limit = SessionsClient.SessionListLimit.initial
    /// True when the sidecar says older threads exist beyond the page on
    /// screen.
    ///
    /// The sidecar never says how many, so nothing here may claim a total.
    @State private var hasMore = false
    /// True while a wider page is on the way.
    @State private var isLoadingMore = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // The banner sits above the list rather than replacing it: the
                // old error lived in an else-if branch that a loaded session
                // list made unreachable, so a failed resume looked like a
                // click that did nothing at all.
                if let error, !error.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(error)
                            .font(ClutchFont.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("Retry") {
                            self.error = nil
                            Task { await refresh() }
                        }
                        .font(ClutchFont.captionStrong)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12))
                    Divider()
                }

                Group {
                    if let sessions {
                        if sessions.isEmpty {
                            Text("No MiniMax Code threads yet — start one from the Chat tab.")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding()
                                .frame(maxHeight: .infinity)
                        } else {
                            List {
                                ForEach(sessions) { session in
                                    Button {
                                        Task { await load(session) }
                                    } label: {
                                        HStack(spacing: 8) {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(session.displayTitle)
                                                    .font(.body.weight(.semibold))
                                                    .lineLimit(1)
                                                if let cwd = session.cwd {
                                                    Text(cwd)
                                                        .font(.caption.monospaced())
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                        .truncationMode(.middle)
                                                }
                                            }
                                            if loadingId == session.sessionId {
                                                // Resuming takes several seconds;
                                                // without this the row just goes dead.
                                                ProgressView()
                                                    .controlSize(.small)
                                            }
                                            Spacer(minLength: 0)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .clutchFocusRing()
                                    .disabled(loadingId != nil)
                                }
                                if hasMore {
                                    loadMoreRow
                                }
                            }
                        }
                    } else if error == nil {
                        ClutchSkeletonList(
                            label: "Loading Threads",
                            titleRole: ClutchFont.body,
                            metaRole: ClutchFont.caption
                        )
                            .padding(ClutchSpacing.gutter)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    } else {
                        Text("No threads loaded.")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .frame(maxHeight: .infinity)
                    }
                }
            }
            .navigationTitle("\(EngineLabels.label(for: engine)) Threads")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .frame(minWidth: 440, minHeight: 340)
        .task {
            await refresh()
        }
    }

    /// Reload the list from the sidecar.
    ///
    /// A refresh that started before a Load More carries the narrower page,
    /// so the answer is pinned to the limit it asked for:  a late answer for a
    /// page the list has already moved past is dropped instead of shrinking
    /// the list back to what it was.
    private func refresh() async {
        // A wider page is on the way and the answer it waits for owns the
        // list, so this one would only fight it.
        guard !isLoadingMore else { return }
        let requestedLimit = limit
        error = nil
        do {
            let page = try await SessionsClient(host: host).listPage(engine: engine, limit: requestedLimit)
            // The list moved on while this answer was on the way, so the
            // answer is stale and the widened rows stay on screen.
            guard !isLoadingMore, limit == requestedLimit else { return }
            sessions = page.sessions
            hasMore = page.hasMore
            limit = page.limit
        } catch {
            self.error = (error as? ChatClientError)?.localizedDescription ?? error.localizedDescription
        }
    }

    /// Widen the list:  the older threads are appended to what is on screen.
    ///
    /// The sidecar answers with the newest threads in one list, so a wider
    /// page holds every row already on screen and the older ones besides.
    private func loadMore() async {
        guard hasMore, !isLoadingMore else { return }
        guard let next = SessionsClient.SessionListLimit.next(after: limit) else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await SessionsClient(host: host).listPage(engine: engine, limit: next)
            // The merged rows are put back in newest-first order:  a thread
            // created between the first page and this one is new to the merge
            // and would otherwise land at the bottom of the list.
            sessions = AcpSessionInfo.newestFirst(page.merging(into: sessions ?? []))
            hasMore = page.hasMore
            limit = page.limit
        } catch {
            self.error = (error as? ChatClientError)?.localizedDescription ?? error.localizedDescription
        }
    }

    /// The row that says the list stops short, and the button that widens it.
    ///
    /// The sidecar says that older threads exist and never how many, so the
    /// row says how many are on screen and nothing more.
    private var loadMoreRow: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
            Text((sessions?.count ?? 0) == 1
                ? "Showing the newest 1 thread."
                : "Showing the newest \(sessions?.count ?? 0) threads.")
                .font(ClutchFont.caption)
                .foregroundStyle(.secondary)
            if SessionsClient.SessionListLimit.next(after: limit) != nil {
                Button("Load More") {
                    Task { await loadMore() }
                }
                .font(ClutchFont.captionStrong)
                .disabled(isLoadingMore)
            } else {
                // The sidecar caps a page, so there is nowhere wider to go.
                Text("Older threads are not listed.")
                    .font(ClutchFont.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, ClutchSpacing.tight)
    }

    private func load(_ session: AcpSessionInfo) async {
        loadingId = session.sessionId
        error = nil
        defer { loadingId = nil }
        do {
            let loaded = try await SessionsClient(host: host).load(
                sessionId: session.sessionId,
                cwd: session.cwd,
                engine: engine
            )
            onLoaded(session, loaded.chatId, loaded.remoteSessionId, loaded.cwd, loaded.history, loaded.contextControls)
            dismiss()
        } catch {
            self.error = (error as? ChatClientError)?.localizedDescription ?? error.localizedDescription
        }
    }
}

/// One item of the ledger:  a turn's header, or a row of that turn.
enum MacLedgerItem: Identifiable {
    case header(MacTranscriptModel.Turn)
    case row(MacTranscriptModel.Row)

    var id: String {
        switch self {
        case .header(let turn): return "turn-header-\(turn.id)"
        case .row(let row): return row.id
        }
    }
}

/// The header of one turn in the transcript.
///
/// It carries the time, the prompt, how long the turn took and what it
/// touched, so a reader can see the shape of a turn without opening it.
struct MacTurnHeader: View {
    let turn: MacTranscriptModel.Turn
    let isCollapsed: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onToggle) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(ClutchFont.sectionLabel)
                    .foregroundStyle(.tertiary)
                    .frame(width: 12, height: 16)
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .accessibilityLabel(isCollapsed ? "Expand Turn \(turn.number)" : "Collapse Turn \(turn.number)")
            Text(turn.summary)
                .font(ClutchFont.microStrong)
                .lineLimit(1)
            if let startedAt = turn.startedAt {
                Text(startedAt, style: .time)
                    .font(ClutchFont.micro)
                    .foregroundStyle(.tertiary)
            }
            if let duration = turn.duration {
                Text(MacTurnHeader.durationLabel(duration))
                    .font(ClutchFont.micro)
                    .foregroundStyle(.tertiary)
            }
            if turn.toolCount > 0 {
                Text("\(turn.toolCount) tool\(turn.toolCount == 1 ? "" : "s")")
                    .font(ClutchFont.micro)
                    .foregroundStyle(.tertiary)
            }
            if turn.fileCount > 0 {
                Text("\(turn.fileCount) file\(turn.fileCount == 1 ? "" : "s")")
                    .font(ClutchFont.micro)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    /// How long the turn took, in the words a reader uses.
    static func durationLabel(_ duration: TimeInterval) -> String {
        if duration < 1 { return "<1s" }
        if duration < 60 { return "\(Int(duration.rounded()))s" }
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return seconds == 0 ? "\(minutes)m" : "\(minutes)m \(seconds)s"
    }

    /// What VoiceOver reads for the header.
    private var accessibilitySummary: String {
        var parts = ["Turn \(turn.number)", turn.summary]
        if let startedAt = turn.startedAt {
            parts.append(startedAt.formatted(date: .omitted, time: .shortened))
        }
        if let duration = turn.duration {
            parts.append(MacTurnHeader.durationLabel(duration))
        }
        if turn.toolCount > 0 { parts.append("\(turn.toolCount) tool calls") }
        if turn.fileCount > 0 { parts.append("\(turn.fileCount) files") }
        return parts.joined(separator: ", ")
    }
}

/// Thread bubble and user prompt rows.
struct MacChatRow: View {
    var row: ChatView.Row
    var isMatch: Bool = false
    var previewTimestamp: String? = nil

    @State private var expanded = false
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        if let previewTimestamp {
            content.help(previewTimestamp)
        } else {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch row.kind {
        case .tool:
            toolCard
        case .toolGroup:
            toolGroupCard
        case .thought:
            thoughtRow
        case .live:
            liveRow
        case .failure:
            failureRow
        case .message:
            messageRow
        }
    }

    /// One tool call, as the card the thread surface uses.
    private var toolCard: some View {
        ThreadToolCard(
            name: row.text,
            status: row.toolStatus ?? "completed",
            depth: row.toolDepth,
            input: row.toolInput,
            output: row.toolOutput
        )
        .overlay(
            RoundedRectangle(cornerRadius: ClutchRadius.control)
                .stroke(isMatch ? Color.accentColor : Color.clear, lineWidth: 2)
        )
    }

    /// A run of tool calls, counted.
    ///
    /// The group carries the outcome of the last call in the run, so the
    /// reader sees whether the run worked without opening every call in it.
    /// The run opens in place:  the calls it stands for are listed under it,
    /// so a reader never has to leave the turn to read one of them.
    private var toolGroupCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            ThreadToolCard(
                name: row.text,
                status: row.toolStatus ?? "completed",
                depth: row.toolDepth,
                input: nil,
                output: row.toolOutput
            )
            .overlay(
                RoundedRectangle(cornerRadius: ClutchRadius.control)
                    .stroke(isMatch ? Color.accentColor : Color.clear, lineWidth: 2)
            )
            if !row.members.isEmpty {
                Button {
                    expanded.toggle()
                } label: {
                    Label(
                        expanded
                            ? "Hide The \(row.members.count) Calls"
                            : "Show The \(row.members.count) Calls",
                        systemImage: expanded ? "chevron.up" : "chevron.down"
                    )
                    .font(ClutchFont.caption)
                }
                .buttonStyle(.plain)
                .clutchFocusRing()
                .accessibilityLabel(
                    expanded
                        ? "Hide The \(row.members.count) Calls"
                        : "Show The \(row.members.count) Calls"
                )
                if expanded {
                    ForEach(row.members) { member in
                        ThreadToolCard(
                            name: member.text,
                            status: member.toolStatus ?? "completed",
                            depth: member.toolDepth,
                            input: member.toolInput,
                            output: member.toolOutput
                        )
                    }
                }
            }
        }
    }

    /// The engine's reasoning for the turn.
    private var thoughtRow: some View {
        HStack(alignment: .top, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(ClutchFont.sectionLabel)
                    .foregroundStyle(.tertiary)
                    .frame(width: 12, height: 16)
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .accessibilityLabel(expanded ? "Collapse Thinking" : "Expand Thinking")
            Text(row.text)
                .font(ClutchFont.caption)
                .foregroundColor(.secondary)
                .lineLimit(expanded ? nil : 3)
            Spacer(minLength: 48)
        }
    }

    /// The answer that is streaming right now.
    ///
    /// It is drawn like the answer it will become, so the reader does not
    /// have to learn a second shape for the same words.
    private var liveRow: some View {
        HStack(alignment: .bottom, spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                ClutchMarkdownText(text: row.text, font: ClutchFont.body)
                    // The answer that is streaming is still the agent's
                    // answer, so it says who is speaking as well.
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(row.messageRole.spokenSummary(of: ClutchMarkdownText.spokenText(for: row.text)))
                if row.text == "Working…" {
                    ProgressView()
                        .scaleEffect(0.6)
                        .frame(width: 16, height: 8, alignment: .leading)
                }
            }
            .padding(.horizontal, ClutchSpacing.base)
            .padding(.vertical, ClutchSpacing.snug)
            Spacer(minLength: ClutchSpacing.base)
        }
    }

    /// The turn failed, and says why.
    private var failureRow: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(ClutchFont.micro)
                .foregroundStyle(.red)
            Text(row.text)
                .font(ClutchFont.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
            Spacer(minLength: 48)
        }
    }

    /// A message of the thread.
    private var messageRow: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if !row.fromAgent { Spacer(minLength: 48) }
            if row.fromAgent, hovering || copied {
                copyButton
            }
            VStack(alignment: row.fromAgent ? .leading : .trailing, spacing: 3) {
                ClutchMarkdownText(text: row.text, font: ClutchFont.body)
                    .padding(.horizontal, ClutchSpacing.base)
                    .padding(.vertical, ClutchSpacing.snug)
                    .background(
                        row.fromAgent ? Color.clear : ClutchColor.accentWash,
                        in: RoundedRectangle(cornerRadius: ClutchRadius.bubble)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: ClutchRadius.bubble)
                            .stroke(isMatch ? Color.accentColor : Color.clear, lineWidth: 2)
                    )
                    // VoiceOver reads the bubble as one piece, with the
                    // role named first:  a message read on its own says
                    // nothing about who sent it.
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(row.messageRole.spokenSummary(of: ClutchMarkdownText.spokenText(for: row.text)))
                HStack(spacing: 6) {
                    if let date = row.date {
                        Text(date, style: .time)
                            .font(ClutchFont.micro)
                            .foregroundStyle(.tertiary)
                    }
                    if row.isCard {
                        Text("TOOL SUMMARY")
                            .font(ClutchFont.sectionLabel)
                            .foregroundColor(.secondary)
                    }
                }
            }
            if !row.fromAgent, hovering || copied {
                copyButton
            }
            if row.fromAgent { Spacer(minLength: 48) }
        }
        .onHover { hovering = $0 }
    }

    private var copyButton: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(row.text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(ClutchFont.micro)
                .foregroundStyle(copied ? Color.green : Color.secondary)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .clutchFocusRing()
        .accessibilityLabel(copied ? "Copied" : "Copy Message")
        .help(copied ? "Copied" : "Copy Message")
    }
}

struct MacChatSetupCard: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                // The size stays fixed on purpose:  the glyph is a
                // graphic, not text, and a glyph that scaled with
                // Dynamic Type would break the card layout.
                .font(.system(size: 36, weight: .regular))
                .foregroundStyle(.tint)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
    }
}

/// Last MiniMax Code thread per host, so a finished turn survives relaunch:
/// the sidecar only keeps turns in memory, and a fresh turn's only durable
/// id is the remote session id the `done` event carries.
enum MacMcodeStore {
    private static let key = "codes.clutch.mcode-remote.v1"

    struct Saved: Codable {
        var remoteId: String
        var cwd: String?
        /// The engine the thread belongs to.  Absent in records written before Muse
        /// Code existed: those are MiniMax Code.
        var engine: String?

        /// The engine id to resume with.
        var engineId: String { engine ?? "mcode" }
    }

    private static func map() -> [String: Saved] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Saved].self, from: data) else { return [:] }
        return decoded
    }

    static func load(for host: ClutchHost) -> Saved? {
        map()[host.id.uuidString]
    }

    static func save(remoteId: String, cwd: String?, engine: String = "mcode", for host: ClutchHost) {
        var current = map()
        current[host.id.uuidString] = Saved(remoteId: remoteId, cwd: cwd, engine: engine)
        if let data = try? JSONEncoder().encode(current) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func clear(for host: ClutchHost) {
        var current = map()
        current.removeValue(forKey: host.id.uuidString)
        if let data = try? JSONEncoder().encode(current) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Persisted chat engine, so relaunch returns to MiniMax Code with its
/// thread instead of dropping back to an empty DeepSeek tab.
enum MacEngineStore {
    private static let key = "codes.clutch.mac-engine.v1"

    static func save(_ engine: ChatEngine) {
        UserDefaults.standard.set(engine.rawValue, forKey: key)
    }

    static func load() -> ChatEngine? {
        guard let raw = UserDefaults.standard.string(forKey: key) else { return nil }
        return ChatEngine(rawValue: raw)
    }
}

/// The agent chat's engine, kept apart from the workspace's.
///
/// The two surfaces are separate conversations, so the engine the owner
/// picks for one is not the engine of the other: the agent chat runs on the
/// hosted engines, and writing its choice into the workspace's record would
/// silently move the workspace to another engine.
enum MacAgentEngineStore {
    private static let key = "codes.clutch.mac-agent-engine.v1"

    static func save(_ engine: ChatEngine) {
        UserDefaults.standard.set(engine.rawValue, forKey: key)
    }

    static func load() -> ChatEngine? {
        guard let raw = UserDefaults.standard.string(forKey: key) else { return nil }
        return ChatEngine(rawValue: raw)
    }
}
/// Local prompt persistence (see `LocalPrompt`).
enum MacChatStore {
    private static let key = "codes.clutch.mac-prompts.v1"
    private static let cap = 200

    static func loadPrompts() -> [LocalPrompt] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([LocalPrompt].self, from: data) else { return [] }
        return decoded
    }

    static func savePrompts(_ prompts: [LocalPrompt]) {
        let capped = Array(prompts.suffix(cap))
        if let data = try? JSONEncoder().encode(capped) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

private struct MacTranscriptScrollObserver: ViewModifier {
    @Binding var scrolling: Bool
    @Binding var nearEnd: Bool
    @Binding var followLatest: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting || phase == .decelerating || phase == .tracking {
                        scrolling = true
                    } else if phase == .idle, scrolling {
                        scrolling = false
                        followLatest = nearEnd
                    }
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY + 36 >= geometry.contentSize.height
                } action: { _, isNearEnd in
                    nearEnd = isNearEnd
                    if scrolling { followLatest = isNearEnd }
                }
        } else {
            content
        }
    }
}
