import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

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

/// A box's images: added in order (an upload shows until the host answers), limits checked before sending, removed one
/// at a time, following the host's list, and a refusal shown without losing what's attached.
@MainActor @Test func draftImagesFollowTheHost() async {
    var hosted: [DraftImage] = []
    var refuse = false
    let images = DraftImages(
        key: { "d1" }, target: .session(7),
        attach: { key, target, mimeType, data in
            if refuse { throw Connection.RequestError.refused("no") }
            hosted.append(DraftImage(id: "i\(hosted.count)", mimeType: mimeType, size: data.count))
            return try JSON.object([
                "key": .string(key), "text": .string(""), "target": target.json, "updated_at": .integer(1),
                "images": .array(
                    hosted.map {
                        .object([
                            "id": .string($0.id), "mime_type": .string($0.mimeType), "size": .integer(Int64($0.size)),
                        ])
                    }),
            ]).decode(Draft.self)
        },
        detach: { _, image in
            hosted.removeAll { $0.id == image }
            return nil
        })
    await images.add([("image/png", Data([1])), ("image/jpeg", Data([2, 3]))])
    #expect(images.attached.map(\.mimeType) == ["image/png", "image/jpeg"])
    #expect(images.uploading.isEmpty)
    await images.add([("image/png", Data(count: AttachableImage.maxBytes + 1))])
    #expect(images.problem != nil && images.count == 2, "too large: not sent")
    refuse = true
    await images.add([("image/png", Data([4]))])
    #expect(
        images.problem == .refused(DraftRefusal(message: "no")) && images.count == 2, "refused: what's attached stays")
    images.sent()
    #expect(images.problem == nil)
    await images.remove(images.attached[0])
    #expect(images.attached.isEmpty, "the host dropped the draft: nothing left")
    images.follow([DraftImage(id: "x", mimeType: "image/gif", size: 1)])
    #expect(images.attached.map(\.id) == ["x"])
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

/// The images row's selection by keyboard: ← → move it, ⇧← ⇧→ extend it, ⌘A takes all, and removing what's selected
/// leaves the image now in its place, or none.
@Test func imageSelectionMovesExtendsAndRemoves() throws {
    #expect(ImageSelection(count: 0) == nil)
    let first = try #require(ImageSelection(count: 4))
    #expect(first.range == 0...0)
    #expect(first.moved(by: -1, count: 4).range == 0...0, "stays inside")
    let second = first.moved(by: 1, count: 4)
    #expect(second.range == 1...1)
    let extended = second.extended(by: 1, count: 4).extended(by: 1, count: 4)
    #expect(extended.range == 1...3)
    #expect(extended.extended(by: -3, count: 4).range == 0...1, "back past the anchor")
    #expect(extended.moved(by: -1, count: 4).range == 1...1, "← collapses it onto its start, as in text")
    #expect(extended.moved(by: 1, count: 4).range == 3...3, "→ onto its end")
    // Removing 1...3 of 4 leaves image 0; removing 1...1 leaves the one now at 1.
    #expect(extended.afterRemoving(count: 4)?.range == 0...0)
    #expect(second.afterRemoving(count: 4)?.range == 1...1)
    #expect(try #require(ImageSelection.all(count: 4)).afterRemoving(count: 4) == nil, "none left: back to the text")
    #expect(extended.clamped(count: 2)?.range == 1...1)
    #expect(extended.clamped(count: 0) == nil)
}

@MainActor @Test func removingSeveralImages() async {
    var hosted = ["a", "b", "c"].map { DraftImage(id: $0, mimeType: "image/png", size: 1) }
    let images = DraftImages(
        key: { "d1" }, target: .session(7), attached: hosted,
        attach: { _, _, _, _ in throw Connection.RequestError.refused("no") },
        detach: { _, image in
            hosted.removeAll { $0.id == image }
            return try JSON.object([
                "key": .string("d1"), "text": .string("t"), "updated_at": .integer(1),
                "target": .object(["kind": .string("session"), "session": .integer(7)]),
                "images": .array(
                    hosted.map {
                        .object(["id": .string($0.id), "mime_type": .string($0.mimeType), "size": .integer(1)])
                    }),
            ]).decode(Draft.self)
        })
    await images.remove(Array(images.attached.prefix(2)))
    #expect(images.attached.map(\.id) == ["c"])
}

/// Every key on a selection of several: ⌫ and d both remove the whole range, ⇧→ extends past two, any other key ends
/// the selection and goes to the text.
@Test func imageKeysWorkOnTheWholeSelection() throws {
    let all = try #require(ImageSelection.all(count: 4))
    #expect(all.press(.remove, count: 4) == ImageKeyOutcome(selection: nil, action: .remove(0...3), handled: true))
    var selection = try #require(ImageSelection(count: 5))
    for _ in 0..<3 { selection = try #require(selection.press(.shiftRight, count: 5).selection) }
    #expect(selection.range == 0...3, "extends past two")
    let removed = selection.press(.remove, count: 5)
    #expect(removed.action == .remove(0...3))
    #expect(removed.selection?.range == 0...0, "the one left")
    #expect(selection.press(.escape, count: 5) == ImageKeyOutcome(selection: nil, action: nil, handled: true))
    #expect(selection.press(.other, count: 5) == ImageKeyOutcome(selection: nil, action: nil, handled: false))
}

/// Space opens the cursor's image in the viewer and keeps the selection, so closing the viewer comes back to it.
@Test func spacePreviewsTheCursorsImage() throws {
    let second = try #require(ImageSelection(count: 3)).moved(by: 1, count: 3)
    #expect(second.press(.preview, count: 3) == ImageKeyOutcome(selection: second, action: .preview(1), handled: true))
    let extended = second.extended(by: 1, count: 3)
    #expect(extended.press(.preview, count: 3).action == .preview(2), "the cursor's, in a selection of several")
    #expect(extended.press(.preview, count: 3).selection == extended)
}

/// An image's bytes decide its type: a JPEG listed as HEIC goes as JPEG, untouched; another format converts, an opaque
/// one to JPEG and one with transparency to PNG; what isn't an image is refused.
private func encoded(_ type: UTType, alpha: Bool, side: Int = 4, noise: Bool = false) throws -> Data {
    let context = try #require(
        CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        ))
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: alpha ? 0.5 : 1)
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    if noise, let pixels = context.data?.assumingMemoryBound(to: UInt8.self) {
        // Noise doesn't compress: the encoded image stays about as large as its pixels.
        var seed: UInt32 = 1
        for i in 0..<(context.bytesPerRow * side) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            pixels[i] = UInt8(truncatingIfNeeded: seed >> 24)
        }
    }
    let image = try #require(context.makeImage())
    let out = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return out as Data
}

@Test func imagesConvertByTheirBytes() throws {
    let jpeg = try encoded(.jpeg, alpha: false)
    let kept = try #require(AttachableImage.convert(jpeg, type: .heic))
    #expect(kept.mimeType == "image/jpeg" && kept.data == jpeg, "the bytes win over the listed type")
    let tiff = try encoded(.tiff, alpha: false)
    #expect(AttachableImage.convert(tiff)?.mimeType == "image/jpeg", "an opaque image converts to JPEG")
    let clear = try encoded(.tiff, alpha: true)
    #expect(AttachableImage.convert(clear)?.mimeType == "image/png", "transparency converts to PNG")
    #expect(AttachableImage.convert(Data("not an image".utf8)) == nil)
}

/// An image over the host's limit is scaled down until it fits, in its own type when the host takes it; one within the
/// limit is kept as it is.
@Test func imagesOverTheLimitAreScaledDown() throws {
    let png = try encoded(.png, alpha: false, side: 512, noise: true)
    let limit = png.count / 3
    let kept = try #require(AttachableImage.convert(png, limit: png.count))
    #expect(kept.data == png, "within the limit: untouched")
    let scaled = try #require(AttachableImage.convert(png, limit: limit))
    #expect(scaled.data.count <= limit)
    #expect(scaled.mimeType == "image/jpeg", "an opaque image goes as JPEG")
    let source = try #require(CGImageSourceCreateWithData(scaled.data as CFData, nil))
    let size = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    #expect((size[kCGImagePropertyPixelWidth] as? Int ?? 0) > 0)
    #expect(AttachableImage.convert(png, limit: 10) == nil, "one that can't fit is refused")
}
