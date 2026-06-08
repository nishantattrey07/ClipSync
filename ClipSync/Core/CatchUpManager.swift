import Foundation


@MainActor
public final class CatchUpManager {
    public init() {}
    
    /// Fetches only items we haven't seen yet by using the stored sync cursor.
    /// On first run (no stored ID), fetches the last 50 items.
    /// After processing, the caller should update `SyncCursorStore`.
    public func catchUp(
        channelId: String,
        deviceId: String
    ) async throws -> [ClipboardItemRecord] {
        let cursor = SyncCursorStore.shared.load()
        let lastSeenId = cursor?.id ?? Preferences.shared.lastSeenItemId.flatMap(UUID.init(uuidString:))
        
        var items = try await ClipboardRepository.shared.getClipboardItems(
            channelId: channelId,
            limit: 50,
            afterId: lastSeenId
        )
        
        // If the cursor row was deleted server-side, the ID-based RPC returns no rows.
        // Recover by fetching the latest page and filtering against the stored timestamp.
        if items.isEmpty, let cursor {
            AppLogger.shared.warning(
                "CatchUp: cursor item may have been deleted, recovering from timestamp",
                category: .sync
            )
            items = try await ClipboardRepository.shared.getClipboardItems(
                channelId: channelId,
                limit: 50,
                afterId: nil
            ).filter { $0.createdAt > cursor.createdAt }
        }
        
        AppLogger.shared.info(
            "CatchUp: fetched \(items.count) items (afterId: \(lastSeenId?.uuidString ?? "nil"))",
            category: .sync
        )
        
        return items
    }
}
