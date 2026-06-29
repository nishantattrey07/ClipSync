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

    public let sharedStore = SharedItemsStore.shared
    public let deviceDirectory = DeviceDirectoryStore.shared
    
    public var onLocalItemCopied: ((LocalClipboardItem) -> UUID?)?
    public var modelContext: SwiftData.ModelContext?
    
    private let clipboardMonitor = ClipboardMonitor()
    private let realtimeManager = RealtimeManager()
    private let catchUpManager = CatchUpManager()
    private let inboundJournal = InboundItemJournal()
    
    private var uploadTasks: [UUID: Task<Void, Never>] = [:]
    private var debounceTask: Task<Void, Never>?
    private var isDrainingRealtimeJournal = false
    
    /// Retry configuration for failed uploads
    private static let maxRetryAttempts = 3
    private static let baseRetryDelay: UInt64 = 2_000_000_000 // 2 seconds
    private var isRunning = false
    
    struct UploadSnapshot {
        let id: UUID
        let kind: String
        let rawData: Data
        let thumbnailData: Data?
        let mimeType: String?
    }
    
    public init() {
        clipboardMonitor.onClipboardChanged = { [weak self] content in
            self?.handleClipboardChange(content)
        }
        
        realtimeManager.onItemReceived = { [weak self] item in
            Task { @MainActor in
                self?.sharedStore.applyRealtime(item)
                await self?.receiveRealtimeItem(item)
            }
        }

        realtimeManager.onDeviceProfileChanged = { [weak self] device in
            self?.deviceDirectory.applyRealtime(device)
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
        guard let derivedKeys = AppState.shared.derivedKeys else { return }
        isRunning = true
        let channelIdStr = derivedKeys.channelId
        sharedStore.configure(keys: derivedKeys)
        deviceDirectory.configure(keys: derivedKeys)
        
        Task {
            do {
                try await realtimeManager.subscribe(channelId: channelIdStr)
                try await deviceDirectory.refresh()
                await sharedStore.loadInitial()
                await drainRealtimeJournal(channelId: channelIdStr, derivedKeys: derivedKeys)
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
        sharedStore.resetConnection()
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
            try await deviceDirectory.refresh()
            await sharedStore.loadInitial(deviceFilter: sharedStore.deviceFilter)
            await drainRealtimeJournal(channelId: derivedKeys.channelId, derivedKeys: derivedKeys)
            try await catchUpAndStoreMissedItems(channelId: derivedKeys.channelId, derivedKeys: derivedKeys)
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }
    
    private func catchUpAndStoreMissedItems(channelId: String, derivedKeys: DerivedKeys) async throws {
        var cursor = SyncCursorStore.shared.load(channelId: channelId)
        var processedCount = 0

        while true {
            let page = try await catchUpManager.nextPage(channelId: channelId, after: cursor)
            guard !page.isEmpty else { break }
            try inboundJournal.enqueue(page)

            for item in page {
                do {
                    try await persistIncomingItem(item, derivedKeys: derivedKeys)
                    try inboundJournal.remove(id: item.id)
                    saveCursor(for: item)
                    cursor = SyncCursor(
                        channelId: item.channelId,
                        createdAt: item.createdAt,
                        id: item.id
                    )
                    processedCount += 1
                } catch {
                    try? inboundJournal.markFailed(id: item.id, error: error)
                    throw error
                }
            }

            if page.count < CatchUpManager.pageSize { break }
        }

        AppLogger.shared.info(
            "Catch-up durably processed \(processedCount) items",
            category: .sync
        )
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
        let deviceId = DeviceIdentityStore.shared.deviceId
        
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
            sourceDevice: deviceId.uuidString,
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
            rawData: rawData,
            thumbnailData: item.thumbnailData,
            mimeType: item.mimeType
        )
        
        let channelId = derivedKeys.channelId
        let encryptionKey = derivedKeys.encryptionKey
        let identity = DeviceIdentityStore.shared.identity
        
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
                            deviceId: identity.deviceId,
                            deviceSecret: identity.secret,
                            kind: "text",
                            payloadVersion: 1,
                            ciphertext: ciphertext,
                            imagePath: nil,
                            thumbnailCiphertext: nil,
                            mimeType: nil
                        )
                    } else if snapshot.kind == "image" {
                        let encryptedData = try Encryption.encrypt(snapshot.rawData, using: encryptionKey)
                        let storagePath = try await ClipboardRepository.shared.uploadImage(id: snapshot.id, data: encryptedData)
                        let encryptedThumbnail = try snapshot.thumbnailData.map {
                            try Encryption.encrypt($0, using: encryptionKey).base64EncodedString()
                        }
                        
                        try await ClipboardRepository.shared.insertClipboardItem(
                            id: snapshot.id,
                            channelId: channelId,
                            deviceId: identity.deviceId,
                            deviceSecret: identity.secret,
                            kind: "image",
                            payloadVersion: 1,
                            ciphertext: nil,
                            imagePath: storagePath,
                            thumbnailCiphertext: encryptedThumbnail,
                            mimeType: snapshot.mimeType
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
    
    private func receiveRealtimeItem(_ item: ClipboardItemRecord) async {
        guard let derivedKeys = AppState.shared.derivedKeys else { return }

        // Prevent echo
        let deviceId = DeviceIdentityStore.shared.deviceId
        if item.deviceId == deviceId { return }

        do {
            try inboundJournal.enqueue([item])
        } catch {
            syncStatus = .error("Could not journal incoming item: \(error.localizedDescription)")
            return
        }

        await drainRealtimeJournal(channelId: derivedKeys.channelId, derivedKeys: derivedKeys)
    }

    private func drainRealtimeJournal(channelId: String, derivedKeys: DerivedKeys) async {
        guard !isDrainingRealtimeJournal else { return }
        isDrainingRealtimeJournal = true
        defer { isDrainingRealtimeJournal = false }

        var attemptedIds = Set<UUID>()
        while let entry = inboundJournal.pending(channelId: channelId)
            .first(where: { !attemptedIds.contains($0.record.id) }) {
            attemptedIds.insert(entry.record.id)
            do {
                try await persistIncomingItem(entry.record, derivedKeys: derivedKeys)
                try inboundJournal.remove(id: entry.record.id)
            } catch {
                try? inboundJournal.markFailed(id: entry.record.id, error: error)
                syncStatus = .error(error.localizedDescription)
            }
        }
    }

    private func persistIncomingItem(
        _ item: ClipboardItemRecord,
        derivedKeys: DerivedKeys
    ) async throws {
        syncStatus = .receiving

        let rawData: Data
        let preview: String
        let thumbnailData: Data?

        switch item.kind {
        case "text":
            guard let ciphertext = item.ciphertext,
                  let encryptedData = Data(base64Encoded: ciphertext) else {
                throw InboundSyncError.invalidTextPayload
            }
            rawData = try Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey)
            guard let text = String(data: rawData, encoding: .utf8) else {
                throw InboundSyncError.invalidTextPayload
            }
            preview = text.count > 100 ? String(text.prefix(100)) + "..." : text
            thumbnailData = nil
        case "image":
            guard let imagePath = item.imagePath else {
                throw InboundSyncError.missingImagePath
            }
            let encryptedData = try await ClipboardRepository.shared.downloadImage(path: imagePath)
            rawData = try Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey)
            preview = "Received Image"
            thumbnailData = ContentProcessor.generateThumbnail(from: rawData)
        default:
            throw InboundSyncError.unsupportedKind(item.kind)
        }

        let localItem = LocalClipboardItem(
            id: item.id,
            kind: item.kind,
            preview: preview,
            sourceDevice: item.deviceId.uuidString,
            timestamp: item.createdAt,
            isFromThisDevice: item.deviceId == DeviceIdentityStore.shared.deviceId,
            syncState: "synced",
            contentHash: Self.stableContentHash(rawData),
            isBookmarked: false,
            rawData: rawData,
            thumbnailData: thumbnailData,
            mimeType: item.mimeType
        )

        guard onLocalItemCopied?(localItem) != nil else {
            throw InboundSyncError.localPersistenceFailed
        }
        lastSyncedItem = item
        syncStatus = .idle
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

    public func copySensitiveTextToClipboard(_ text: String) {
        clipboardMonitor.writeToClipboard(.text(text, rtfData: nil))
    }
    
    
    // MARK: - Cloud Restore & Browse
    
    /// Restores cloud items into the local SwiftData database.
    /// Used by the Settings "Restore from Cloud" button and auto-restore on empty DB.
    public func restoreFromCloud(limit: Int = 50, since: Date? = nil) async -> Int {
        guard let derivedKeys = AppState.shared.derivedKeys else { return 0 }
        let channelId = derivedKeys.channelId
        
        do {
            var allRecords: [ClipboardItemRecord] = []
            var lastTimestamp: Date? = nil
            var lastId: UUID? = nil
            let pageSize = min(limit, 50)
            
            // Paginate to fetch up to `limit` items
            while allRecords.count < limit {
                let remaining = limit - allRecords.count
                let fetchLimit = min(remaining, pageSize)
                
                let records = try await ClipboardRepository.shared.fetchCloudItems(
                    channelId: channelId,
                    limit: fetchLimit,
                    beforeTimestamp: lastTimestamp,
                    beforeId: lastId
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
                lastId = records.last?.id
                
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
                } else if record.kind == "image", let imagePath = record.imagePath {
                    if let encryptedData = try? await ClipboardRepository.shared.downloadImage(path: imagePath),
                       let decryptedData = try? Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey) {
                        rawData = decryptedData
                        thumbnailData = ContentProcessor.generateThumbnail(from: decryptedData)
                    }
                }
                
                let localItem = LocalClipboardItem(
                    id: record.id,
                    kind: record.kind,
                    preview: preview,
                    sourceDevice: record.deviceId.uuidString,
                    timestamp: record.createdAt,
                    isFromThisDevice: record.deviceId == DeviceIdentityStore.shared.deviceId,
                    syncState: "synced",
                    contentHash: (record.kind == "text" ? rawText?.data(using: .utf8) : rawData)
                        .flatMap(Self.stableContentHash),
                    isBookmarked: false,
                    rawData: record.kind == "text" ? rawText?.data(using: .utf8) : rawData,
                    thumbnailData: thumbnailData,
                    mimeType: record.mimeType
                )
                
                // UUID dedup in onLocalItemCopied prevents duplicates
                _ = self.onLocalItemCopied?(localItem)
                restoredCount += 1
            }
            
            AppLogger.shared.info("Cloud restore: restored \(restoredCount) items", category: .sync)
            return restoredCount
        } catch {
            AppLogger.shared.error("Cloud restore failed", category: .sync, error: error)
            return 0
        }
    }
    
    public func copySharedItemToClipboard(id: UUID) async {
        do {
            let item = try await sharedStore.ensureFullContent(id: id)
            var copied = false
            if item.kind == "text", let rawData = item.rawData,
               let string = String(data: rawData, encoding: .utf8) {
                clipboardMonitor.writeToClipboard(.text(string, rtfData: nil))
                copied = true
            } else if item.kind == "image", let rawData = item.rawData {
                clipboardMonitor.writeToClipboard(
                    .image(
                        data: rawData,
                        mimeType: item.mimeType ?? "image/jpeg",
                        thumbnailData: item.thumbnailData
                    )
                )
                copied = true
            }
            if copied {
                activeItemId = id
                NotificationCenter.default.post(
                    name: NSNotification.Name("closePopover"),
                    object: nil
                )
            }
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }

    public func bookmarkSharedItem(id: UUID) async {
        guard let context = modelContext else { return }
        do {
            let item = try await sharedStore.ensureFullContent(id: id)
            let itemId = item.id
            if let existing = try context.fetch(
                FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == itemId })
            ).first {
                existing.isBookmarked = true
                existing.rawData = existing.rawData ?? item.rawData
                existing.thumbnailData = existing.thumbnailData ?? item.thumbnailData
                saveContext(context, message: "Failed to bookmark shared item")
                return
            }

            let localItem = LocalClipboardItem(
                id: item.id,
                kind: item.kind,
                preview: item.preview,
                sourceDevice: item.deviceId.uuidString,
                timestamp: item.timestamp,
                isFromThisDevice: item.deviceId == DeviceIdentityStore.shared.deviceId,
                syncState: "synced",
                contentHash: item.rawData.flatMap(Self.stableContentHash),
                isBookmarked: true,
                rawData: item.rawData,
                thumbnailData: item.thumbnailData,
                mimeType: item.mimeType
            )
            guard let persistedId = onLocalItemCopied?(localItem),
                  let persisted = try context.fetch(
                    FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == persistedId })
                  ).first else {
                throw SharedItemsError.contentUnavailable
            }
            persisted.isBookmarked = true
            saveContext(context, message: "Failed to persist shared bookmark")
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }

    public func isSharedItemAvailableLocally(id: UUID) -> Bool {
        sharedItemLocalState(id: id).available
    }

    public func isSharedItemBookmarked(id: UUID) -> Bool {
        sharedItemLocalState(id: id).bookmarked
    }

    public func sharedItemLocalState(id: UUID) -> (available: Bool, bookmarked: Bool) {
        let item = localItem(matchingSharedId: id)
        return (item != nil, item?.isBookmarked == true)
    }

    private func localItem(matchingSharedId id: UUID) -> LocalClipboardItem? {
        guard let context = modelContext else { return nil }
        let idMatches = try? context.fetch(
            FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == id })
        )
        if let item = idMatches?.first { return item }

        guard let sharedItem = sharedStore.item(id: id), let rawData = sharedItem.rawData else {
            return nil
        }
        let kind = sharedItem.kind
        let candidates = try? context.fetch(
            FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.kind == kind })
        )
        return candidates?.first { $0.rawData == rawData }
    }

    private func saveContext(_ context: ModelContext, message: String) {
        do {
            try context.save()
        } catch {
            AppLogger.shared.error(message, category: .database, error: error)
        }
    }

    private func saveCursor(for item: ClipboardItemRecord) {
        if let current = SyncCursorStore.shared.load(channelId: item.channelId),
           !CatchUpManager.isNewer(timestamp: item.createdAt, id: item.id, than: current) {
            return
        }
        Preferences.shared.lastSeenItemId = item.id.uuidString
        SyncCursorStore.shared.save(
            SyncCursor(channelId: item.channelId, createdAt: item.createdAt, id: item.id)
        )
    }

    private static func stableContentHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private enum InboundSyncError: LocalizedError {
    case invalidTextPayload
    case missingImagePath
    case unsupportedKind(String)
    case localPersistenceFailed

    var errorDescription: String? {
        switch self {
        case .invalidTextPayload:
            return "The incoming text payload is missing or invalid."
        case .missingImagePath:
            return "The incoming image has no storage path."
        case .unsupportedKind(let kind):
            return "Unsupported incoming clipboard kind: \(kind)."
        case .localPersistenceFailed:
            return "The incoming clipboard item could not be saved locally."
        }
    }
}
