import AppKit
import Combine

public enum ClipboardContent: Sendable {
    case text(String, rtfData: Data? = nil)
    case image(data: Data, mimeType: String, thumbnailData: Data?)
    /// Larger than ClipSync stores. Unlike unsupported content, the user is told about it.
    case tooLarge
    case unsupported
}

@MainActor
public final class ClipboardMonitor: ObservableObject {
    @Published public var lastChangeCount: Int = 0
    private var monitorTask: Task<Void, Never>?
    private var processingTask: Task<Void, Never>?
    /// A change whose content has not appeared yet, with the number of checks left.
    private var emptyChange: (count: Int, checksLeft: Int)?
    public var onClipboardChanged: ((ClipboardContent) -> Void)?
    
    private let pasteboard: NSPasteboard
    
    public init(pasteboard: NSPasteboard? = nil) {
        self.pasteboard = pasteboard ?? BuildIsolation.pasteboard
    }
    
    public func startMonitoring(interval: TimeInterval = 0.25) {
        guard monitorTask == nil else { return } // Idempotent start
        
        lastChangeCount = pasteboard.changeCount
        
        monitorTask = Task { [weak self] in
            AppLogger.shared.info("Task loop started. Initial changeCount: \(self?.lastChangeCount ?? 0)", category: .clipboard)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                guard self.hasUnreadChange else { continue }
                // Apps clear the pasteboard before writing, so give them time to finish.
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                self.readChange()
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
    
    private var hasUnreadChange: Bool {
        pasteboard.changeCount != lastChangeCount || emptyChange != nil
    }

    private func readChange() {
        let currentCount = pasteboard.changeCount
        // ClipSync's own write, or a newer copy, replaces a change that is still empty.
        if let emptyChange, emptyChange.count != currentCount { self.emptyChange = nil }
        guard currentCount != lastChangeCount || emptyChange != nil else { return }
        lastChangeCount = currentCount

        let types = pasteboard.types ?? []
        guard !types.isEmpty else {
            let checksLeft = (emptyChange?.checksLeft ?? Self.emptyChangeChecks) - 1
            emptyChange = checksLeft > 0 ? (currentCount, checksLeft) : nil
            return
        }
        emptyChange = nil

        guard !ContentProcessor.isConcealed(types) else {
            AppLogger.shared.debug("Skipped content its app marked as private", category: .clipboard)
            return
        }

        let snapshot = ContentProcessor.captureClipboard(pasteboard)
        // Copies are handled in order, and a later one never cancels an earlier one.
        let previous = processingTask
        processingTask = Task { [weak self] in
            await previous?.value
            let content = await ContentProcessor.process(snapshot)
            guard !Task.isCancelled, let self else { return }
            self.onClipboardChanged?(content)
        }
    }

    private static let emptyChangeChecks = 8

    public func writeSecretToClipboard(_ text: String) {
        writeToClipboard(.text(text, rtfData: nil))
        pasteboard.setData(Data(), forType: ContentProcessor.concealedType)
        lastChangeCount = pasteboard.changeCount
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
        case .tooLarge, .unsupported:
            break
        }
        // Update change count so we don't trigger our own listener
        lastChangeCount = pasteboard.changeCount
        emptyChange = nil
    }
}
