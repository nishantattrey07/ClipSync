import AppKit
import Combine

public enum ClipboardContent: Sendable {
    case text(String, rtfData: Data? = nil)
    case image(data: Data, mimeType: String, thumbnailData: Data?)
    case unsupported
}

@MainActor
public final class ClipboardMonitor: ObservableObject {
    @Published public var lastChangeCount: Int = 0
    private var monitorTask: Task<Void, Never>?
    private var processingTask: Task<Void, Never>?
    public var onClipboardChanged: ((ClipboardContent) -> Void)?
    
    private let pasteboard: NSPasteboard
    
    public init(pasteboard: NSPasteboard? = nil) {
        self.pasteboard = pasteboard ?? BuildIsolation.pasteboard
    }
    
    public func startMonitoring(interval: TimeInterval = 1.0) {
        guard monitorTask == nil else { return } // Idempotent start
        
        lastChangeCount = pasteboard.changeCount
        
        monitorTask = Task { [weak self] in
            AppLogger.shared.info("Task loop started. Initial changeCount: \(self?.lastChangeCount ?? 0)", category: .clipboard)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                await MainActor.run {
                    self?.checkForChanges()
                }
            }
            AppLogger.shared.info("Task loop cancelled", category: .clipboard)
        }
    }
    
    public func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
        processingTask?.cancel()
        processingTask = nil
    }
    
    private func checkForChanges() {
        let currentCount = pasteboard.changeCount
        guard currentCount != lastChangeCount else { return }
        AppLogger.shared.debug("Change detected! Old: \(lastChangeCount), New: \(currentCount)", category: .clipboard)
        lastChangeCount = currentCount

        guard !ContentProcessor.isConcealed(pasteboard.types ?? []) else {
            AppLogger.shared.debug("Skipped content its app marked as private", category: .clipboard)
            return
        }

        let snapshot = ContentProcessor.captureClipboard(pasteboard)
        processingTask?.cancel()
        processingTask = Task { [weak self] in
            let content = await ContentProcessor.process(snapshot)
            guard !Task.isCancelled, let self else { return }
            if let content {
                AppLogger.shared.debug("Successfully processed clipboard content", category: .clipboard)
                self.onClipboardChanged?(content)
            } else {
                AppLogger.shared.debug("Clipboard content was unsupported", category: .clipboard)
            }
            self.processingTask = nil
        }
    }
    
    public func writeToClipboard(_ content: ClipboardContent) {
        pasteboard.clearContents()
        switch content {
        case .text(let string, let rtfData):
            if let rtf = rtfData {
                pasteboard.setData(rtf, forType: .rtf)
                pasteboard.setString(string, forType: .string)
            } else {
                pasteboard.setString(string, forType: .string)
            }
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
