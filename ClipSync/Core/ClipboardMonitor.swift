import AppKit
import Combine

public enum ClipboardContent {
    case text(String)
    case image(data: Data, mimeType: String, thumbnailData: Data?)
    case unsupported
}

public final class ClipboardMonitor: ObservableObject {
    @Published public var lastChangeCount: Int = 0
    private var monitorTask: Task<Void, Never>?
    public var onClipboardChanged: ((ClipboardContent) -> Void)?
    
    private let pasteboard = NSPasteboard.general
    
    public init() {}
    
    public func startMonitoring(interval: TimeInterval = 1.0) {
        guard monitorTask == nil else { return } // Idempotent start
        
        lastChangeCount = pasteboard.changeCount
        
        monitorTask = Task { [weak self] in
            print("[ClipboardMonitor] Task loop started. Initial changeCount: \(self?.lastChangeCount ?? 0)")
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                await MainActor.run {
                    self?.checkForChanges()
                }
            }
            print("[ClipboardMonitor] Task loop cancelled")
        }
    }
    
    public func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }
    
    private func checkForChanges() {
        let currentCount = pasteboard.changeCount
        guard currentCount != lastChangeCount else { return }
        print("[ClipboardMonitor] Change detected! Old: \(lastChangeCount), New: \(currentCount)")
        lastChangeCount = currentCount
        
        if let content = readClipboard() {
            print("[ClipboardMonitor] Successfully read content")
            onClipboardChanged?(content)
        } else {
            print("[ClipboardMonitor] readClipboard returned nil or unsupported")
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
        case .image(let data, _, _):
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
