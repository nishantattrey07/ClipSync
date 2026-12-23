import Foundation
import SwiftData

@MainActor
extension SyncEngine {
    public func copyLocalToClipboard(_ item: LocalClipboardItem) {
        activeItemId = item.id
        if item.clipboardKind == .text,
           let rawData = item.rawData,
           let str = String(data: rawData, encoding: .utf8) {
            clipboardMonitor.writeToClipboard(.text(str, rtfData: item.rtfData))
        } else if item.clipboardKind == .image, let rawData = item.rawData {
            clipboardMonitor.writeToClipboard(.image(data: rawData, mimeType: item.mimeType ?? "image/jpeg", thumbnailData: item.thumbnailData))
        }
        notificationCenter.post(name: .closePopover, object: nil)
    }

    /// Copies text that ClipSync itself does not record.
    public func copyTextToClipboard(_ text: String) {
        clipboardMonitor.writeToClipboard(.text(text, rtfData: nil))
    }

    public func copySensitiveTextToClipboard(_ text: String) {
        clipboardMonitor.writeSecretToClipboard(text)
    }
    
    
    // MARK: - Cloud Restore & Browse
    
    /// Restores cloud items into the local SwiftData database.
    /// Used by the Settings "Restore from Cloud" button and auto-restore on empty DB.
    public func restoreFromCloud(
        limit: Int = 50,
        since: Date? = nil,
        isAutomatic: Bool = false
    ) async -> Int {
        guard let derivedKeys = appState.derivedKeys else { return 0 }
        let channelId = derivedKeys.channelId
        
        do {
            var allRecords: [ClipboardItemRecord] = []
            var lastTimestampMicroseconds: Int64? = nil
            var lastId: UUID? = nil
            let pageSize = min(limit, 50)
            
            // Paginate to fetch up to `limit` items
            while allRecords.count < limit {
                let remaining = limit - allRecords.count
                let fetchLimit = min(remaining, pageSize)
                
                let records = try await clipboardRepository.fetchCloudItems(
                    channelId: channelId,
                    limit: fetchLimit,
                    beforeTimestampMicroseconds: lastTimestampMicroseconds,
                    beforeId: lastId,
                    deviceId: nil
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
                lastTimestampMicroseconds = records.last.map {
                    ServerDate.microseconds(since1970: $0.createdAt)
                }
                lastId = records.last?.id
                
                // If we got fewer than requested, there are no more items
                if records.count < fetchLimit { break }
            }
            
            if isAutomatic {
                // An empty history can be the user's own choice; do not undo deletions.
                allRecords.removeAll { deletedItems.contains($0.id) }
            } else {
                // Clear these before journaling so a retried download is also accepted.
                try deletedItems.remove(allRecords.map(\.id))
            }

            var restoredCount = 0
            try inboundJournal.enqueue(allRecords)

            for record in allRecords {
                do {
                    try await persistIncomingItem(
                        record,
                        derivedKeys: derivedKeys,
                        origin: isAutomatic ? .cloud : .restore
                    )
                    try inboundJournal.remove(id: record.id)
                    sharedStore.clearInboundFailure(id: record.id)
                    restoredCount += 1
                } catch {
                    recordInboundFailure(item: record, error: error)
                }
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
            if item.kind == .text, let rawData = item.rawData,
               let string = String(data: rawData, encoding: .utf8) {
                clipboardMonitor.writeToClipboard(.text(string, rtfData: nil))
                copied = true
            } else if item.kind == .image, let rawData = item.rawData {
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
                notificationCenter.post(
                    name: .closePopover,
                    object: nil
                )
            }
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }

    @discardableResult
    public func bookmarkSharedItem(id: UUID) async -> Bool {
        guard let context = modelContext else { return false }
        do {
            let item = try await sharedStore.ensureFullContent(id: id)
            let itemId = item.id
            if let existing = try context.fetch(
                FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == itemId })
            ).first {
                existing.isBookmarked = true
                existing.rawData = existing.rawData ?? item.rawData
                existing.thumbnailData = existing.thumbnailData ?? item.thumbnailData
                return saveContext(context, message: "Failed to bookmark shared item")
            }

            let localItem = LocalClipboardItem(
                id: item.id,
                kind: item.kind,
                preview: item.preview,
                sourceDevice: item.deviceId.uuidString,
                timestamp: item.timestamp,
                isFromThisDevice: item.deviceId == deviceIdentityStore.deviceId,
                syncState: .synced,
                contentHash: item.rawData.map(LocalClipboardItemFactory.stableHash),
                isBookmarked: true,
                rawData: item.rawData,
                thumbnailData: item.thumbnailData,
                mimeType: item.mimeType
            )
            guard let persistedId = onLocalItemCopied?(localItem, .restore),
                  persistedId == item.id,
                  let persisted = try context.fetch(
                    FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == persistedId })
                  ).first else {
                throw SharedItemsError.contentUnavailable
            }
            persisted.isBookmarked = true
            return saveContext(context, message: "Failed to persist shared bookmark")
        } catch {
            syncStatus = .error(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func saveContext(_ context: ModelContext, message: String) -> Bool {
        do {
            try context.save()
            return true
        } catch {
            AppLogger.shared.error(message, category: .database, error: error)
            return false
        }
    }

    func saveContextOrThrow(_ context: ModelContext) throws {
        try context.save()
    }

    @discardableResult
    func applyTransition(
        _ transition: OutboundSyncTransition,
        to item: LocalClipboardItem
    ) -> Bool {
        do {
            try item.transitionSyncState(transition, now: clock.now())
            return true
        } catch {
            AppLogger.shared.error(
                "Illegal outbound state transition",
                category: .sync,
                error: error
            )
            syncStatus = .error(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func saveCursor(for item: ClipboardItemRecord) -> Bool {
        if let current = cursorStore.load(channelId: item.channelId),
           !CatchUpManager.isNewer(timestamp: item.createdAt, id: item.id, than: current) {
            return true
        }
        let cursor = SyncCursor(channelId: item.channelId, createdAt: item.createdAt, id: item.id)
        cursorStore.save(cursor)
        guard let persisted = cursorStore.load(channelId: item.channelId) else { return false }
        return persisted.channelId == cursor.channelId
            && !CatchUpManager.isNewer(timestamp: item.createdAt, id: item.id, than: persisted)
    }
}
