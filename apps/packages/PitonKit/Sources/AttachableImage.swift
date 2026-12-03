import Foundation
import ImageIO
import UniformTypeIdentifiers

extension AttachableImage {
    /// `data` in a type the host takes, within its size limit. The bytes decide the type (a photo's listed type can be
    /// HEIC while the data handed over is JPEG); `type` only when they don't say. Another format converts: an opaque
    /// image (a photo) to JPEG, which stays small, one with transparency to PNG. An image over `limit` is scaled down
    /// until it fits, so a large camera photo still goes; one within it is kept at full size, and the agent resizes it
    /// as its settings say. Nil when it isn't an image, or can't be made to fit.
    public static func convert(_ data: Data, type: UTType? = nil, limit: Int = maxBytes) -> (
        mimeType: String, data: Data
    )? {
        let source = CGImageSourceCreateWithData(data as CFData, nil)
        let actual = source.flatMap { CGImageSourceGetType($0) }.flatMap { UTType($0 as String) } ?? type
        if let mime = actual?.preferredMIMEType, types.contains(mime), data.count <= limit { return (mime, data) }
        guard let source, let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let opaque: Bool =
            switch image.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: true
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: false
            @unknown default: false
            }
        let target: Encoding = opaque ? .jpeg : .png
        // Full size first; then the long edge shrinks by a quarter at a time until it fits.
        var edge = max(image.width, image.height)
        while edge >= 1 {
            let encoded =
                edge == max(image.width, image.height)
                ? encode(source: source, image: image, as: target)
                : encode(source: source, longEdge: edge, as: target)
            if let encoded, encoded.count <= limit { return (target.mime, encoded) }
            edge = edge * 3 / 4
        }
        return nil
    }

    private enum Encoding {
        case jpeg
        case png

        var type: UTType {
            switch self {
            case .jpeg: .jpeg
            case .png: .png
            }
        }

        var mime: String {
            switch self {
            case .jpeg: "image/jpeg"
            case .png: "image/png"
            }
        }

        var options: CFDictionary? {
            switch self {
            case .jpeg: [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
            case .png: nil
            }
        }
    }

    /// The image at full size, with its orientation and other properties kept.
    private static func encode(source: CGImageSource, image: CGImage, as encoding: Encoding) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, encoding.type.identifier as CFString, 1, nil)
        else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var options = properties
        if let extra = encoding.options as? [CFString: Any] { options.merge(extra) { $1 } }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// The image scaled so its long edge is `longEdge`, turned upright (its orientation applied, so none is needed).
    private static func encode(source: CGImageSource, longEdge: Int, as encoding: Encoding) -> Data? {
        let thumbnail: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longEdge,
        ]
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail as CFDictionary) else {
            return nil
        }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, encoding.type.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, scaled, encoding.options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }
}
