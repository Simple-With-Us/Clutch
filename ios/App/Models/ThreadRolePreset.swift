import Foundation

/// The model and effort a role prefers on this host and engine.
public enum ThreadRolePreset: String, CaseIterable, Identifiable, Sendable {
    case plan
    case implement
    case review
    case auto

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .plan: return "Plan"
        case .implement: return "Implement"
        case .review: return "Review"
        case .auto: return "Auto"
        }
    }

    /// The effort the preset asks for before the owner overrides it.
    public var preferredEffort: String {
        switch self {
        case .plan, .review: return "high"
        case .implement, .auto: return "medium"
        }
    }

    /// Whether the preset remembers manual overrides per host and engine.
    ///
    /// Auto has nothing to remember: a remembered answer would go stale
    /// the moment the catalog changed, and Auto exists to read the catalog
    /// as it stands now.
    public var remembersOverrides: Bool { self != .auto }
}

/// The model and effort a preset resolved to, with the reason it can show.
public struct RolePresetResolution: Equatable, Sendable {
    /// The requested model, or nil to leave the model choice to the thread or engine.
    public var modelId: String?
    /// The requested effort, or nil to leave it to the thread or engine.
    public var effort: String?
    public var explanation: String
    /// Whether the preset can be used for the requested turn.
    public var canSend: Bool

    public init(modelId: String?, effort: String?, explanation: String, canSend: Bool = true) {
        self.modelId = modelId
        self.effort = effort
        self.explanation = explanation
        self.canSend = canSend
    }
}

/// Pure preset and Auto resolution over one engine's advertised catalog.
///
/// The rules use only facts the catalog published: catalog order, reported
/// context windows, the advertised effort ladder, and the owner's own
/// model-visibility choices for the host.  A remembered model that left
/// the eligible set falls back to the catalog rules.  Text can defer model
/// choice to the thread or engine.  Images require an explicit eligible model.
public enum RolePresetResolver {
    /// Canonical effort ladder, ascending, for "nearest available" picks.
    private static let effortLadder = ["minimal", "low", "medium", "high", "xhigh", "max"]

    public static func resolve(
        preset: ThreadRolePreset,
        descriptor: EngineDescriptor?,
        visibleModels: [EngineModel],
        remembered: RolePresetChoice?,
        requiresImages: Bool = false
    ) -> RolePresetResolution {
        guard descriptor?.available != false else {
            return RolePresetResolution(
                modelId: nil, effort: nil,
                explanation: "\(preset.label): this coding tool is unavailable on this host.",
                canSend: false
            )
        }
        let efforts = descriptor?.advertisedEffortLevels ?? []
        let savedChoice = preset.remembersOverrides ? remembered : nil
        let savedEffort = savedChoice?.effort.flatMap { efforts.contains($0) ? $0 : nil }
        let resolvedEffort = savedEffort ?? effort(preset.preferredEffort, advertised: efforts)
        let visibleIDs = Set(visibleModels.map(\.id))
        let eligibleByID = Dictionary(
            (descriptor?.models ?? [])
                .filter { visibleIDs.contains($0.id) && (!requiresImages || $0.images == true) }
                .map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let eligible = descriptor?.advertisedModelIDs.compactMap { eligibleByID[$0] } ?? []

        if requiresImages, eligible.isEmpty {
            return RolePresetResolution(
                modelId: nil, effort: nil,
                explanation: "\(preset.label): no visible model on this host advertises image support.",
                canSend: false
            )
        }
        if let savedChoice {
            let keepsSessionModel = savedChoice.keepSessionModel ?? (savedChoice.modelId == nil)
            if keepsSessionModel, !requiresImages {
                return RolePresetResolution(
                    modelId: nil, effort: resolvedEffort,
                    explanation: "\(preset.label): keeps the thread’s model or uses the engine default."
                )
            }
            if !keepsSessionModel, let rememberedID = savedChoice.modelId,
               let model = eligible.first(where: { $0.id == rememberedID }) {
                return RolePresetResolution(
                    modelId: model.id,
                    effort: resolvedEffort,
                    explanation: "\(preset.label) requests \(model.displayLabel), your saved \(preset.label.lowercased()) model on this host."
                )
            }
        }
        guard let model = autoModel(preset: preset, visibleModels: eligible) else {
            return RolePresetResolution(
                modelId: nil, effort: resolvedEffort,
                explanation: "\(preset.label): no eligible models available.\u{00A0} Keeps the thread’s model or uses the engine default."
            )
        }
        let reason: String
        switch preset {
        case .implement:
            reason = "first eligible model in catalog order"
        case .plan, .review, .auto:
            if let context = model.contextSummary {
                reason = "largest reported context (\(context)), with ties resolved in catalog order"
            } else {
                reason = "first eligible model in catalog order"
            }
        }
        return RolePresetResolution(
            modelId: model.id,
            effort: resolvedEffort,
            explanation: "\(preset.label) requests \(model.displayLabel) (\(reason))."
        )
    }

    /// The model the catalog rules pick, before any remembered override.
    private static func autoModel(preset: ThreadRolePreset, visibleModels: [EngineModel]) -> EngineModel? {
        guard !visibleModels.isEmpty else { return nil }
        if preset == .implement { return visibleModels.first }
        // Largest reported context wins; ties and unreported sizes keep
        // catalog order, so the pick is stable across identical catalogs.
        var best = visibleModels[0]
        for candidate in visibleModels.dropFirst() {
            if (candidate.contextWindow ?? 0) > (best.contextWindow ?? 0) {
                best = candidate
            }
        }
        return best
    }

    /// The preferred effort when advertised, else the nearest rung below
    /// it, else the lowest advertised rung.  Nil when the engine
    /// advertises no ladder, which keeps the engine default.
    static func effort(_ preferred: String?, advertised: [String]) -> String? {
        guard let preferred, !advertised.isEmpty else { return nil }
        if advertised.contains(preferred) { return preferred }
        guard let preferredRung = effortLadder.firstIndex(of: preferred) else {
            return advertised.first
        }
        let below = advertised
            .compactMap { level in effortLadder.firstIndex(of: level).map { (level, $0) } }
            .filter { $0.1 < preferredRung }
            .max { $0.1 < $1.1 }
        if let below { return below.0 }
        return advertised.min {
            (effortLadder.firstIndex(of: $0) ?? .max) < (effortLadder.firstIndex(of: $1) ?? .max)
        } ?? advertised.first
    }
}

/// One remembered preset choice: the model and effort the owner last ran
/// under that preset on one host and engine.
public struct RolePresetChoice: Codable, Equatable, Sendable {
    public var modelId: String?
    public var effort: String?
    /// Nil falls back to the original meaning of modelId in saved choices.
    public var keepSessionModel: Bool?

    public init(modelId: String?, effort: String?, keepSessionModel: Bool? = nil) {
        self.modelId = modelId
        self.effort = effort
        self.keepSessionModel = keepSessionModel
    }
}

/// Per-host preset memory stored on this device, in the same JSON shape as
/// the other native per-host preferences.
public enum RolePresetPreferences {
    public static let storageKey = "rolePresetPreferences"

    private struct Store: Codable {
        var hosts: [String: [String: [String: RolePresetChoice]]] = [:]
    }

    public static func remembered(
        preset: ThreadRolePreset,
        engineID: String,
        hostKey: String,
        preferencesJSON: String?
    ) -> RolePresetChoice? {
        guard preset.remembersOverrides else { return nil }
        return decode(preferencesJSON)?.hosts[hostKey]?[engineID]?[preset.rawValue]
    }

    /// Remember the owner's override and return the new JSON.
    ///
    /// Choices for models a host no longer advertises are kept, matching
    /// the visibility preferences: a host that comes back with its catalog
    /// restored finds its preset the way the owner left it.
    public static func setting(
        _ choice: RolePresetChoice,
        preset: ThreadRolePreset,
        engineID: String,
        hostKey: String,
        preferencesJSON: String?
    ) -> String {
        guard preset.remembersOverrides else { return preferencesJSON ?? "{}" }
        var store = decode(preferencesJSON) ?? Store()
        store.hosts[hostKey, default: [:]][engineID, default: [:]][preset.rawValue] = choice
        return encode(store) ?? preferencesJSON ?? "{}"
    }

    static func updating(
        preset: ThreadRolePreset,
        engineID: String,
        hostKey: String,
        preferencesJSON: String,
        _ edit: (inout RolePresetChoice) -> Void
    ) -> String {
        var choice = remembered(preset: preset, engineID: engineID, hostKey: hostKey, preferencesJSON: preferencesJSON)
            ?? RolePresetChoice(modelId: nil, effort: nil, keepSessionModel: false)
        edit(&choice)
        return setting(choice, preset: preset, engineID: engineID, hostKey: hostKey, preferencesJSON: preferencesJSON)
    }

    static func resolve(
        _ preset: ThreadRolePreset?,
        descriptor: EngineDescriptor?,
        engineID: String,
        hostKey: String,
        preferencesJSON: String,
        visibilityJSON: String,
        requiresImages: Bool
    ) -> RolePresetResolution? {
        guard let preset else { return nil }
        let visible = ModelVisibilityPreferences.visibleModels(
            all: descriptor?.models ?? [], engineID: engineID, hostKey: hostKey, preferencesJSON: visibilityJSON
        )
        return RolePresetResolver.resolve(
            preset: preset, descriptor: descriptor, visibleModels: visible,
            remembered: remembered(preset: preset, engineID: engineID, hostKey: hostKey, preferencesJSON: preferencesJSON),
            requiresImages: requiresImages
        )
    }

    private static func decode(_ json: String?) -> Store? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Store.self, from: data)
    }

    private static func encode(_ store: Store) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(store) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
