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

public enum ClipSyncSchemaV2: VersionedSchema {
    public static let versionIdentifier = Schema.Version(2, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [LocalClipboardItem.self]
    }

    @Model
    public final class LocalClipboardItem {
        @Attribute(.unique) public var id: UUID
        public private(set) var kind: String
        public var preview: String

        public var sourceDevice: String
        public var timestamp: Date
        public var isFromThisDevice: Bool

        public private(set) var syncState: String
        public var syncError: String?
        public var syncedAt: Date?
        public var contentHash: String?
        public var syncAttemptCount: Int = 0
        public var syncNextRetryAt: Date?
        public var syncUpdatedAt: Date?
        public var syncRequestedAutomatically: Bool = false

        public var pendingChannelId: String?
        public var pendingCiphertext: String?
        @Attribute(.externalStorage) public var pendingEncryptedImage: Data?
        public var pendingThumbnailCiphertext: String?

        public var isBookmarked: Bool

        @Attribute(.externalStorage) public var rawData: Data?
        public var rtfData: Data?
        public var thumbnailData: Data?
        public var mimeType: String?

        public init(
            id: UUID = UUID(),
            kind: ClipboardItemKind,
            preview: String,
            sourceDevice: String,
            timestamp: Date = Date(),
            isFromThisDevice: Bool,
            syncState: OutboundSyncState = .local,
            syncError: String? = nil,
            syncedAt: Date? = nil,
            contentHash: String? = nil,
            syncAttemptCount: Int = 0,
            syncNextRetryAt: Date? = nil,
            syncUpdatedAt: Date? = nil,
            syncRequestedAutomatically: Bool = false,
            pendingChannelId: String? = nil,
            pendingCiphertext: String? = nil,
            pendingEncryptedImage: Data? = nil,
            pendingThumbnailCiphertext: String? = nil,
            isBookmarked: Bool = false,
            rawData: Data? = nil,
            rtfData: Data? = nil,
            thumbnailData: Data? = nil,
            mimeType: String? = nil
        ) {
            self.id = id
            self.kind = kind.persistedValue
            self.preview = preview
            self.sourceDevice = sourceDevice
            self.timestamp = timestamp
            self.isFromThisDevice = isFromThisDevice
            self.syncState = syncState.persistedValue
            self.syncError = syncError
            self.syncedAt = syncedAt
            self.contentHash = contentHash
            self.syncAttemptCount = syncAttemptCount
            self.syncNextRetryAt = syncNextRetryAt
            self.syncUpdatedAt = syncUpdatedAt
            self.syncRequestedAutomatically = syncRequestedAutomatically
            self.pendingChannelId = pendingChannelId
            self.pendingCiphertext = pendingCiphertext
            self.pendingEncryptedImage = pendingEncryptedImage
            self.pendingThumbnailCiphertext = pendingThumbnailCiphertext
            self.isBookmarked = isBookmarked
            self.rawData = rawData
            self.rtfData = rtfData
            self.thumbnailData = thumbnailData
            self.mimeType = mimeType
        }
    }
}

public typealias LocalClipboardItem = ClipSyncSchemaV2.LocalClipboardItem

extension ClipSyncSchemaV2.LocalClipboardItem {
    public var clipboardKind: ClipboardItemKind {
        ClipboardItemKind(persistedValue: kind)
    }

    public var outboundState: OutboundSyncState {
        OutboundSyncState(persistedValue: syncState)
    }

    public func transitionSyncState(
        _ transition: OutboundSyncTransition,
        now: Date = Date()
    ) throws {
        let current = outboundState
        guard let next = OutboundQueueStateMachine.nextState(from: current, via: transition) else {
            throw OutboundSyncTransitionError.illegalTransition(
                from: current,
                event: transition.name
            )
        }

        syncState = next.persistedValue

        switch transition {
        case .cancel:
            syncError = nil
            syncNextRetryAt = nil
            syncAttemptCount = 0
            syncRequestedAutomatically = false
            syncedAt = nil
        case .queueManual:
            syncError = nil
            syncNextRetryAt = nil
            syncAttemptCount = 0
            syncRequestedAutomatically = false
        case .queueAutomatic:
            syncError = nil
            syncNextRetryAt = nil
            syncAttemptCount = 0
            syncRequestedAutomatically = true
        case .beginUpload:
            syncAttemptCount += 1
            syncNextRetryAt = nil
            syncError = nil
        case .uploadSucceeded:
            syncError = nil
            syncNextRetryAt = nil
            syncedAt = now
        case .scheduleRetry(let message, let retryAt):
            syncAttemptCount = max(1, syncAttemptCount)
            syncError = message
            syncNextRetryAt = retryAt
        case .failTerminal(let message):
            syncError = message
            syncNextRetryAt = nil
        }

        syncUpdatedAt = now
    }

    @discardableResult
    public func recoverInterruptedSyncIfNeeded(now: Date = Date()) -> Bool {
        guard let recovered = OutboundQueueStateMachine.recoveredState(from: outboundState) else {
            return false
        }
        syncState = recovered.persistedValue
        syncNextRetryAt = nil
        syncUpdatedAt = now
        return true
    }
}
