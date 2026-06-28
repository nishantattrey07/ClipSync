import Foundation


@MainActor
public final class CatchUpManager {
    public init() {}
    
    /// Fetches only items we haven't seen yet by using the stored sync cursor.
    /// On first run (no stored ID), fetches the last 50 items.
    /// After processing, the caller should update `SyncCursorStore`.
    public func catchUp(
        channelId: String
    ) async throws -> [ClipboardItemRecord] {
        let cursor = SyncCursorStore.shared.load()
        let lastSeenId = cursor?.id ?? Preferences.shared.lastSeenItemId.flatMap(UUID.init(uuidString:))

        guard let cursor else {
            let items = try await ClipboardRepository.shared.fetchCloudItems(
                channelId: channelId,
                limit: 50
            )
            AppLogger.shared.info(
                "CatchUp: first sync fetched \(items.count) recent items",
                category: .sync
            )
            return items
        }

        var items: [ClipboardItemRecord] = []
        var beforeTimestamp: Date?
        var beforeId: UUID?

        // Walk newest-to-oldest until the saved cursor boundary is reached. This
        // prevents more than 50 missed records from being skipped permanently.
        while true {
            let page = try await ClipboardRepository.shared.fetchCloudItems(
                channelId: channelId,
                limit: 50,
                beforeTimestamp: beforeTimestamp,
                beforeId: beforeId
            )
            guard !page.isEmpty else { break }

            items.append(contentsOf: page.filter { record in
                Self.isNewer(timestamp: record.createdAt, id: record.id, than: cursor)
            })

            let reachedCursor = page.contains { record in
                record.id == cursor.id
                    || record.createdAt < cursor.createdAt
                    || (record.createdAt == cursor.createdAt
                        && record.id.uuidString < cursor.id.uuidString)
            }
            if reachedCursor || page.count < 50 { break }

            guard let oldest = page.last,
                  oldest.createdAt != beforeTimestamp || oldest.id != beforeId else {
                break
            }
            beforeTimestamp = oldest.createdAt
            beforeId = oldest.id
        }

        // A record can only appear once, but de-duplicate defensively if the cloud
        // changes while pages are being fetched.
        var seenIds = Set<UUID>()
        items = items.filter { seenIds.insert($0.id).inserted }
            .sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
                return $0.id.uuidString > $1.id.uuidString
            }

        AppLogger.shared.info(
            "CatchUp: fetched \(items.count) items (afterId: \(lastSeenId?.uuidString ?? "nil"))",
            category: .sync
        )

        return items
    }

    static func isNewer(timestamp: Date, id: UUID, than cursor: SyncCursor) -> Bool {
        timestamp > cursor.createdAt
            || (timestamp == cursor.createdAt && id.uuidString > cursor.id.uuidString)
    }
}
