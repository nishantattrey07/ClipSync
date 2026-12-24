import Foundation
import SwiftData

/// Decides which local items automatic cleanup may remove.
struct ClipboardCleanupPolicy {
    var historyLimit = 200
    var textRetention: TimeInterval = 0
    var imageRetention: TimeInterval = 0
    /// Whether this Mac has a saved Supabase connection, even if it is offline.
    var hasSavedConnection = false
    var currentChannelId: String?
    var now = Date()

    @MainActor
    static func current() -> ClipboardCleanupPolicy {
        let channelId = AppState.shared.derivedKeys?.channelId
        return ClipboardCleanupPolicy(
            textRetention: Preferences.shared.textRetentionPeriod,
            imageRetention: Preferences.shared.imageRetentionPeriod,
            hasSavedConnection: channelId != nil || Preferences.shared.isConfigured,
            currentChannelId: channelId
        )
    }

    /// Items still on their way to the cloud must survive cleanup, or the upload is lost.
    func isWaitingToUpload(_ item: LocalClipboardItem) -> Bool {
        guard item.isFromThisDevice else { return false }
        switch item.outboundState {
        case .uploading, .legacySyncing:
            return true
        case .pending, .retryWaiting:
            // Without a connection nothing can upload, so automatic items must not pile up.
            guard hasSavedConnection || !item.syncRequestedAutomatically else { return false }
            return item.pendingChannelId == nil
                || currentChannelId == nil
                || item.pendingChannelId == currentChannelId
        default:
            return false
        }
    }

    func isExpired(_ item: LocalClipboardItem) -> Bool {
        let retention: TimeInterval
        switch item.clipboardKind {
        case .text: retention = textRetention
        case .image: retention = imageRetention
        case .unknown: return false
        }
        return retention > 0 && item.timestamp < now.addingTimeInterval(-retention)
    }
}

enum ClipboardHistoryStore {
    @MainActor
    static func persist(
        _ item: LocalClipboardItem,
        origin: SyncEngine.PersistenceOrigin,
        context: ModelContext,
        deletedItems: DeletedItemLog = .shared,
        policy: ClipboardCleanupPolicy? = nil
    ) -> UUID? {
        let itemId = item.id
        do {
            // Inserting an existing unique ID would replace the stored item and its bookmark, so
            // a failed lookup must stop here.
            if let existing = try fetch(id: itemId, context: context) {
                AppLogger.shared.debug("Skipping duplicate item (same UUID): \(itemId)", category: .database)
                return existing.id
            }
            if origin == .cloud, deletedItems.contains(itemId) {
                AppLogger.shared.debug("Skipping item deleted on this Mac: \(itemId)", category: .database)
                return itemId
            }
            if origin == .localCapture, let match = try duplicate(of: item, context: context) {
                return try refresh(match, from: item, context: context)
            }

            context.insert(item)
            try context.save()
        } catch {
            context.rollback()
            AppLogger.shared.error("Failed to save a clipboard item", category: .database, error: error)
            return nil
        }

        if origin == .restore {
            // Cleaning up here would delete the old items the user has just asked for.
            forgetDeletion(of: itemId, in: deletedItems)
        } else {
            let policy = policy ?? .current()
            enforceHistoryLimit(context: context, policy: policy, deletedItems: deletedItems)
            performRetentionCleanup(context: context, policy: policy, deletedItems: deletedItems)
        }
        return itemId
    }

    @MainActor
    static func delete(
        id: UUID,
        context: ModelContext,
        deletedItems: DeletedItemLog = .shared
    ) throws -> Bool {
        guard let item = try fetch(id: id, context: context) else { return false }
        try delete([item], context: context, deletedItems: deletedItems)
        return true
    }

    @MainActor
    static func clearAllNonBookmarked(context: ModelContext, deletedItems: DeletedItemLog = .shared) {
        do {
            let items = try context.fetch(FetchDescriptor<LocalClipboardItem>(
                predicate: #Predicate { !$0.isBookmarked }
            ))
            try delete(items, context: context, deletedItems: deletedItems)
        } catch {
            AppLogger.shared.error("Failed to clear clipboard history", category: .database, error: error)
        }
    }

    @MainActor
    static func performRetentionCleanup(
        context: ModelContext,
        policy: ClipboardCleanupPolicy? = nil,
        deletedItems: DeletedItemLog = .shared
    ) {
        let policy = policy ?? .current()
        for (kind, retention) in [("text", policy.textRetention), ("image", policy.imageRetention)]
        where retention > 0 {
            let cutoff = policy.now.addingTimeInterval(-retention)
            do {
                let expired = try context.fetch(FetchDescriptor<LocalClipboardItem>(
                    predicate: #Predicate { item in
                        !item.isBookmarked && item.kind == kind && item.timestamp < cutoff
                    }
                ))
                try delete(
                    expired.filter { !policy.isWaitingToUpload($0) },
                    context: context,
                    deletedItems: deletedItems
                )
            } catch {
                AppLogger.shared.error("Failed to delete expired \(kind) items", category: .database, error: error)
            }
        }
    }

    /// Whether cleanup would remove a bookmarked item as soon as its star is taken away.
    @MainActor
    static func wouldBeRemovedWithoutBookmark(
        _ item: LocalClipboardItem,
        context: ModelContext,
        policy: ClipboardCleanupPolicy? = nil
    ) -> Bool {
        let policy = policy ?? .current()
        if policy.isWaitingToUpload(item) { return false }
        if policy.isExpired(item) { return true }
        let timestamp = item.timestamp
        let newer = try? context.fetchCount(FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { !$0.isBookmarked && $0.timestamp >= timestamp }
        ))
        // Prefer an unnecessary question over an unexpected deletion.
        return (newer ?? .max) >= policy.historyLimit
    }

    // MARK: - Internals

    @MainActor
    private static func fetch(id: UUID, context: ModelContext) throws -> LocalClipboardItem? {
        try context.fetch(FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == id })).first
    }

    @MainActor
    private static func duplicate(
        of item: LocalClipboardItem,
        context: ModelContext
    ) throws -> LocalClipboardItem? {
        guard let hash = item.contentHash, !hash.isEmpty else { return nil }
        var matches = try context.fetch(FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { $0.contentHash == hash }
        ))
        if matches.isEmpty { matches = try sameTextIgnoringItsEnd(as: item, context: context) }
        return matches.first(where: \.isBookmarked) ?? matches.first
    }

    /// Some apps copy text with a space at the end and then once more without it. Both look the
    /// same in the list, so they count as one item.
    @MainActor
    private static func sameTextIgnoringItsEnd(
        as item: LocalClipboardItem,
        context: ModelContext
    ) throws -> [LocalClipboardItem] {
        guard let text = textWithoutTrailingSpace(item), !text.isEmpty else { return [] }
        // A saved preview is cut at 100 characters; a shorter start finds it in every case.
        let start = String(text.prefix(90)), kind = item.kind
        return try context.fetch(FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { $0.kind == kind && $0.preview.starts(with: start) },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )).filter { textWithoutTrailingSpace($0) == text }
    }

    @MainActor
    private static func textWithoutTrailingSpace(_ item: LocalClipboardItem) -> String? {
        guard item.clipboardKind == .text, let data = item.rawData,
              let text = String(data: data, encoding: .utf8) else { return nil }
        guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return "" }
        return String(text[...last])
    }

    @MainActor
    private static func refresh(
        _ match: LocalClipboardItem,
        from item: LocalClipboardItem,
        context: ModelContext
    ) throws -> UUID {
        match.timestamp = max(match.timestamp, item.timestamp)
        match.sourceDevice = item.sourceDevice
        match.isFromThisDevice = true
        let isSameContent = match.contentHash == item.contentHash || match.rawData == item.rawData
        if isSameContent || mayReplaceContent(of: match) {
            match.preview = item.preview
            // Equal content is not written again.
            if match.rawData == nil || !isSameContent {
                match.rawData = item.rawData
                match.contentHash = item.contentHash
            }
            // Copying a bookmark again as plain text must not remove its saved formatting.
            if item.rtfData != nil || !match.isBookmarked { match.rtfData = item.rtfData }
            match.thumbnailData = item.thumbnailData ?? match.thumbnailData
            match.mimeType = item.mimeType
        }
        try context.save()
        AppLogger.shared.debug("Dedup: updated existing local item with matching content", category: .database)
        return match.id
    }

    /// A bookmark keeps exactly what was saved. An item that is queued, uploaded or already
    /// encrypted must stay equal to its cloud copy.
    @MainActor
    private static func mayReplaceContent(of item: LocalClipboardItem) -> Bool {
        !item.isBookmarked
            && item.outboundState == .local
            && item.pendingCiphertext == nil
            && item.pendingEncryptedImage == nil
    }

    @MainActor
    private static func enforceHistoryLimit(
        context: ModelContext,
        policy: ClipboardCleanupPolicy,
        deletedItems: DeletedItemLog
    ) {
        do {
            let unbookmarked = #Predicate<LocalClipboardItem> { !$0.isBookmarked }
            let excess = try context.fetchCount(FetchDescriptor(predicate: unbookmarked)) - policy.historyLimit
            guard excess > 0 else { return }
            var descriptor = FetchDescriptor(
                predicate: unbookmarked,
                sortBy: [SortDescriptor(\.timestamp, order: .forward)]
            )
            descriptor.fetchLimit = excess
            try delete(
                try context.fetch(descriptor).filter { !policy.isWaitingToUpload($0) },
                context: context,
                deletedItems: deletedItems
            )
        } catch {
            AppLogger.shared.error("Failed to enforce the history limit", category: .database, error: error)
        }
    }

    @MainActor
    private static func delete(
        _ items: [LocalClipboardItem],
        context: ModelContext,
        deletedItems: DeletedItemLog
    ) throws {
        guard !items.isEmpty else { return }
        let cloudIds = items.filter(mayExistInCloud).map(\.id).filter { !deletedItems.contains($0) }
        try deletedItems.add(cloudIds)
        do {
            items.forEach(context.delete)
            try context.save()
        } catch {
            context.rollback()
            try? deletedItems.remove(cloudIds)
            throw error
        }
    }

    /// A lost response can leave an uploaded item looking unsent, so any upload attempt counts.
    @MainActor
    private static func mayExistInCloud(_ item: LocalClipboardItem) -> Bool {
        if !item.isFromThisDevice || item.syncAttemptCount > 0 { return true }
        if item.pendingCiphertext != nil || item.pendingEncryptedImage != nil { return true }
        switch item.outboundState {
        case .synced, .uploading, .legacySyncing: return true
        default: return false
        }
    }

    @MainActor
    private static func forgetDeletion(of id: UUID, in log: DeletedItemLog) {
        do {
            try log.remove([id])
        } catch {
            AppLogger.shared.error("Failed to update the deleted-item log", category: .database, error: error)
        }
    }
}
