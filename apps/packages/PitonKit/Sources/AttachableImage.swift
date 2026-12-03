import Foundation
import ImageIO
import UniformTypeIdentifiers

extension AttachableImage {
    /// `data` in a type the host takes. The bytes decide the type (a photo's listed type can be HEIC while the data
    /// handed over is JPEG); `type` only when they don't say. Another format converts: an opaque image (a photo) to
    /// JPEG, which stays small, one with transparency to PNG. Nil when it isn't an image.
    public static func convert(_ data: Data, type: UTType? = nil) -> (mimeType: String, data: Data)? {
        let source = CGImageSourceCreateWithData(data as CFData, nil)
        let actual = source.flatMap { CGImageSourceGetType($0) }.flatMap { UTType($0 as String) } ?? type
        if let mime = actual?.preferredMIMEType, types.contains(mime) { return (mime, data) }
        guard let source, let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let opaque: Bool =
            switch image.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: true
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: false
            @unknown default: false
            }
        let (target, mime) = opaque ? (UTType.jpeg, "image/jpeg") : (UTType.png, "image/png")
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, target.identifier as CFString, 1, nil) else {
            return nil
        }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
        CGImageDestinationAddImage(destination, image, opaque ? options : nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (mime, out as Data)
    }
}
