import AppKit
import Combine

public enum ClipboardContent {
    case text(String)
    case image(data: Data, mimeType: String)
    case unsupported
}

public final class ClipboardMonitor: ObservableObject {
    @Published public var lastChangeCount: Int = 0
    private var timer: Timer?
    public var onClipboardChanged: ((ClipboardContent) -> Void)?
    
    private let pasteboard = NSPasteboard.general
    
    public init() {}
    
    public func startMonitoring(interval: TimeInterval = 1.0) {
        guard timer == nil else { return } // Idempotent start
        
        lastChangeCount = pasteboard.changeCount
        
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.checkForChanges()
        }
    }
    
    public func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }
    
    private func checkForChanges() {
        guard pasteboard.changeCount != lastChangeCount else { return }
        lastChangeCount = pasteboard.changeCount
        
        if let content = readClipboard() {
            onClipboardChanged?(content)
        }
    }
    
    public func readClipboard() -> ClipboardContent? {
        return ContentProcessor.processClipboard(pasteboard)
    }
    
    public func writeToClipboard(_ content: ClipboardContent) {
        pasteboard.clearContents()
        switch content {
        case .text(let string):
            pasteboard.setString(string, forType: .string)
        case .image(let data, _):
            if let image = NSImage(data: data) {
                pasteboard.writeObjects([image])
            }
        case .unsupported:
            break
        }
        // Update change count so we don't trigger our own listener
        lastChangeCount = pasteboard.changeCount
    }
}
