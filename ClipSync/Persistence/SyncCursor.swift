import Foundation

public struct SyncCursor: Codable, Equatable {
    public static let currentFormatVersion = 3

    public let formatVersion: Int
    public let channelId: String
    public let createdAtMicroseconds: Int64
    public let id: UUID

    public var createdAt: Date {
        ServerDate.date(fromMicroseconds: createdAtMicroseconds)
    }

    public init(
        channelId: String,
        createdAt: Date,
        id: UUID,
        formatVersion: Int = SyncCursor.currentFormatVersion
    ) {
        self.init(
            channelId: channelId,
            createdAtMicroseconds: ServerDate.microseconds(since1970: createdAt),
            id: id,
            formatVersion: formatVersion
        )
    }

    public init(
        channelId: String,
        createdAtMicroseconds: Int64,
        id: UUID,
        formatVersion: Int = SyncCursor.currentFormatVersion
    ) {
        self.formatVersion = formatVersion
        self.channelId = channelId
        self.createdAtMicroseconds = createdAtMicroseconds
        self.id = id
    }
}

public final class SyncCursorStore {
    public static let shared = SyncCursorStore()

    private struct V2Cursor: Codable {
        let formatVersion: Int
        let channelId: String
        let createdAt: Date
        let id: UUID
    }

    private let defaults: UserDefaults
    private let currentKeyPrefix: String
    private let v2KeyPrefix: String
    private let v2ArchiveKeyPrefix: String
    private let legacyKey: String
    private let legacyArchiveKey: String

    init(
        defaults: UserDefaults = .standard,
        currentKeyPrefix: String = "syncCursor.v3.",
        v2KeyPrefix: String = "syncCursor.v2.",
        v2ArchiveKeyPrefix: String = "syncCursor.v2.archive.",
        legacyKey: String = "syncCursor",
        legacyArchiveKey: String = "syncCursor.legacy.v1"
    ) {
        self.defaults = defaults
        self.currentKeyPrefix = currentKeyPrefix
        self.v2KeyPrefix = v2KeyPrefix
        self.v2ArchiveKeyPrefix = v2ArchiveKeyPrefix
        self.legacyKey = legacyKey
        self.legacyArchiveKey = legacyArchiveKey
        archiveUnsafeLegacyCursorIfNeeded()
    }

    public func save(_ cursor: SyncCursor) {
        guard cursor.formatVersion == SyncCursor.currentFormatVersion,
              let encoded = try? JSONEncoder().encode(cursor) else { return }
        defaults.set(encoded, forKey: currentKey(for: cursor.channelId))
    }

    public func load(channelId: String) -> SyncCursor? {
        if let data = defaults.data(forKey: currentKey(for: channelId)),
           let cursor = try? JSONDecoder().decode(SyncCursor.self, from: data),
           cursor.formatVersion == SyncCursor.currentFormatVersion,
           cursor.channelId == channelId {
            return cursor
        }
        return migrateV2Cursor(channelId: channelId)
    }

    public func clear(channelId: String) {
        defaults.removeObject(forKey: currentKey(for: channelId))
        defaults.removeObject(forKey: v2Key(for: channelId))
    }

    private func migrateV2Cursor(channelId: String) -> SyncCursor? {
        let sourceKey = v2Key(for: channelId)
        guard let data = defaults.data(forKey: sourceKey),
              let old = try? JSONDecoder().decode(V2Cursor.self, from: data),
              old.formatVersion == 2,
              old.channelId == channelId else {
            return nil
        }

        let migrated = SyncCursor(channelId: channelId, createdAt: old.createdAt, id: old.id)
        guard let encoded = try? JSONEncoder().encode(migrated) else { return nil }
        defaults.set(encoded, forKey: currentKey(for: channelId))
        defaults.set(data, forKey: v2ArchiveKeyPrefix + channelId)
        defaults.removeObject(forKey: sourceKey)
        return migrated
    }

    private func currentKey(for channelId: String) -> String {
        currentKeyPrefix + channelId
    }

    private func v2Key(for channelId: String) -> String {
        v2KeyPrefix + channelId
    }

    private func archiveUnsafeLegacyCursorIfNeeded() {
        guard let legacyData = defaults.data(forKey: legacyKey) else { return }
        if defaults.data(forKey: legacyArchiveKey) == nil {
            defaults.set(legacyData, forKey: legacyArchiveKey)
        }
        defaults.removeObject(forKey: legacyKey)
    }
}
