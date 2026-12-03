import Foundation
import Testing

@testable import PitonKit

/// A model list as `models.list` replies: a level a newer pi adds is dropped, not a failure.
@Test func decodesAModelList() throws {
    let list = try JSON.object([
        "models": .array([
            .object([
                "provider": .string("faux"), "id": .string("faux-1"), "name": .string("Faux 1"),
                "thinking": .array([.string("off")]),
            ]),
            .object([
                "provider": .string("faux"), "id": .string("faux-2"), "name": .string("Faux 2"),
                "thinking": .array([.string("off"), .string("low"), .string("high"), .string("future")]),
            ]),
        ]),
        "default": .object([
            "model": .object(["provider": .string("faux"), "id": .string("faux-1")]), "thinking": .string("off"),
        ]),
    ]).decode(ModelList.self)
    #expect(list.models.map(\.id) == ["faux-1", "faux-2"])
    #expect(list.models[1].thinking == [.off, .low, .high])
    #expect(!list.models[0].reasons && list.models[1].reasons)
    #expect(list.defaults.model == ModelRef(provider: "faux", id: "faux-1"))
    let none = try JSON.object([
        "models": .array([]), "default": .object(["model": .null, "thinking": .string("medium")]),
    ]).decode(ModelList.self)
    #expect(none.defaults.model == nil && none.defaults.thinking == .medium)
}

/// The creation screen's status for every step: starting the agent and sending it the prompt read as one.
@Test func everyStepHasItsStatus() {
    #expect(
        SessionStep.allCases.map(\.status) == [
            "Generating title\u{2026}", "Preparing the worker\u{2026}", "Starting the agent\u{2026}",
            "Starting the agent\u{2026}",
        ])
}

/// What a session launches with: the choice over pi's defaults, the level within what the model supports, as pi clamps
/// it (up to the nearest supported level, else down).
@Test func theEffectiveChoiceFollowsTheModel() {
    let plain = ModelOption(provider: "faux", id: "faux-1", name: "Faux 1", thinking: [.off])
    let reasons = ModelOption(provider: "faux", id: "faux-2", name: "Faux 2", thinking: [.off, .low, .medium, .high])
    let list = ModelList(models: [plain, reasons], defaults: .init(model: reasons.ref, thinking: .medium))
    #expect(list.effective(.defaults) == (reasons, .medium))
    #expect(list.effective(ModelChoice(thinking: .high)) == (reasons, .high))
    #expect(list.effective(ModelChoice(model: plain.ref)) == (plain, .off), "a plain model doesn't think")
    #expect(list.effective(ModelChoice(thinking: .minimal)).thinking == .low, "up to the nearest supported level")
    #expect(list.effective(ModelChoice(thinking: .max)).thinking == .high, "else down")
    #expect(list.effective(ModelChoice(model: ModelRef(provider: "gone", id: "x"))).model == nil)
}
