import AppKit
import UniformTypeIdentifiers

public final class ContentProcessor {
    
    /// Image file extensions we recognize when reading file URLs from clipboard
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "heic", "heif", "webp", "svg"
    ]
    
    /// Maximum file size we'll attempt to read from disk (20 MB)
    private static let maxFileReadSize: UInt64 = 20_000_000
    
    public static func processClipboard(_ pasteboard: NSPasteboard) -> ClipboardContent? {
        let hasFileURL = pasteboard.types?.contains(.fileURL) ?? false
        
        // ── 1. File URL present → Finder copy ──
        // When you copy a file in Finder, macOS places both a file URL and a string
        // (the filename) on the clipboard. We must handle file URLs FIRST to avoid
        // capturing filenames as plain text.
        if hasFileURL {
            if let urls = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL], !urls.isEmpty {
                
                // Single image file → read actual image data from disk
                if urls.count == 1, isImageFile(urls[0]) {
                    if let imageContent = readImageFromFile(urls[0]) {
                        return imageContent
                    }
                }
                
                // If it's multiple files or a non-image file, return their paths as text
                // instead of falling through to the default plain text (which is just the filename).
                let paths = urls.map { $0.path }.joined(separator: "\n")
                return .text(paths, rtfData: nil)
            }
        }
        
        // ── 2. No file URL → check for raw image data (screenshots, in-app copies) ──
        // Screenshots and "Copy Image" in browsers put TIFF/PNG directly on the clipboard
        // without a file URL. We check this BEFORE string because some apps also put a
        // text description alongside image data.
        if !hasFileURL {
            if let tiffData = pasteboard.data(forType: .tiff) {
                if let (data, mime) = canonicalizeImage(tiffData, type: .tiff) {
                    let thumbnail = generateThumbnail(from: data)
                    return .image(data: data, mimeType: mime, thumbnailData: thumbnail)
                }
            } else if let pngData = pasteboard.data(forType: .png) {
                if let (data, mime) = canonicalizeImage(pngData, type: .png) {
                    let thumbnail = generateThumbnail(from: data)
                    return .image(data: data, mimeType: mime, thumbnailData: thumbnail)
                }
            }
        }
        
        // ── 3. Fall back to plain text ──
        if let string = pasteboard.string(forType: .string) {
            let rtfData = pasteboard.data(forType: .rtf) ?? pasteboard.data(forType: .rtfd)
            return .text(string, rtfData: rtfData)
        }
        
        return .unsupported
    }
    
    // MARK: - File URL Helpers
    
    /// Check if a URL points to a recognized image file
    private static func isImageFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }
    
    /// Read image data from a file URL, respecting size limits
    private static func readImageFromFile(_ url: URL) -> ClipboardContent? {
        // Check file size before reading
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? UInt64,
              fileSize <= maxFileReadSize else {
            AppLogger.shared.warning("Image file too large or unreadable: \(url.lastPathComponent)", category: .clipboard)
            return nil
        }
        
        // Use NSImage to handle all macOS-supported image formats
        // (PNG, JPEG, TIFF, HEIC, WebP, etc.)
        guard let image = NSImage(contentsOf: url),
              let tiffData = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiffData) else {
            AppLogger.shared.warning("Could not load image: \(url.lastPathComponent)", category: .clipboard)
            return nil
        }
        
        let ext = url.pathExtension.lowercased()
        let isPNG = (ext == "png")
        
        if isPNG {
            if let pngData = rep.representation(using: .png, properties: [:]) {
                let thumbnail = generateThumbnail(from: pngData)
                return .image(data: pngData, mimeType: "image/png", thumbnailData: thumbnail)
            }
        } else {
            if let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
                let thumbnail = generateThumbnail(from: jpegData)
                return .image(data: jpegData, mimeType: "image/jpeg", thumbnailData: thumbnail)
            }
        }
        
        return nil
    }
    
    // MARK: - Image Processing
    
    public static func canonicalizeImage(_ data: Data, type: NSBitmapImageRep.FileType) -> (Data, String)? {
        guard let rep = NSBitmapImageRep(data: data) else { return nil }
        
        if type == .png {
            return (data, "image/png")
        }
        
        // Convert other image formats to JPEG at 85% quality to save space
        if let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            return (jpegData, "image/jpeg")
        }
        
        return nil
    }
    
    public static func generateThumbnail(from data: Data) -> Data? {
        guard let image = NSImage(data: data) else { return nil }
        
        let targetSize = NSSize(width: 256, height: 256)
        let ratio = min(targetSize.width / image.size.width, targetSize.height / image.size.height)
        
        if ratio >= 1.0 { return data }
        
        let newSize = NSSize(width: image.size.width * ratio, height: image.size.height * ratio)
        
        // Use modern drawing handler instead of deprecated lockFocus/unlockFocus.
        // This is thread-safe and works off the main thread.
        let thumbnail = NSImage(size: newSize, flipped: false) { drawRect in
            image.draw(in: drawRect, from: .zero, operation: .copy, fraction: 1.0)
            return true
        }
        
        guard let tiffData = thumbnail.tiffRepresentation,
              let bitmapRep = NSBitmapImageRep(data: tiffData) else {
            return nil
        }
        return bitmapRep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }
    
    // MARK: - Utilities
    
    public static func canonicalBytes(for content: ClipboardContent) -> Data? {
        switch content {
        case .text(let str, _):
            return str.data(using: .utf8)
        case .image(let data, _, _):
            return data
        case .unsupported:
            return nil
        }
    }
    
    public static func isWithinSizeLimit(_ content: ClipboardContent) -> Bool {
        switch content {
        case .text(let str, _):
            // Limit text to 5MB
            return str.utf8.count <= 5_000_000
        case .image(let data, _, _):
            // Limit image to 50MB
            return data.count <= 50_000_000
        case .unsupported:
            return false
        }
    }
}
