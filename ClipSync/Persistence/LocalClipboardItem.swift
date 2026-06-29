import Foundation
import SwiftData

public enum ClipSyncSchemaV1: VersionedSchema {
    public static let versionIdentifier = Schema.Version(1, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [LocalClipboardItem.self]
    }

    @Model
    public final class LocalClipboardItem {
        @Attribute(.unique) public var id: UUID
        public var kind: String // "text" | "image"
        public var preview: String

        public var sourceDevice: String
        public var timestamp: Date
        public var isFromThisDevice: Bool

        public var syncState: String
        public var syncError: String?
        public var syncedAt: Date?
        public var contentHash: String?

        public var isBookmarked: Bool

        @Attribute(.externalStorage) public var rawData: Data?
        public var rtfData: Data?
        public var thumbnailData: Data?
        public var mimeType: String?

        public init(
            id: UUID = UUID(),
            kind: String,
            preview: String,
            sourceDevice: String,
            timestamp: Date = Date(),
            isFromThisDevice: Bool,
            syncState: String = "local",
            syncError: String? = nil,
            syncedAt: Date? = nil,
            contentHash: String? = nil,
            isBookmarked: Bool = false,
            rawData: Data? = nil,
            rtfData: Data? = nil,
            thumbnailData: Data? = nil,
            mimeType: String? = nil
        ) {
            self.id = id
            self.kind = kind
            self.preview = preview
            self.sourceDevice = sourceDevice
            self.timestamp = timestamp
            self.isFromThisDevice = isFromThisDevice
            self.syncState = syncState
            self.syncError = syncError
            self.syncedAt = syncedAt
            self.contentHash = contentHash
            self.isBookmarked = isBookmarked
            self.rawData = rawData
            self.rtfData = rtfData
            self.thumbnailData = thumbnailData
            self.mimeType = mimeType
        }
    }
}

public typealias LocalClipboardItem = ClipSyncSchemaV1.LocalClipboardItem
