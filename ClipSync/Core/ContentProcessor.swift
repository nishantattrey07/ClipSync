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
                return .image(data: data, mimeType: mime)
            }
        } else if let pngData = pasteboard.data(forType: .png) {
            if let (data, mime) = canonicalizeImage(pngData, type: .png) {
                return .image(data: data, mimeType: mime)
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
    
    public static func canonicalBytes(for content: ClipboardContent) -> Data? {
        switch content {
        case .text(let str):
            return str.data(using: .utf8)
        case .image(let data, _):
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
        case .image(let data, _):
            // Limit image to 50MB
            return data.count <= 50_000_000
        case .unsupported:
            return false
        }
    }
}
