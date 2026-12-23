import Foundation
import Combine

public enum SharedItemFailure: Equatable {
    case retryable(message: String, nextRetryAt: Date?)
    case corrupt(message: String)
    case incompatible(message: String)
    case acknowledged(message: String)

    public var message: String {
        switch self {
        case .retryable(let message, _), .corrupt(let message),
             .incompatible(let message), .acknowledged(let message):
            return message
        }
    }
}

public struct SharedClipboardItem: Identifiable, Equatable {
    public let id: UUID
    public let kind: ClipboardItemKind
    public let deviceId: UUID
    public let timestamp: Date
    public let payloadVersion: Int16
    public let imagePath: String?
    public let mimeType: String?
    public var preview: String
    public var rawData: Data?
    public var thumbnailData: Data?
    public var failure: SharedItemFailure? = nil

    public var hasFullContent: Bool {
        rawData != nil
    }
}

public struct SharedLocalAvailability: Equatable {
    public var available: Bool
    public var bookmarked: Bool

    public static let unavailable = SharedLocalAvailability(available: false, bookmarked: false)
}

@MainActor
public final class SharedLocalAvailabilityIndex: ObservableObject {
    @Published public private(set) var states: [UUID: SharedLocalAvailability] = [:]

    public init() {}

    public func rebuild(from items: [LocalClipboardItem]) {
        states = Dictionary(uniqueKeysWithValues: items.map {
            (
                $0.id,
                SharedLocalAvailability(available: true, bookmarked: $0.isBookmarked)
            )
        })
    }

    public func state(for id: UUID) -> SharedLocalAvailability {
        states[id] ?? .unavailable
    }

    public func markAvailable(id: UUID, bookmarked: Bool) {
        states[id] = SharedLocalAvailability(available: true, bookmarked: bookmarked)
    }
}

@MainActor
public final class SharedItemsStore: ObservableObject {
    public static let shared = SharedItemsStore()

    @Published public private(set) var items: [SharedClipboardItem] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var hasMore = true
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var deviceFilter: UUID?

    private let repository: any ClipboardRepositoryProtocol
    private var keys: DerivedKeys?
    private var cursor: (timestampMicroseconds: Int64, id: UUID)?
    private let pageSize = 50
    private var queryGeneration: UInt64 = 0
    private var loadingGeneration: UInt64?

    init(repository: (any ClipboardRepositoryProtocol)? = nil) {
        self.repository = repository ?? ClipboardRepository.shared
    }

    public func configure(keys: DerivedKeys) {
        if self.keys?.channelId != keys.channelId {
            invalidateQuery()
            items = []
            cursor = nil
            deviceFilter = nil
            hasMore = true
            errorMessage = nil
        }
        self.keys = keys
    }

    public func resetConnection() {
        invalidateQuery()
        keys = nil
        items = []
        cursor = nil
        deviceFilter = nil
        hasMore = true
        errorMessage = nil
    }

    public func loadInitial(deviceFilter: UUID? = nil) async {
        guard let keys else { return }
        invalidateQuery()
        let generation = queryGeneration
        // Refreshing the same list keeps it on screen, including when the fetch fails.
        if self.deviceFilter != deviceFilter {
            self.deviceFilter = deviceFilter
            items = []
            cursor = nil
            hasMore = true
            errorMessage = nil
        }
        await loadPage(
            generation: generation,
            channelId: keys.channelId,
            deviceFilter: deviceFilter,
            cursor: nil
        )
    }

    public func loadNextPage() async {
        guard hasMore, let keys else { return }
        let generation = queryGeneration
        guard loadingGeneration != generation else { return }
        await loadPage(
            generation: generation,
            channelId: keys.channelId,
            deviceFilter: deviceFilter,
            cursor: cursor
        )
    }

    private func loadPage(
        generation: UInt64,
        channelId: String,
        deviceFilter: UUID?,
        cursor requestCursor: (timestampMicroseconds: Int64, id: UUID)?
    ) async {
        guard generation == queryGeneration else { return }
        loadingGeneration = generation
        isLoading = true
        defer {
            if generation == queryGeneration, loadingGeneration == generation {
                loadingGeneration = nil
                isLoading = false
            }
        }

        do {
            let records = try await repository.fetchCloudItems(
                channelId: channelId,
                limit: pageSize,
                beforeTimestampMicroseconds: requestCursor?.timestampMicroseconds,
                beforeId: requestCursor?.id,
                deviceId: deviceFilter
            )
            guard generation == queryGeneration,
                  let currentKeys = keys,
                  currentKeys.channelId == channelId,
                  self.deviceFilter == deviceFilter else { return }
            for record in records {
                merge(decode(record, using: currentKeys))
            }
            if let oldest = records.last {
                cursor = (ServerDate.microseconds(since1970: oldest.createdAt), oldest.id)
            }
            hasMore = records.count == pageSize
            errorMessage = nil
        } catch {
            guard generation == queryGeneration else { return }
            errorMessage = error.localizedDescription
            AppLogger.shared.error("Shared items fetch failed", category: .sync, error: error)
        }
    }

    public func applyRealtime(_ record: ClipboardItemRecord) {
        guard let keys, record.channelId == keys.channelId else { return }
        guard deviceFilter == nil || deviceFilter == record.deviceId else { return }
        merge(decode(record, using: keys))
    }

    public func item(id: UUID) -> SharedClipboardItem? {
        items.first { $0.id == id }
    }

    public func setInboundFailure(id: UUID, failure: SharedItemFailure) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].failure = failure
    }

    public func clearInboundFailure(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].failure = nil
    }

    public func ensureFullContent(id: UUID) async throws -> SharedClipboardItem {
        guard let keys else { throw SharedItemsError.notConfigured }
        guard var item = item(id: id) else { throw SharedItemsError.itemMissing }
        if item.rawData != nil { return item }
        guard item.kind == .image, let imagePath = item.imagePath else {
            throw SharedItemsError.contentUnavailable
        }

        let encrypted = try await repository.downloadImage(path: imagePath)
        item.rawData = try Encryption.decrypt(encrypted, using: keys.encryptionKey)
        if item.thumbnailData == nil, let rawData = item.rawData {
            item.thumbnailData = await ContentProcessor.generateThumbnailAsync(from: rawData)
        }
        // The list may belong to another channel by now, or to none.
        if self.keys?.channelId == keys.channelId { merge(item) }
        return item
    }

    private func decode(_ record: ClipboardItemRecord, using keys: DerivedKeys) -> SharedClipboardItem {
        guard record.payloadVersion == 1 else {
            return SharedClipboardItem(
                id: record.id,
                kind: ClipboardItemKind(persistedValue: record.kind),
                deviceId: record.deviceId,
                timestamp: record.createdAt,
                payloadVersion: record.payloadVersion,
                imagePath: record.imagePath,
                mimeType: record.mimeType,
                preview: "Newer ClipSync version required",
                rawData: nil,
                thumbnailData: nil
            )
        }

        let kind = ClipboardItemKind(persistedValue: record.kind)
        var preview = kind == .text ? "Encrypted text" : "Image"
        var rawData: Data?
        var thumbnailData: Data?

        if kind == .text,
           let ciphertext = record.ciphertext,
           let encrypted = Data(base64Encoded: ciphertext),
           let decrypted = try? Encryption.decrypt(encrypted, using: keys.encryptionKey) {
            rawData = decrypted
            if let text = String(data: decrypted, encoding: .utf8) {
                preview = text.count > 100 ? String(text.prefix(100)) + "..." : text
            }
        }

        if kind == .image,
           let ciphertext = record.thumbnailCiphertext,
           let encrypted = Data(base64Encoded: ciphertext) {
            thumbnailData = try? Encryption.decrypt(encrypted, using: keys.encryptionKey)
        }

        return SharedClipboardItem(
            id: record.id,
            kind: kind,
            deviceId: record.deviceId,
            timestamp: record.createdAt,
            payloadVersion: record.payloadVersion,
            imagePath: record.imagePath,
            mimeType: record.mimeType,
            preview: preview,
            rawData: rawData,
            thumbnailData: thumbnailData
        )
    }

    private func merge(_ item: SharedClipboardItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            var replacement = item
            if replacement.rawData == nil {
                replacement.rawData = items[index].rawData
            }
            if replacement.thumbnailData == nil {
                replacement.thumbnailData = items[index].thumbnailData
            }
            if replacement.failure == nil {
                replacement.failure = items[index].failure
            }
            items[index] = replacement
        } else {
            items.append(item)
        }
        items.sort {
            if $0.timestamp != $1.timestamp { return $0.timestamp > $1.timestamp }
            return $0.id.uuidString > $1.id.uuidString
        }
    }

#if DEBUG
    func mergeForTesting(_ item: SharedClipboardItem) {
        merge(item)
    }

    var queryGenerationForTesting: UInt64 { queryGeneration }
#endif

    private func invalidateQuery() {
        queryGeneration &+= 1
        loadingGeneration = nil
        isLoading = false
    }
}

public enum SharedItemsError: LocalizedError {
    case notConfigured
    case itemMissing
    case contentUnavailable

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "Shared clipboard is not configured."
        case .itemMissing: return "The shared item is no longer available."
        case .contentUnavailable: return "The shared item's content is unavailable."
        }
    }
}
