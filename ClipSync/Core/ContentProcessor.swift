import AppKit
import ImageIO
import UniformTypeIdentifiers

public enum ClipboardImageFormat: Sendable, Equatable {
    case png
    case other
}

public struct ClipboardSnapshot: Sendable {
    let containsFileURLs: Bool
    let fileURLs: [URL]
    let imageData: Data?
    let imageFormat: ClipboardImageFormat?
    let text: String?
    let rtfData: Data?
}

public final class ContentProcessor {
    nonisolated private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "heic", "heif", "webp", "svg"
    ]
    nonisolated private static let maxFileReadSize: UInt64 = 20_000_000
    nonisolated static let maxInMemoryImageSize = 50_000_000
    nonisolated static let maxImageDimension = 16_384
    nonisolated static let maxDecodedPixelCount = 40_000_000

    /// NSPasteboard access stays on the main actor. The returned snapshot contains
    /// only value types and can safely be processed by a utility task.
    @MainActor
    public static func captureClipboard(_ pasteboard: NSPasteboard) -> ClipboardSnapshot {
        let containsFileURLs = pasteboard.types?.contains(.fileURL) ?? false
        let fileURLs = containsFileURLs
            ? (pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL] ?? [])
            : []

        let imageData: Data?
        let imageFormat: ClipboardImageFormat?
        if !containsFileURLs, let png = pasteboard.data(forType: .png) {
            imageData = png
            imageFormat = .png
        } else if !containsFileURLs, let tiff = pasteboard.data(forType: .tiff) {
            imageData = tiff
            imageFormat = .other
        } else {
            imageData = nil
            imageFormat = nil
        }

        return ClipboardSnapshot(
            containsFileURLs: containsFileURLs,
            fileURLs: fileURLs,
            imageData: imageData,
            imageFormat: imageFormat,
            text: pasteboard.string(forType: .string),
            rtfData: pasteboard.data(forType: .rtf) ?? pasteboard.data(forType: .rtfd)
        )
    }

    nonisolated public static func process(_ snapshot: ClipboardSnapshot) async -> ClipboardContent? {
        await Task.detached(priority: .utility) {
            processSnapshot(snapshot)
        }.value
    }

    nonisolated static func processSnapshot(_ snapshot: ClipboardSnapshot) -> ClipboardContent? {
        if snapshot.containsFileURLs, !snapshot.fileURLs.isEmpty {
            if snapshot.fileURLs.count == 1,
               isImageFile(snapshot.fileURLs[0]),
               let image = readImageFromFile(snapshot.fileURLs[0]) {
                return image
            }
            return .text(snapshot.fileURLs.map(\.path).joined(separator: "\n"), rtfData: nil)
        }

        if let imageData = snapshot.imageData,
           isSourceImageSizeAllowed(imageData.count),
           let imageFormat = snapshot.imageFormat,
           let (data, mimeType) = canonicalizeImage(imageData, format: imageFormat) {
            return .image(
                data: data,
                mimeType: mimeType,
                thumbnailData: generateThumbnail(from: data)
            )
        }

        if let text = snapshot.text {
            return .text(text, rtfData: snapshot.rtfData)
        }
        return .unsupported
    }

    nonisolated private static func isImageFile(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }

    nonisolated private static func readImageFromFile(_ url: URL) -> ClipboardContent? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize,
              fileSize >= 0,
              UInt64(fileSize) <= maxFileReadSize,
              let sourceData = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            return nil
        }

        let format: ClipboardImageFormat = url.pathExtension.lowercased() == "png" ? .png : .other
        guard let (data, mimeType) = canonicalizeImage(sourceData, format: format) else {
            return nil
        }
        return .image(
            data: data,
            mimeType: mimeType,
            thumbnailData: generateThumbnail(from: data)
        )
    }

    nonisolated public static func canonicalizeImage(
        _ data: Data,
        format: ClipboardImageFormat
    ) -> (Data, String)? {
        guard let source = validatedImageSource(data) else { return nil }
        switch format {
        case .png:
            return (data, "image/png")
        case .other:
            break
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, [
            kCGImageSourceShouldCache: false
        ] as CFDictionary),
              let encoded = encode(
                image,
                type: UTType.jpeg.identifier as CFString,
                properties: [kCGImageDestinationLossyCompressionQuality: 0.85]
              ),
              isSourceImageSizeAllowed(encoded.count) else { return nil }
        return (encoded, "image/jpeg")
    }

    nonisolated public static func generateThumbnail(from data: Data) -> Data? {
        guard let source = validatedImageSource(data),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
                kCGImageSourceShouldCacheImmediately: false
              ] as CFDictionary) else { return nil }
        return encode(
            image,
            type: UTType.jpeg.identifier as CFString,
            properties: [kCGImageDestinationLossyCompressionQuality: 0.7]
        )
    }

    nonisolated public static func generateThumbnailAsync(from data: Data) async -> Data? {
        await Task.detached(priority: .utility) {
            generateThumbnail(from: data)
        }.value
    }

    /// Validates decrypted cloud bytes before they can become durable clipboard data.
    /// A thumbnail is returned only when the bytes are a bounded, decodable image and
    /// their declared MIME type agrees with the format detected by ImageIO.
    nonisolated static func validateInboundImage(
        _ data: Data,
        mimeType: String?
    ) -> Data? {
        guard let declaredMIME = mimeType?.lowercased(),
              declaredMIME == "image/png" || declaredMIME == "image/jpeg",
              let source = validatedImageSource(data),
              let sourceType = CGImageSourceGetType(source),
              let detectedType = UTType(sourceType as String),
              detectedType.conforms(to: .image),
              detectedType.preferredMIMEType?.lowercased() == declaredMIME,
              CGImageSourceCreateImageAtIndex(source, 0, [
                  kCGImageSourceShouldCache: false
              ] as CFDictionary) != nil,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 256,
                  kCGImageSourceShouldCacheImmediately: false
              ] as CFDictionary) else {
            return nil
        }
        return encode(
            thumbnail,
            type: UTType.jpeg.identifier as CFString,
            properties: [kCGImageDestinationLossyCompressionQuality: 0.7]
        )
    }

    nonisolated static func validateInboundImageAsync(
        _ data: Data,
        mimeType: String?
    ) async -> Data? {
        await Task.detached(priority: .utility) {
            validateInboundImage(data, mimeType: mimeType)
        }.value
    }

    nonisolated private static func encode(
        _ image: CGImage,
        type: CFString,
        properties: [CFString: Any]
    ) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    nonisolated public static func canonicalBytes(for content: ClipboardContent) -> Data? {
        switch content {
        case .text(let string, _): return string.data(using: .utf8)
        case .image(let data, _, _): return data
        case .unsupported: return nil
        }
    }

    nonisolated public static func isWithinSizeLimit(_ content: ClipboardContent) -> Bool {
        switch content {
        case .text(let string, _): return string.utf8.count <= 5_000_000
        case .image(let data, _, _): return data.count <= 50_000_000
        case .unsupported: return false
        }
    }

    nonisolated static func isSourceImageSizeAllowed(_ byteCount: Int) -> Bool {
        byteCount >= 0 && byteCount <= maxInMemoryImageSize
    }

    nonisolated static func imageDimensionsAreAllowed(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, [
            kCGImageSourceShouldCache: false
        ] as CFDictionary) else { return false }
        return imageDimensionsAreAllowed(source)
    }

    nonisolated static func imageDimensionsAreAllowed(width: Int, height: Int) -> Bool {
        width > 0
            && height > 0
            && width <= maxImageDimension
            && height <= maxImageDimension
            && width <= maxDecodedPixelCount / height
    }

    nonisolated private static func validatedImageSource(_ data: Data) -> CGImageSource? {
        guard isSourceImageSizeAllowed(data.count),
              let source = CGImageSourceCreateWithData(data as CFData, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              imageDimensionsAreAllowed(source) else { return nil }
        return source
    }

    nonisolated private static func imageDimensionsAreAllowed(_ source: CGImageSource) -> Bool {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, [
            kCGImageSourceShouldCache: false
        ] as CFDictionary) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
            return false
        }
        return imageDimensionsAreAllowed(width: width, height: height)
    }
}
