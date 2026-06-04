import Foundation


@MainActor
public final class CatchUpManager {
    public init() {}
    
    /// Fetches only items we haven't seen yet by using the stored `lastSeenItemId`.
    /// On first run (no stored ID), fetches the last 50 items.
    /// After processing, the caller should update `Preferences.shared.lastSeenItemId`.
    public func catchUp(
        channelId: String,
        deviceId: String
    ) async throws -> [ClipboardItemRecord] {
        let lastSeenId: UUID?
        if let storedId = Preferences.shared.lastSeenItemId {
            lastSeenId = UUID(uuidString: storedId)
        } else {
            lastSeenId = nil
        }
        
        let items = try await ClipboardRepository.shared.getClipboardItems(
            channelId: channelId,
            limit: 50,
            afterId: lastSeenId
        )
        
        AppLogger.shared.info(
            "CatchUp: fetched \(items.count) items (afterId: \(lastSeenId?.uuidString ?? "nil"))",
            category: .sync
        )
        
        return items
    }
}
