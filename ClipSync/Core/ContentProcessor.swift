import AppKit
import UniformTypeIdentifiers

public final class ContentProcessor {
    public static func processClipboard(_ pasteboard: NSPasteboard) -> ClipboardContent? {
        if let string = pasteboard.string(forType: .string) {
            return .text(string)
        }
        
        // Handle images (macOS screenshot places TIFF on clipboard)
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
        
        return .unsupported
    }
    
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
        let thumbnail = NSImage(size: newSize)
        
        thumbnail.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: newSize), from: .zero, operation: .copy, fraction: 1.0)
        thumbnail.unlockFocus()
        
        guard let tiffData = thumbnail.tiffRepresentation,
              let bitmapRep = NSBitmapImageRep(data: tiffData) else {
            return nil
        }
        return bitmapRep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }
    
    public static func canonicalBytes(for content: ClipboardContent) -> Data? {
        switch content {
        case .text(let str):
            return str.data(using: .utf8)
        case .image(let data, _, _):
            return data
        case .unsupported:
            return nil
        }
    }
    
    public static func isWithinSizeLimit(_ content: ClipboardContent) -> Bool {
        switch content {
        case .text(let str):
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
