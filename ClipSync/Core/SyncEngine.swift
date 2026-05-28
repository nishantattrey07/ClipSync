import Foundation
import Combine
import CryptoKit

@MainActor
public final class SyncEngine: ObservableObject {
    public enum SyncStatus {
        case idle
        case sending
        case receiving
        case error(String)
    }
    
    @Published public var syncStatus: SyncStatus = .idle
    @Published public var lastSyncedItem: ClipboardItemRecord?
    @Published public var activeItemId: UUID?
    
    public var onLocalItemCopied: ((LocalClipboardItem) -> Void)?
    
    private let clipboardMonitor = ClipboardMonitor()
    private let realtimeManager = RealtimeManager()
    private let catchUpManager = CatchUpManager()
    
    private var lastOutboundHash: String?
    private var lastInboundHash: String?
    private var suppressUntil: Date?
    private var debounceTask: Task<Void, Never>?
    private var isRunning = false
    
    public init() {
        clipboardMonitor.onClipboardChanged = { [weak self] content in
            self?.handleClipboardChange(content)
        }
        
        realtimeManager.onItemReceived = { [weak self] item in
            Task { @MainActor in
                await self?.handleIncomingItem(item)
            }
        }
    }
    
    public func start() {
        guard !isRunning else { return } // Idempotent start
        isRunning = true
        
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        let channelIdStr = derivedKeys.channelId
        
        clipboardMonitor.startMonitoring()
        Task {
            do {
                try await realtimeManager.subscribe(channelId: channelIdStr)
                
                // Do a catch up
                let deviceId = Preferences.shared.deviceId
                let missedItems = try await catchUpManager.catchUp(channelId: channelIdStr, deviceId: deviceId)
                
                // For a true catch up, we would loop through and write the latest text to the clipboard.
                // For now, let's just populate the UI history.
                var historyItems: [HistoryItem] = []
                for item in missedItems {
                    var preview = item.kind == "text" ? "Encrypted Text" : "Encrypted Image"
                    
                    var rawText: String? = nil
                    var imageUrl: String? = item.imageUrl
                    
                    if item.kind == "text", let ciphertext = item.ciphertext,
                       let encryptedData = Data(base64Encoded: ciphertext),
                       let decryptedData = try? Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey),
                       let decryptedText = String(data: decryptedData, encoding: .utf8) {
                        preview = decryptedText.count > 100 ? String(decryptedText.prefix(100)) + "..." : decryptedText
                        rawText = decryptedText
                    }
                    
                    let histItem = HistoryItem(
                        id: item.id,
                        kind: item.kind,
                        preview: preview,
                        rawText: rawText,
                        rawData: nil,
                        imageUrl: imageUrl,
                        sourceDevice: item.deviceId,
                        timestamp: item.createdAt,
                        isFromThisDevice: item.deviceId == deviceId
                    )
                    historyItems.append(histItem)
                }
                
                await MainActor.run {
                    var existing = AppState.shared.history
                    let newIds = Set(historyItems.map { $0.id })
                    existing.removeAll { newIds.contains($0.id) }
                    existing.append(contentsOf: historyItems)
                    AppState.shared.history = existing.sorted { $0.timestamp > $1.timestamp }
                }
                
            } catch {
                syncStatus = .error(error.localizedDescription)
            }
        }
    }
    
    public func stop() {
        isRunning = false
        clipboardMonitor.stopMonitoring()
        Task {
            await realtimeManager.unsubscribe()
        }
    }
    
    private func handleClipboardChange(_ content: ClipboardContent) {
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms debounce
            guard !Task.isCancelled else { return }
            
            await processOutbound(content)
        }
    }
    
    private func processOutbound(_ content: ClipboardContent) async {
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        
        guard ContentProcessor.isWithinSizeLimit(content) else {
            syncStatus = .error("Content too large to sync")
            return
        }
        
        guard let canonicalBytes = ContentProcessor.canonicalBytes(for: content) else { return }
        
        let contentHash = Encryption.contentHash(canonicalBytes, using: derivedKeys.hmacKey)
        
        if let suppress = suppressUntil, suppress > Date() {
            return
        }
        
        if contentHash == lastOutboundHash || contentHash == lastInboundHash {
            return
        }
        
        lastOutboundHash = contentHash
        
        let itemId = UUID()
        self.activeItemId = itemId
        let deviceId = Preferences.shared.deviceId
        
        let kindStr: String
        let previewStr: String
        var rawData: Data? = nil
        var mimeType: String? = nil
        
        switch content {
        case .text(let text):
            kindStr = "text"
            previewStr = text.count > 100 ? String(text.prefix(100)) + "..." : text
            rawData = text.data(using: .utf8)
        case .image(let data, let mime):
            kindStr = "image"
            previewStr = "Copied Image"
            rawData = data
            mimeType = mime
        case .unsupported:
            return
        }
        
        let localItem = LocalClipboardItem(
            id: itemId,
            kind: kindStr,
            preview: previewStr,
            sourceDevice: deviceId,
            timestamp: Date(),
            isFromThisDevice: true,
            isSynced: false,
            isBookmarked: false,
            rawData: rawData,
            mimeType: mimeType
        )
        
        // Pass to the app to save to SwiftData
        await MainActor.run {
            self.onLocalItemCopied?(localItem)
        }
            
        // HistoryItem update is handled by SwiftData/PopoverContentView now, we don't need to append to appState.history here.
    }
    
    public func syncItemManually(_ localItem: LocalClipboardItem) {
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        guard let rawData = localItem.rawData else { return }
        
        syncStatus = .sending
        Task {
            do {
                let channelId = derivedKeys.channelId
                
                if localItem.kind == "text" {
                    let encryptedData = try Encryption.encrypt(rawData, using: derivedKeys.encryptionKey)
                    let ciphertext = encryptedData.base64EncodedString()
                    
                    try await ClipboardRepository.shared.insertClipboardItem(
                        id: localItem.id,
                        channelId: channelId,
                        deviceId: localItem.sourceDevice,
                        kind: "text",
                        ciphertext: ciphertext,
                        imageUrl: nil,
                        metadata: nil
                    )
                } else if localItem.kind == "image" {
                    let encryptedData = try Encryption.encrypt(rawData, using: derivedKeys.encryptionKey)
                    let storagePath = try await ClipboardRepository.shared.uploadImage(id: localItem.id, data: encryptedData)
                    
                    try await ClipboardRepository.shared.insertClipboardItem(
                        id: localItem.id,
                        channelId: channelId,
                        deviceId: localItem.sourceDevice,
                        kind: "image",
                        ciphertext: nil,
                        imageUrl: storagePath,
                        metadata: localItem.mimeType
                    )
                }
                
                await MainActor.run {
                    localItem.isSynced = true
                    self.syncStatus = .idle
                }
            } catch {
                await MainActor.run {
                    self.syncStatus = .error(error.localizedDescription)
                }
            }
        }
    }
    
    private func handleIncomingItem(_ item: ClipboardItemRecord) async {
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        
        // Prevent echo
        let deviceId = Preferences.shared.deviceId
        if item.deviceId == deviceId { return }
        
        syncStatus = .receiving
        
        do {
            var previewStr = "Received \(item.kind)"
            var rawData: Data? = nil
            var rawText: String? = nil
            
            if item.kind == "text", let ciphertext = item.ciphertext {
                guard let encryptedData = Data(base64Encoded: ciphertext) else { throw NSError(domain: "", code: 0) }
                let decryptedData = try Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey)
                guard let decryptedText = String(data: decryptedData, encoding: .utf8) else { throw NSError(domain: "", code: 0) }
                
                previewStr = decryptedText.count > 100 ? String(decryptedText.prefix(100)) + "..." : decryptedText
                rawText = decryptedText
                
                let content = ClipboardContent.text(decryptedText)
                
                if let canonicalBytes = ContentProcessor.canonicalBytes(for: content) {
                    let hash = Encryption.contentHash(canonicalBytes, using: derivedKeys.hmacKey)
                    if hash == lastOutboundHash {
                        syncStatus = .idle
                        return
                    }
                    lastInboundHash = hash
                }
                
                // Intentionally NOT writing to clipboard automatically
                
            } else if item.kind == "image", let imageUrl = item.imageUrl {
                previewStr = "Received Image"
                let encryptedData = try await ClipboardRepository.shared.downloadImage(path: imageUrl)
                let decryptedData = try Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey)
                
                rawData = decryptedData
                let content = ClipboardContent.image(data: decryptedData, mimeType: item.metadata ?? "image/jpeg")
                
                if let canonicalBytes = ContentProcessor.canonicalBytes(for: content) {
                    let hash = Encryption.contentHash(canonicalBytes, using: derivedKeys.hmacKey)
                    if hash == lastOutboundHash {
                        syncStatus = .idle
                        return
                    }
                    lastInboundHash = hash
                }
                
                // Intentionally NOT writing to clipboard automatically
            }
            
            lastSyncedItem = item
            syncStatus = .idle
            
            let histItem = HistoryItem(
                id: item.id,
                kind: item.kind,
                preview: previewStr,
                rawText: rawText,
                rawData: rawData,
                imageUrl: item.imageUrl,
                sourceDevice: item.deviceId,
                timestamp: item.createdAt,
                isFromThisDevice: false
            )
            
            await MainActor.run {
                AppState.shared.history.insert(histItem, at: 0)
                if AppState.shared.history.count > 50 {
                    AppState.shared.history.removeLast()
                }
            }
        } catch {
            syncStatus = .error(error.localizedDescription)
            lastInboundHash = nil
        }
    }
    
    public func copyLocalToClipboard(_ item: LocalClipboardItem) {
        activeItemId = item.id
        if item.kind == "text", let rawData = item.rawData, let str = String(data: rawData, encoding: .utf8) {
            clipboardMonitor.writeToClipboard(.text(str))
        } else if item.kind == "image", let rawData = item.rawData {
            clipboardMonitor.writeToClipboard(.image(data: rawData, mimeType: item.mimeType ?? "image/jpeg"))
        }
        NotificationCenter.default.post(name: NSNotification.Name("closePopover"), object: nil)
    }
    
    public func copyRemoteToClipboard(_ item: HistoryItem) async {
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        
        do {
            activeItemId = item.id
            if item.kind == "text", let text = item.rawText {
                clipboardMonitor.writeToClipboard(.text(text))
            } else if item.kind == "image", let imageUrl = item.imageUrl {
                syncStatus = .receiving
                let encryptedData = try await ClipboardRepository.shared.downloadImage(path: imageUrl)
                let decryptedData = try Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey)
                clipboardMonitor.writeToClipboard(.image(data: decryptedData, mimeType: "image/jpeg"))
                syncStatus = .idle
            }
            NotificationCenter.default.post(name: NSNotification.Name("closePopover"), object: nil)
        } catch {
            await MainActor.run {
                syncStatus = .error(error.localizedDescription)
            }
        }
    }
}
