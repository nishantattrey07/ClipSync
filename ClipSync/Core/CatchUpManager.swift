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

        guard let cursor else {
            let items = try await ClipboardRepository.shared.getClipboardItems(
                channelId: channelId,
                limit: 50,
                afterId: nil
            )
            AppLogger.shared.info(
                "CatchUp: first sync fetched \(items.count) recent items",
                category: .sync
            )
            return items
        }

        var items: [ClipboardItemRecord] = []
        var beforeTimestamp: Date?

        // Walk newest-to-oldest until the saved cursor boundary is reached. This
        // prevents more than 50 missed records from being skipped permanently.
        while true {
            let page = try await ClipboardRepository.shared.fetchCloudItems(
                channelId: channelId,
                limit: 50,
                beforeTimestamp: beforeTimestamp
            )
            guard !page.isEmpty else { break }

            items.append(contentsOf: page.filter { record in
                record.id != cursor.id && record.createdAt >= cursor.createdAt
            })

            let reachedCursor = page.contains { record in
                record.id == cursor.id || record.createdAt < cursor.createdAt
            }
            if reachedCursor || page.count < 50 { break }

            guard let oldestTimestamp = page.last?.createdAt,
                  oldestTimestamp != beforeTimestamp else {
                break
            }
            beforeTimestamp = oldestTimestamp
        }

        // A record can only appear once, but de-duplicate defensively if the cloud
        // changes while pages are being fetched.
        var seenIds = Set<UUID>()
        items = items.filter { seenIds.insert($0.id).inserted }
            .sorted { $0.createdAt > $1.createdAt }

        AppLogger.shared.info(
            "CatchUp: fetched \(items.count) items (afterId: \(lastSeenId?.uuidString ?? "nil"))",
            category: .sync
        )

        return items
    }
}
