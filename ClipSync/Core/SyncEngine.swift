import Foundation
import Combine
import CryptoKit
import SwiftData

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
    
    public var onLocalItemCopied: ((LocalClipboardItem) -> UUID?)?
    public var modelContext: SwiftData.ModelContext?
    
    private let clipboardMonitor = ClipboardMonitor()
    private let realtimeManager = RealtimeManager()
    private let catchUpManager = CatchUpManager()
    
    private var uploadTasks: [UUID: Task<Void, Never>] = [:]
    private var debounceTask: Task<Void, Never>?
    
    /// Retry configuration for failed uploads
    private static let maxRetryAttempts = 3
    private static let baseRetryDelay: UInt64 = 2_000_000_000 // 2 seconds
    private var isRunning = false
    
    struct UploadSnapshot {
        let id: UUID
        let kind: String
        let sourceDevice: String
        let rawData: Data
        let mimeType: String?
    }
    
    public init() {
        clipboardMonitor.onClipboardChanged = { [weak self] content in
            self?.handleClipboardChange(content)
        }
        
        realtimeManager.onItemReceived = { [weak self] item in
            Task { @MainActor in
                await self?.handleIncomingItem(item)
            }
        }
        
        realtimeManager.onReconnected = { [weak self] in
            Task { @MainActor in
                await self?.catchUpAfterReconnect()
            }
        }
    }
    
    public func startLocalMonitoring() {
        AppLogger.shared.info("startLocalMonitoring called", category: .clipboard)
        clipboardMonitor.startMonitoring()
    }
    
    public func startRemoteSync() {
        AppLogger.shared.info("startRemoteSync called", category: .sync)
        guard !isRunning else { return } // Idempotent start
        isRunning = true
        
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        let channelIdStr = derivedKeys.channelId
        
        Task {
            do {
                try await realtimeManager.subscribe(channelId: channelIdStr)
                try await catchUpAndStoreMissedItems(channelId: channelIdStr, derivedKeys: derivedKeys)
                
            } catch {
                syncStatus = .error(error.localizedDescription)
            }
        }
    }
    
    public func stop() {
        AppLogger.shared.info("stop called", category: .sync)
        isRunning = false
        // We explicitly DO NOT stop clipboardMonitor here, because local monitoring should run permanently.
        
        for task in uploadTasks.values {
            task.cancel()
        }
        uploadTasks.removeAll()
        
        Task {
            await realtimeManager.unsubscribe()
        }
    }
    
    private func handleClipboardChange(_ content: ClipboardContent) {
        AppLogger.shared.debug("handleClipboardChange called", category: .clipboard)
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms debounce
            guard !Task.isCancelled else { 
                AppLogger.shared.debug("debounceTask cancelled", category: .clipboard)
                return 
            }
            
            AppLogger.shared.debug("Proceeding to processOutbound", category: .clipboard)
            await processOutbound(content)
        }
    }
    
    private func catchUpAfterReconnect() async {
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        
        do {
            try await catchUpAndStoreMissedItems(channelId: derivedKeys.channelId, derivedKeys: derivedKeys)
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }
    
    private func catchUpAndStoreMissedItems(channelId: String, derivedKeys: DerivedKeys) async throws {
        let deviceId = Preferences.shared.deviceId
        let missedItems = try await catchUpManager.catchUp(channelId: channelId, deviceId: deviceId)
        
        for item in missedItems {
            // Don't filter by deviceId here. If the user cleared local data,
            // they need to re-download their own previously uploaded items too.
            var preview = item.kind == "text" ? "Received Text" : "Received Image"
            var rawData: Data? = nil
            var rawText: String? = nil
            var thumbnailData: Data? = nil
            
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
                    thumbnailData = ContentProcessor.generateThumbnail(from: decryptedData)
                }
            }

            let storedData = item.kind == "text" ? rawText?.data(using: .utf8) : rawData
            
            let incomingItem = LocalClipboardItem(
                id: item.id,
                kind: item.kind,
                preview: preview,
                sourceDevice: item.deviceId,
                timestamp: item.createdAt,
                isFromThisDevice: item.deviceId == Preferences.shared.deviceId,
                syncState: "synced",
                contentHash: storedData.flatMap(Self.stableContentHash),
                isBookmarked: false,
                rawData: storedData,
                thumbnailData: thumbnailData,
                mimeType: item.metadata
            )
            
            _ = self.onLocalItemCopied?(incomingItem)
        }
        
        // Items are sorted by createdAt DESC, so first item is newest.
        if let newestItem = missedItems.first {
            saveCursor(for: newestItem)
        }
    }
    
    private func processOutbound(_ content: ClipboardContent) async {
        AppLogger.shared.info("processOutbound started", category: .sync)
        
        guard ContentProcessor.isWithinSizeLimit(content) else {
            AppLogger.shared.warning("Content too large to sync", category: .sync)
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
        
        var rtfData: Data? = nil
        var thumbnailData: Data? = nil
        
        switch content {
        case .text(let text, let rtf):
            kindStr = "text"
            previewStr = text.count > 100 ? String(text.prefix(100)) + "..." : text
            rawData = text.data(using: .utf8)
            rtfData = rtf
        case .image(let data, let mime, let thumb):
            kindStr = "image"
            previewStr = "Copied Image"
            rawData = data
            mimeType = mime
            thumbnailData = thumb
        case .unsupported:
            return
        }
        
        let contentHash = ContentProcessor.canonicalBytes(for: content)
            .flatMap(Self.stableContentHash)
        
        let localItem = LocalClipboardItem(
            id: itemId,
            kind: kindStr,
            preview: previewStr,
            sourceDevice: deviceId,
            timestamp: Date(),
            isFromThisDevice: true,
            syncState: "local",
            contentHash: contentHash,
            isBookmarked: false,
            rawData: rawData,
            rtfData: rtfData,
            thumbnailData: thumbnailData,
            mimeType: mimeType
        )
        
        // Pass to the app to save to SwiftData (unencrypted local DB)
        // Already on @MainActor — call directly
        guard let persistedItemId = self.onLocalItemCopied?(localItem) else {
            AppLogger.shared.error("Failed to persist clipboard item before sync", category: .database)
            syncStatus = .error("Failed to save clipboard item")
            return
        }
        
        // At this point we sync manually only if autoSyncEnabled is true
        if Preferences.shared.autoSyncEnabled {
            self.syncItemManually(itemId: persistedItemId)
        }
    }
    
    public func cancelSync(itemId: UUID) {
        if let task = uploadTasks[itemId] {
            task.cancel()
            uploadTasks[itemId] = nil
        }
    }
    
    public func syncItemManually(itemId: UUID) {
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        guard let context = modelContext else { return }
        
        let fetchDesc = FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == itemId })
        guard let item = try? context.fetch(fetchDesc).first else { return }
        guard item.syncState != "synced", uploadTasks[itemId] == nil else { return }
        guard let rawData = item.rawData else { return }
        
        item.syncState = "syncing"
        item.syncError = nil
        saveContext(context, message: "Failed to mark item as syncing")
        
        syncStatus = .sending
        
        let snapshot = UploadSnapshot(
            id: item.id,
            kind: item.kind,
            sourceDevice: item.sourceDevice,
            rawData: rawData,
            mimeType: item.mimeType
        )
        
        let channelId = derivedKeys.channelId
        let encryptionKey = derivedKeys.encryptionKey
        let deviceName = Host.current().localizedName ?? Preferences.shared.deviceName
        
        let task = Task {
            var lastError: Error?
            
            for attempt in 1...Self.maxRetryAttempts {
                guard !Task.isCancelled else { return }
                
                do {
                    if snapshot.kind == "text" {
                        let encryptedData = try Encryption.encrypt(snapshot.rawData, using: encryptionKey)
                        let ciphertext = encryptedData.base64EncodedString()
                        
                        try await ClipboardRepository.shared.insertClipboardItem(
                            id: snapshot.id,
                            channelId: channelId,
                            deviceId: snapshot.sourceDevice,
                            kind: "text",
                            ciphertext: ciphertext,
                            imageUrl: nil,
                            metadata: nil,
                            deviceName: deviceName
                        )
                    } else if snapshot.kind == "image" {
                        let encryptedData = try Encryption.encrypt(snapshot.rawData, using: encryptionKey)
                        let storagePath = try await ClipboardRepository.shared.uploadImage(id: snapshot.id, data: encryptedData)
                        
                        try await ClipboardRepository.shared.insertClipboardItem(
                            id: snapshot.id,
                            channelId: channelId,
                            deviceId: snapshot.sourceDevice,
                            kind: "image",
                            ciphertext: nil,
                            imageUrl: storagePath,
                            metadata: snapshot.mimeType,
                            deviceName: deviceName
                        )
                    }
                    
                    // Success — mark as synced
                    if let freshItem = try? context.fetch(fetchDesc).first {
                        freshItem.syncState = "synced"
                        freshItem.syncedAt = Date()
                        saveContext(context, message: "Failed to mark item as synced")
                    }
                    self.syncStatus = .idle
                    self.uploadTasks[itemId] = nil
                    return // Upload succeeded, exit retry loop
                    
                } catch {
                    lastError = error
                    if Task.isCancelled { return }
                    
                    if attempt < Self.maxRetryAttempts {
                        let delay = Self.baseRetryDelay * UInt64(attempt) // 2s, 4s, 6s
                        AppLogger.shared.warning(
                            "Upload attempt \(attempt)/\(Self.maxRetryAttempts) failed, retrying in \(attempt * 2)s",
                            category: .sync
                        )
                        try? await Task.sleep(nanoseconds: delay)
                    }
                }
            }
            
            // All retries exhausted — mark as failed
            guard !Task.isCancelled else { return }
            if let freshItem = try? context.fetch(fetchDesc).first {
                freshItem.syncState = "failed"
                freshItem.syncError = lastError?.localizedDescription ?? "Upload failed after \(Self.maxRetryAttempts) attempts"
                saveContext(context, message: "Failed to mark item as failed")
            }
            self.syncStatus = .error(lastError?.localizedDescription ?? "Upload failed")
            self.uploadTasks[itemId] = nil
        }
        uploadTasks[itemId] = task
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
            
            var thumbnailData: Data? = nil
            
            if item.kind == "text", let ciphertext = item.ciphertext {
                guard let encryptedData = Data(base64Encoded: ciphertext) else { throw NSError(domain: "", code: 0) }
                let decryptedData = try Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey)
                guard let decryptedText = String(data: decryptedData, encoding: .utf8) else { throw NSError(domain: "", code: 0) }
                
                previewStr = decryptedText.count > 100 ? String(decryptedText.prefix(100)) + "..." : decryptedText
                rawText = decryptedText
                
                // Intentionally NOT writing to clipboard automatically.
                // NOTE: RTF formatting is not synced — only plaintext is transmitted.
                // The receiving device gets plain text; this is a known limitation.
                
            } else if item.kind == "image", let imageUrl = item.imageUrl {
                previewStr = "Received Image"
                let encryptedData = try await ClipboardRepository.shared.downloadImage(path: imageUrl)
                let decryptedData = try Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey)
                
                rawData = decryptedData
                thumbnailData = ContentProcessor.generateThumbnail(from: decryptedData)
                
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
                syncState: "synced",
                contentHash: (item.kind == "text" ? rawText?.data(using: .utf8) : rawData)
                    .flatMap(Self.stableContentHash),
                isBookmarked: false,
                rawData: item.kind == "text" ? rawText?.data(using: .utf8) : rawData,
                thumbnailData: thumbnailData,
                mimeType: item.metadata
            )
            
            // Already on @MainActor — call directly
            _ = self.onLocalItemCopied?(incomingItem)
            
            // Update catch-up cursor so we don't re-fetch this item on reconnect
            saveCursor(for: item)
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }
    
    public func copyLocalToClipboard(_ item: LocalClipboardItem) {
        activeItemId = item.id
        if item.kind == "text", let rawData = item.rawData, let str = String(data: rawData, encoding: .utf8) {
            clipboardMonitor.writeToClipboard(.text(str, rtfData: item.rtfData))
        } else if item.kind == "image", let rawData = item.rawData {
            clipboardMonitor.writeToClipboard(.image(data: rawData, mimeType: item.mimeType ?? "image/jpeg", thumbnailData: item.thumbnailData))
        }
        NotificationCenter.default.post(name: NSNotification.Name("closePopover"), object: nil)
    }
    
    
    // MARK: - Cloud Restore & Browse
    
    /// Represents a decrypted cloud item for UI display (not persisted to SwiftData)
    public struct CloudItem: Identifiable {
        public let id: UUID
        public let kind: String
        public let preview: String
        public let deviceId: String
        public let deviceName: String?
        public let timestamp: Date
        public let rawData: Data?
        public let thumbnailData: Data?
        public let mimeType: String?
    }
    
    /// Fetches and decrypts cloud items for the Shared tab UI.
    /// Returns decrypted items ready for display (not saved to local DB).
    public func fetchCloudItemsForUI(
        limit: Int = 50,
        beforeTimestamp: Date? = nil,
        deviceFilter: String? = nil
    ) async throws -> [CloudItem] {
        guard let derivedKeys = AppState.shared.derivedKeys else { return [] }
        let channelId = derivedKeys.channelId
        
        let records = try await ClipboardRepository.shared.fetchCloudItems(
            channelId: channelId,
            limit: limit,
            beforeTimestamp: beforeTimestamp,
            deviceId: deviceFilter
        )
        
        var cloudItems: [CloudItem] = []
        
        for record in records {
            var preview = record.kind == "text" ? "Encrypted Text" : "Encrypted Image"
            var rawData: Data? = nil
            var thumbnailData: Data? = nil
            
            if record.kind == "text", let ciphertext = record.ciphertext,
               let encryptedData = Data(base64Encoded: ciphertext),
               let decryptedData = try? Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey),
               let decryptedText = String(data: decryptedData, encoding: .utf8) {
                preview = decryptedText.count > 100 ? String(decryptedText.prefix(100)) + "..." : decryptedText
                rawData = decryptedText.data(using: .utf8)
            } else if record.kind == "image", let imageUrl = record.imageUrl {
                if let encryptedData = try? await ClipboardRepository.shared.downloadImage(path: imageUrl),
                   let decryptedData = try? Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey) {
                    rawData = decryptedData
                    thumbnailData = ContentProcessor.generateThumbnail(from: decryptedData)
                }
            }
            
            cloudItems.append(CloudItem(
                id: record.id,
                kind: record.kind,
                preview: preview,
                deviceId: record.deviceId,
                deviceName: record.deviceName,
                timestamp: record.createdAt,
                rawData: rawData,
                thumbnailData: thumbnailData,
                mimeType: record.metadata
            ))
        }
        
        return cloudItems
    }
    
    /// Restores cloud items into the local SwiftData database.
    /// Used by the Settings "Restore from Cloud" button and auto-restore on empty DB.
    public func restoreFromCloud(limit: Int = 50, since: Date? = nil) async -> Int {
        guard let derivedKeys = AppState.shared.derivedKeys else { return 0 }
        let channelId = derivedKeys.channelId
        
        do {
            var allRecords: [ClipboardItemRecord] = []
            var lastTimestamp: Date? = nil
            let pageSize = min(limit, 50)
            
            // Paginate to fetch up to `limit` items
            while allRecords.count < limit {
                let remaining = limit - allRecords.count
                let fetchLimit = min(remaining, pageSize)
                
                let records = try await ClipboardRepository.shared.fetchCloudItems(
                    channelId: channelId,
                    limit: fetchLimit,
                    beforeTimestamp: lastTimestamp
                )
                
                guard !records.isEmpty else { break }
                
                // If a time filter is specified, stop when we reach items older than `since`
                if let since = since {
                    let filtered = records.filter { $0.createdAt >= since }
                    allRecords.append(contentsOf: filtered)
                    if filtered.count < records.count {
                        break // We've passed the time boundary
                    }
                } else {
                    allRecords.append(contentsOf: records)
                }
                
                // Move pagination cursor to the oldest item in this page
                lastTimestamp = records.last?.createdAt
                
                // If we got fewer than requested, there are no more items
                if records.count < fetchLimit { break }
            }
            
            var restoredCount = 0
            
            for record in allRecords {
                var preview = record.kind == "text" ? "Restored Text" : "Restored Image"
                var rawData: Data? = nil
                var rawText: String? = nil
                var thumbnailData: Data? = nil
                
                if record.kind == "text", let ciphertext = record.ciphertext,
                   let encryptedData = Data(base64Encoded: ciphertext),
                   let decryptedData = try? Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey),
                   let decryptedText = String(data: decryptedData, encoding: .utf8) {
                    preview = decryptedText.count > 100 ? String(decryptedText.prefix(100)) + "..." : decryptedText
                    rawText = decryptedText
                } else if record.kind == "image", let imageUrl = record.imageUrl {
                    if let encryptedData = try? await ClipboardRepository.shared.downloadImage(path: imageUrl),
                       let decryptedData = try? Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey) {
                        rawData = decryptedData
                        thumbnailData = ContentProcessor.generateThumbnail(from: decryptedData)
                    }
                }
                
                let localItem = LocalClipboardItem(
                    id: record.id,
                    kind: record.kind,
                    preview: preview,
                    sourceDevice: record.deviceId,
                    timestamp: record.createdAt,
                    isFromThisDevice: record.deviceId == Preferences.shared.deviceId,
                    syncState: "synced",
                    contentHash: (record.kind == "text" ? rawText?.data(using: .utf8) : rawData)
                        .flatMap(Self.stableContentHash),
                    isBookmarked: false,
                    rawData: record.kind == "text" ? rawText?.data(using: .utf8) : rawData,
                    thumbnailData: thumbnailData,
                    mimeType: record.metadata
                )
                
                // UUID dedup in onLocalItemCopied prevents duplicates
                _ = self.onLocalItemCopied?(localItem)
                restoredCount += 1
            }
            
            // Update catch-up cursor
            if let newestItem = allRecords.first {
                saveCursor(for: newestItem)
            }
            
            AppLogger.shared.info("Cloud restore: restored \(restoredCount) items", category: .sync)
            return restoredCount
        } catch {
            AppLogger.shared.error("Cloud restore failed", category: .sync, error: error)
            return 0
        }
    }
    
    /// Copies a cloud item (not yet in local DB) to the clipboard.
    public func copyCloudItemToClipboard(_ item: CloudItem) {
        if item.kind == "text", let rawData = item.rawData, let str = String(data: rawData, encoding: .utf8) {
            clipboardMonitor.writeToClipboard(.text(str, rtfData: nil))
        } else if item.kind == "image", let rawData = item.rawData {
            clipboardMonitor.writeToClipboard(.image(data: rawData, mimeType: item.mimeType ?? "image/jpeg", thumbnailData: item.thumbnailData))
        }
        NotificationCenter.default.post(name: NSNotification.Name("closePopover"), object: nil)
    }
    
    /// Downloads a cloud item into the local SwiftData database.
    public func downloadCloudItemToLocal(_ item: CloudItem) {
        let localItem = LocalClipboardItem(
            id: item.id,
            kind: item.kind,
            preview: item.preview,
            sourceDevice: item.deviceId,
            timestamp: item.timestamp,
            isFromThisDevice: item.deviceId == Preferences.shared.deviceId,
            syncState: "synced",
            contentHash: item.rawData.flatMap(Self.stableContentHash),
            isBookmarked: false,
            rawData: item.rawData,
            thumbnailData: item.thumbnailData,
            mimeType: item.mimeType
        )
        _ = self.onLocalItemCopied?(localItem)
    }

    private func saveContext(_ context: ModelContext, message: String) {
        do {
            try context.save()
        } catch {
            AppLogger.shared.error(message, category: .database, error: error)
        }
    }

    private func saveCursor(for item: ClipboardItemRecord) {
        Preferences.shared.lastSeenItemId = item.id.uuidString
        SyncCursorStore.shared.save(SyncCursor(createdAt: item.createdAt, id: item.id))
    }

    private static func stableContentHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
