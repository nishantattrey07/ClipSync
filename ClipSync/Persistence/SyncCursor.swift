import Foundation

public struct SyncCursor: Codable, Equatable {
    public static let currentFormatVersion = 2

    public let formatVersion: Int
    public let channelId: String
    public let createdAt: Date
    public let id: UUID

    public init(
        channelId: String,
        createdAt: Date,
        id: UUID,
        formatVersion: Int = SyncCursor.currentFormatVersion
    ) {
        self.formatVersion = formatVersion
        self.channelId = channelId
        self.createdAt = createdAt
        self.id = id
    }
}

public final class SyncCursorStore {
    public static let shared = SyncCursorStore()

    private let defaults: UserDefaults
    private let currentKeyPrefix: String
    private let legacyKey: String
    private let legacyArchiveKey: String

    init(
        defaults: UserDefaults = .standard,
        currentKeyPrefix: String = "syncCursor.v2.",
        legacyKey: String = "syncCursor",
        legacyArchiveKey: String = "syncCursor.legacy.v1"
    ) {
        self.defaults = defaults
        self.currentKeyPrefix = currentKeyPrefix
        self.legacyKey = legacyKey
        self.legacyArchiveKey = legacyArchiveKey
        archiveUnsafeLegacyCursorIfNeeded()
    }

    public func save(_ cursor: SyncCursor) {
        guard cursor.formatVersion == SyncCursor.currentFormatVersion,
              let encoded = try? JSONEncoder().encode(cursor) else { return }
        defaults.set(encoded, forKey: key(for: cursor.channelId))
    }

    public func load(channelId: String) -> SyncCursor? {
        guard let data = defaults.data(forKey: key(for: channelId)),
              let cursor = try? JSONDecoder().decode(SyncCursor.self, from: data),
              cursor.formatVersion == SyncCursor.currentFormatVersion,
              cursor.channelId == channelId else {
            return nil
        }
        return cursor
    }

    public func clear(channelId: String) {
        defaults.removeObject(forKey: key(for: channelId))
    }

    private func key(for channelId: String) -> String {
        currentKeyPrefix + channelId
    }

    private func archiveUnsafeLegacyCursorIfNeeded() {
        guard let legacyData = defaults.data(forKey: legacyKey) else { return }
        if defaults.data(forKey: legacyArchiveKey) == nil {
            defaults.set(legacyData, forKey: legacyArchiveKey)
        }
        defaults.removeObject(forKey: legacyKey)
    }
}
