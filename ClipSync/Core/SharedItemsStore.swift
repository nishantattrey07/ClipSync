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
    public let kind: String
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
        kind == "text" ? rawData != nil : rawData != nil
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

    private let repository: ClipboardRepository
    private var keys: DerivedKeys?
    private var cursor: (timestamp: Date, id: UUID)?
    private let pageSize = 50

    public init(repository: ClipboardRepository? = nil) {
        self.repository = repository ?? .shared
    }

    public func configure(keys: DerivedKeys) {
        self.keys = keys
    }

    public func resetConnection() {
        keys = nil
        items = []
        cursor = nil
        deviceFilter = nil
        hasMore = true
        errorMessage = nil
    }

    public func loadInitial(deviceFilter: UUID? = nil) async {
        guard keys != nil else { return }
        self.deviceFilter = deviceFilter
        items = []
        cursor = nil
        hasMore = true
        await loadNextPage()
    }

    public func loadNextPage() async {
        guard !isLoading, hasMore, let keys else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            let records = try await repository.fetchCloudItems(
                channelId: keys.channelId,
                limit: pageSize,
                beforeTimestamp: cursor?.timestamp,
                beforeId: cursor?.id,
                deviceId: deviceFilter
            )
            for record in records {
                merge(decode(record, using: keys))
            }
            if let oldest = records.last {
                cursor = (oldest.createdAt, oldest.id)
            }
            hasMore = records.count == pageSize
            errorMessage = nil
        } catch {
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
        guard item.kind == "image", let imagePath = item.imagePath else {
            throw SharedItemsError.contentUnavailable
        }

        let encrypted = try await repository.downloadImage(path: imagePath)
        item.rawData = try Encryption.decrypt(encrypted, using: keys.encryptionKey)
        if item.thumbnailData == nil, let rawData = item.rawData {
            item.thumbnailData = ContentProcessor.generateThumbnail(from: rawData)
        }
        merge(item)
        return item
    }

    private func decode(_ record: ClipboardItemRecord, using keys: DerivedKeys) -> SharedClipboardItem {
        guard record.payloadVersion == 1 else {
            return SharedClipboardItem(
                id: record.id,
                kind: record.kind,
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

        var preview = record.kind == "text" ? "Encrypted text" : "Image"
        var rawData: Data?
        var thumbnailData: Data?

        if record.kind == "text",
           let ciphertext = record.ciphertext,
           let encrypted = Data(base64Encoded: ciphertext),
           let decrypted = try? Encryption.decrypt(encrypted, using: keys.encryptionKey) {
            rawData = decrypted
            if let text = String(data: decrypted, encoding: .utf8) {
                preview = text.count > 100 ? String(text.prefix(100)) + "..." : text
            }
        }

        if record.kind == "image",
           let ciphertext = record.thumbnailCiphertext,
           let encrypted = Data(base64Encoded: ciphertext) {
            thumbnailData = try? Encryption.decrypt(encrypted, using: keys.encryptionKey)
        }

        return SharedClipboardItem(
            id: record.id,
            kind: record.kind,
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

    func mergeForTesting(_ item: SharedClipboardItem) {
        merge(item)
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
