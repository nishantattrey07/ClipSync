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
    
    public func startLocalMonitoring() {
        print("[SyncEngine] startLocalMonitoring called")
        clipboardMonitor.startMonitoring()
    }
    
    public func startRemoteSync() {
        print("[SyncEngine] startRemoteSync called")
        guard !isRunning else { return } // Idempotent start
        isRunning = true
        
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        let channelIdStr = derivedKeys.channelId
        
        Task {
            do {
                try await realtimeManager.subscribe(channelId: channelIdStr)
                
                // Do a catch up
                let deviceId = Preferences.shared.deviceId
                let missedItems = try await catchUpManager.catchUp(channelId: channelIdStr, deviceId: deviceId)
                
                for item in missedItems {
                    if item.deviceId == deviceId { continue }
                    
                    var preview = item.kind == "text" ? "Received Text" : "Received Image"
                    var rawData: Data? = nil
                    var rawText: String? = nil
                    
                    if item.kind == "text", let ciphertext = item.ciphertext,
                       let encryptedData = Data(base64Encoded: ciphertext),
                       let decryptedData = try? Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey),
                       let decryptedText = String(data: decryptedData, encoding: .utf8) {
                        preview = decryptedText.count > 100 ? String(decryptedText.prefix(100)) + "..." : decryptedText
                        rawText = decryptedText
                    } else if item.kind == "image", let imageUrl = item.imageUrl {
                        if let encryptedData = try? await ClipboardRepository.shared.downloadImage(path: imageUrl),
                           let decryptedData = try? Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey) {
                            rawData = decryptedData
                        }
                    }
                    
                    let incomingItem = LocalClipboardItem(
                        id: item.id,
                        kind: item.kind,
                        preview: preview,
                        sourceDevice: item.deviceId,
                        timestamp: item.createdAt,
                        isFromThisDevice: false,
                        isSynced: true,
                        isBookmarked: false,
                        rawData: item.kind == "text" ? rawText?.data(using: .utf8) : rawData,
                        mimeType: item.metadata
                    )
                    
                    await MainActor.run {
                        self.onLocalItemCopied?(incomingItem)
                    }
                }
                
            } catch {
                syncStatus = .error(error.localizedDescription)
            }
        }
    }
    
    public func stop() {
        print("[SyncEngine] stop called")
        isRunning = false
        // We explicitly DO NOT stop clipboardMonitor here, because local monitoring should run permanently.
        Task {
            await realtimeManager.unsubscribe()
        }
    }
    
    private func handleClipboardChange(_ content: ClipboardContent) {
        print("[SyncEngine] handleClipboardChange called")
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms debounce
            guard !Task.isCancelled else { 
                print("[SyncEngine] debounceTask cancelled")
                return 
            }
            
            print("[SyncEngine] Proceeding to processOutbound")
            await processOutbound(content)
        }
    }
    
    private func processOutbound(_ content: ClipboardContent) async {
        print("[SyncEngine] processOutbound started")
        
        guard ContentProcessor.isWithinSizeLimit(content) else {
            print("[SyncEngine] Content too large")
            syncStatus = .error("Content too large to sync")
            return
        }
        
        // 1. Unconditionally create and save the local item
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
        
        // Pass to the app to save to SwiftData (unencrypted local DB)
        await MainActor.run {
            self.onLocalItemCopied?(localItem)
        }
        
        // 2. Stop here if we are entirely offline or unconfigured
        guard let derivedKeys = AppState.shared.derivedKeys else { 
            print("[SyncEngine] Missing derivedKeys, skipping remote sync")
            return 
        }
        
        guard let canonicalBytes = ContentProcessor.canonicalBytes(for: content) else { 
            print("[SyncEngine] canonicalBytes is nil")
            return 
        }
        
        let contentHash = Encryption.contentHash(canonicalBytes, using: derivedKeys.hmacKey)
        print("[SyncEngine] contentHash: \(contentHash)")
        
        if let suppress = suppressUntil, suppress > Date() {
            print("[SyncEngine] suppressed until \(suppress)")
            return
        }
        
        if contentHash == lastOutboundHash {
            print("[SyncEngine] ignored: same as lastOutboundHash")
            return
        }
        if contentHash == lastInboundHash {
            print("[SyncEngine] ignored: same as lastInboundHash")
            return
        }
        
        print("[SyncEngine] Updating lastOutboundHash")
        lastOutboundHash = contentHash
        
        // At this point we can sync manually because it's a new unique item
        self.syncItemManually(localItem)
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
            
            let incomingItem = LocalClipboardItem(
                id: item.id,
                kind: item.kind,
                preview: previewStr,
                sourceDevice: item.deviceId,
                timestamp: item.createdAt,
                isFromThisDevice: false,
                isSynced: true,
                isBookmarked: false,
                rawData: item.kind == "text" ? rawText?.data(using: .utf8) : rawData,
                mimeType: item.metadata
            )
            
            await MainActor.run {
                self.onLocalItemCopied?(incomingItem)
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
    

}
