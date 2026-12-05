import XCTest
@testable import Clutch

/// Preset and Auto resolution, over catalog facts only.
///
/// A preset that invented a model, or picked one the owner hid on this
/// host, would send a turn somewhere the picker never offered.  These
/// tests pin the resolution to the visible catalog and to the owner's
/// remembered per-role choices.
final class RolePresetTests: XCTestCase {
    private func descriptor(
        models: [EngineModel],
        advertisedEfforts: [String] = ["low", "medium", "high"],
        available: Bool = true
    ) -> EngineDescriptor {
        EngineDescriptor(
            id: "deepseek",
            label: "DeepSeek",
            available: available,
            models: models,
            effortLevels: advertisedEfforts,
            effortConfigId: "reasoning_effort",
            modelConfigId: "model"
        )
    }

    private var models: [EngineModel] {
        [
            EngineModel(id: "small", label: "Small", value: "small", contextWindow: 32_000),
            EngineModel(id: "large", label: "Large", value: "large", contextWindow: 1_000_000),
            EngineModel(id: "mid", label: "Mid", value: "mid", contextWindow: 128_000),
        ]
    }

    func testPlanPicksTheLargestReportedContextAndNamesIt() {
        let resolved = RolePresetResolver.resolve(
            preset: .plan, descriptor: descriptor(models: models),
            visibleModels: models, remembered: nil
        )
        XCTAssertEqual(resolved.modelId, "large")
        XCTAssertEqual(resolved.effort, "high")
        XCTAssertTrue(resolved.explanation.contains("Large"))
        XCTAssertTrue(resolved.explanation.contains("largest reported context"))
    }

    func testImplementPicksTheFirstVisibleModel() {
        let resolved = RolePresetResolver.resolve(
            preset: .implement, descriptor: descriptor(models: models),
            visibleModels: models, remembered: nil
        )
        XCTAssertEqual(resolved.modelId, "small")
        XCTAssertEqual(resolved.effort, "medium")
    }

    func testOnlyVisibleModelsAreEligible() {
        // The large model is hidden on this host, so Auto must not pick it
        // even though it has the biggest context in the full catalog.
        let visible = Array(models.dropFirst(2))
        let resolved = RolePresetResolver.resolve(
            preset: .auto, descriptor: descriptor(models: models),
            visibleModels: visible, remembered: nil
        )
        XCTAssertEqual(resolved.modelId, "mid")
    }

    func testARememberedChoiceWinsWhileItStaysVisible() {
        let resolved = RolePresetResolver.resolve(
            preset: .review, descriptor: descriptor(models: models),
            visibleModels: models,
            remembered: RolePresetChoice(modelId: "mid", effort: "low")
        )
        XCTAssertEqual(resolved.modelId, "mid")
        XCTAssertEqual(resolved.effort, "low")
        XCTAssertTrue(resolved.explanation.contains("your saved review model"))
    }

    func testARememberedModelThatLeftFallsBackToTheCatalogRules() {
        let resolved = RolePresetResolver.resolve(
            preset: .plan, descriptor: descriptor(models: models),
            visibleModels: models,
            remembered: RolePresetChoice(modelId: "retired", effort: "low")
        )
        XCTAssertEqual(resolved.modelId, "large")
        XCTAssertEqual(resolved.effort, "low")
    }

    func testAutoNeverUsesARememberedChoice() {
        let resolved = RolePresetResolver.resolve(
            preset: .auto, descriptor: descriptor(models: models),
            visibleModels: models,
            remembered: RolePresetChoice(modelId: "small", effort: "low")
        )
        XCTAssertEqual(resolved.modelId, "large")
    }

    func testNoVisibleModelsLeavesTheModelChoiceToTheThreadOrEngine() {
        let resolved = RolePresetResolver.resolve(
            preset: .plan, descriptor: descriptor(models: []),
            visibleModels: [], remembered: nil
        )
        XCTAssertNil(resolved.modelId)
        XCTAssertTrue(resolved.canSend)
        XCTAssertTrue(resolved.explanation.contains("engine default"))
    }

    func testAdvertisedEffortIsIndependentFromTheNormalizedManualPicker() {
        let catalog = descriptor(models: models, advertisedEfforts: ["low", "medium"])
        XCTAssertTrue(catalog.effortLevels.contains("high"))
        XCTAssertEqual(catalog.advertisedEffortLevels, ["low", "medium"])
        let resolved = RolePresetResolver.resolve(
            preset: .plan, descriptor: catalog, visibleModels: models, remembered: nil
        )
        XCTAssertEqual(resolved.effort, "medium")
    }

    func testDecodedMuseCatalogKeepsAdvertisedChoicesSeparateFromPickerDefaults() throws {
        let payload = Data("""
        {
          "id": "muse", "label": "Muse Code", "available": true,
          "models": [
            {"id": "muse-wonder-1.0-contributor", "label": "Wonder", "value": "wonder"},
            {"id": "muse-spark-1.3-contributor", "label": "Spark", "value": "spark"}
          ],
          "effortLevels": ["low"], "effortConfigId": "thinkingEffort", "modelConfigId": "model"
        }
        """.utf8)
        let catalog = try JSONDecoder().decode(EngineDescriptor.self, from: payload)
        XCTAssertTrue(catalog.effortLevels.contains("high"))
        XCTAssertEqual(catalog.advertisedEffortLevels, ["low"])
        XCTAssertEqual(catalog.models.first?.id, "muse-spark-1.3-contributor")
        let resolved = RolePresetResolver.resolve(
            preset: .plan, descriptor: catalog, visibleModels: catalog.models, remembered: nil
        )
        XCTAssertEqual(resolved.modelId, "muse-wonder-1.0-contributor")
        XCTAssertEqual(resolved.effort, "low")
    }

    func testRememberedNilModelKeepsValidEffortForTextAndResolvesExplicitlyForImages() {
        let imageModel = EngineModel(id: "vision", label: "Vision", value: "vision", images: true)
        let visible = models + [imageModel]
        let catalog = descriptor(models: visible)
        let remembered = RolePresetChoice(modelId: nil, effort: "low")
        let text = RolePresetResolver.resolve(
            preset: .plan, descriptor: catalog, visibleModels: visible, remembered: remembered
        )
        XCTAssertTrue(text.canSend)
        XCTAssertNil(text.modelId)
        XCTAssertEqual(text.effort, "low")
        XCTAssertTrue(text.explanation.contains("thread’s model"))

        let withImages = RolePresetResolver.resolve(
            preset: .plan, descriptor: catalog, visibleModels: visible,
            remembered: remembered, requiresImages: true
        )
        XCTAssertTrue(withImages.canSend)
        XCTAssertEqual(withImages.modelId, "vision")
        XCTAssertEqual(withImages.effort, "low")
        XCTAssertTrue(withImages.explanation.contains("requests Vision"))
    }

    func testEffortOnlyChoiceStillLetsThePresetSelectAModel() {
        let resolved = RolePresetResolver.resolve(
            preset: .plan, descriptor: descriptor(models: models), visibleModels: models,
            remembered: RolePresetChoice(modelId: nil, effort: "low", keepSessionModel: false)
        )
        XCTAssertEqual(resolved.modelId, "large")
        XCTAssertEqual(resolved.effort, "low")
    }

    func testImagesExcludeHiddenUnadvertisedUnknownAndTextOnlyModels() {
        let vision = EngineModel(id: "vision", label: "Vision", value: "vision", images: true)
        let hidden = EngineModel(id: "hidden", label: "Hidden", value: "hidden", contextWindow: 1_000_000, images: true)
        let stale = EngineModel(id: "stale", label: "Stale", value: "stale", contextWindow: 1_000_000, images: true)
        let textOnly = EngineModel(id: "text", label: "Text", value: "text", contextWindow: 1_000_000, images: false)
        let unknown = models[1]
        let catalog = descriptor(models: [vision, hidden, textOnly, unknown])
        let visible = [stale, textOnly, unknown, vision]
        let remembered = RolePresetChoice(modelId: textOnly.id, effort: "low")

        let resolved = RolePresetResolver.resolve(
            preset: .plan, descriptor: catalog, visibleModels: visible, remembered: remembered,
            requiresImages: true
        )
        XCTAssertTrue(resolved.canSend)
        XCTAssertEqual(resolved.modelId, vision.id)

        let blocked = RolePresetResolver.resolve(
            preset: .plan, descriptor: catalog, visibleModels: Array(visible.dropLast()), remembered: remembered,
            requiresImages: true
        )
        XCTAssertFalse(blocked.canSend)
        XCTAssertNil(blocked.modelId)
        XCTAssertNil(blocked.effort)
    }

    func testAnExplicitlyUnavailableCatalogCannotSend() {
        let resolved = RolePresetResolver.resolve(
            preset: .auto, descriptor: descriptor(models: models, available: false),
            visibleModels: models, remembered: nil
        )
        XCTAssertFalse(resolved.canSend)
        XCTAssertNil(resolved.modelId)
        XCTAssertNil(resolved.effort)
    }

    func testTiesAndMissingContextUseCatalogOrder() {
        let catalogOrder = [
            EngineModel(id: "first", label: "First", value: "first"),
            EngineModel(id: "second", label: "Second", value: "second"),
        ]
        let resolved = RolePresetResolver.resolve(
            preset: .auto, descriptor: descriptor(models: catalogOrder),
            visibleModels: Array(catalogOrder.reversed()), remembered: nil
        )
        XCTAssertEqual(resolved.modelId, "first")
        XCTAssertTrue(resolved.explanation.contains("catalog order"))
    }

    func testEffortFallsToTheNearestAdvertisedRung() {
        XCTAssertEqual(RolePresetResolver.effort("high", advertised: ["low", "medium"]), "medium")
        XCTAssertEqual(RolePresetResolver.effort("minimal", advertised: ["medium", "high"]), "medium")
        XCTAssertNil(RolePresetResolver.effort("high", advertised: []))
    }

    func testPreferencesRememberPerHostEngineAndPreset() {
        var json = RolePresetPreferences.setting(
            RolePresetChoice(modelId: "large", effort: "high"),
            preset: .plan, engineID: "deepseek", hostKey: "host-a", preferencesJSON: nil
        )
        json = RolePresetPreferences.setting(
            RolePresetChoice(modelId: nil, effort: "low", keepSessionModel: false),
            preset: .implement, engineID: "deepseek", hostKey: "host-a", preferencesJSON: json
        )
        XCTAssertEqual(
            RolePresetPreferences.remembered(preset: .plan, engineID: "deepseek", hostKey: "host-a", preferencesJSON: json),
            RolePresetChoice(modelId: "large", effort: "high")
        )
        XCTAssertEqual(
            RolePresetPreferences.remembered(preset: .implement, engineID: "deepseek", hostKey: "host-a", preferencesJSON: json),
            RolePresetChoice(modelId: nil, effort: "low", keepSessionModel: false)
        )
        XCTAssertNil(RolePresetPreferences.remembered(preset: .plan, engineID: "deepseek", hostKey: "host-b", preferencesJSON: json))
        XCTAssertNil(RolePresetPreferences.remembered(preset: .auto, engineID: "deepseek", hostKey: "host-a", preferencesJSON: json))
    }
}
