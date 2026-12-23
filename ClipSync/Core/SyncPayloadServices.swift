import CryptoKit
import Foundation

struct PreparedOutboundUpload: Sendable {
    let ciphertext: String?
    let encryptedImage: Data?
    let thumbnailCiphertext: String?
    let requiresPersistence: Bool
}

struct LocalClipboardItemFactory {
    func makeItem(
        from content: ClipboardContent,
        id: UUID,
        deviceId: UUID?,
        now: Date,
        autoSync: Bool
    ) async -> LocalClipboardItem? {
        let kind: ClipboardItemKind
        let preview: String
        let rawData: Data?
        let rtfData: Data?
        let thumbnailData: Data?
        let mimeType: String?

        switch content {
        case .text(let text, let rtf):
            kind = .text
            preview = text.count > 100 ? String(text.prefix(100)) + "..." : text
            rawData = text.data(using: .utf8)
            rtfData = rtf
            thumbnailData = nil
            mimeType = nil
        case .image(let data, let mime, let thumbnail):
            kind = .image
            preview = "Copied Image"
            rawData = data
            rtfData = nil
            thumbnailData = thumbnail
            mimeType = mime
        case .tooLarge, .unsupported:
            return nil
        }

        let canonicalBytes = ContentProcessor.canonicalBytes(for: content)
        let contentHash = await Task.detached(priority: .utility) {
            canonicalBytes.map(Self.stableHash)
        }.value
        return LocalClipboardItem(
            id: id,
            kind: kind,
            preview: preview,
            sourceDevice: deviceId?.uuidString ?? "This device",
            timestamp: now,
            isFromThisDevice: true,
            syncState: autoSync ? .pending : .local,
            contentHash: contentHash,
            syncUpdatedAt: now,
            syncRequestedAutomatically: autoSync,
            isBookmarked: false,
            rawData: rawData,
            rtfData: rtfData,
            thumbnailData: thumbnailData,
            mimeType: mimeType
        )
    }

    nonisolated static func stableHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct OutboundPayloadPreparer {
    func prepare(_ item: LocalClipboardItem, keys: DerivedKeys) async throws -> PreparedOutboundUpload {
        if item.pendingChannelId == keys.channelId {
            if item.clipboardKind == .text, let ciphertext = item.pendingCiphertext {
                return PreparedOutboundUpload(
                    ciphertext: ciphertext,
                    encryptedImage: nil,
                    thumbnailCiphertext: nil,
                    requiresPersistence: false
                )
            }
            if item.clipboardKind == .image, let image = item.pendingEncryptedImage {
                return PreparedOutboundUpload(
                    ciphertext: nil,
                    encryptedImage: image,
                    thumbnailCiphertext: item.pendingThumbnailCiphertext,
                    requiresPersistence: false
                )
            }
        }
        if let pendingChannelId = item.pendingChannelId, pendingChannelId != keys.channelId {
            throw OutboundQueueError.channelChanged
        }
        guard let rawData = item.rawData,
              item.clipboardKind == .text || item.clipboardKind == .image else {
            throw ClipboardRepositoryError.invalidUploadPayload
        }
        let kind = item.clipboardKind
        let thumbnail = item.thumbnailData
        return try await Task.detached(priority: .utility) {
            if kind == .text {
                return PreparedOutboundUpload(
                    ciphertext: try Encryption.encrypt(rawData, using: keys.encryptionKey)
                        .base64EncodedString(),
                    encryptedImage: nil,
                    thumbnailCiphertext: nil,
                    requiresPersistence: true
                )
            }
            return PreparedOutboundUpload(
                ciphertext: nil,
                encryptedImage: try Encryption.encrypt(rawData, using: keys.encryptionKey),
                thumbnailCiphertext: try thumbnail.map {
                    try Encryption.encrypt($0, using: keys.encryptionKey).base64EncodedString()
                },
                requiresPersistence: true
            )
        }.value
    }
}

struct InboundPayloadDecoder {
    let repository: any ClipboardRepositoryProtocol

    func decode(
        _ record: ClipboardItemRecord,
        keys: DerivedKeys,
        currentDeviceId: UUID?
    ) async throws -> LocalClipboardItem {
        guard record.payloadVersion == 1 else {
            throw InboundSyncError.unsupportedPayloadVersion(record.payloadVersion)
        }
        let kind = ClipboardItemKind(persistedValue: record.kind)
        let rawData: Data
        let preview: String
        let thumbnail: Data?

        switch kind {
        case .text:
            guard let ciphertext = record.ciphertext,
                  let encrypted = Data(base64Encoded: ciphertext) else {
                throw InboundSyncError.invalidTextPayload
            }
            do { rawData = try Encryption.decrypt(encrypted, using: keys.encryptionKey) }
            catch { throw InboundSyncError.corruptPayload }
            guard let text = String(data: rawData, encoding: .utf8) else {
                throw InboundSyncError.invalidTextPayload
            }
            preview = text.count > 100 ? String(text.prefix(100)) + "..." : text
            thumbnail = nil
        case .image:
            guard let path = record.imagePath else { throw InboundSyncError.missingImagePath }
            let encrypted: Data
            do { encrypted = try await repository.downloadImage(path: path) }
            catch where SupabaseFailure.isMissingObject(error) { throw InboundSyncError.missingCloudImage }
            do { rawData = try Encryption.decrypt(encrypted, using: keys.encryptionKey) }
            catch { throw InboundSyncError.corruptPayload }
            guard let validated = await ContentProcessor.validateInboundImageAsync(
                rawData,
                mimeType: record.mimeType
            ) else { throw InboundSyncError.invalidImagePayload }
            preview = "Received Image"
            thumbnail = validated
        case .unknown(let value):
            throw InboundSyncError.unsupportedKind(value)
        }

        return LocalClipboardItem(
            id: record.id,
            kind: kind,
            preview: preview,
            sourceDevice: record.deviceId.uuidString,
            timestamp: record.createdAt,
            isFromThisDevice: record.deviceId == currentDeviceId,
            syncState: .synced,
            contentHash: LocalClipboardItemFactory.stableHash(rawData),
            isBookmarked: false,
            rawData: rawData,
            thumbnailData: thumbnail,
            mimeType: record.mimeType
        )
    }
}

enum InboundSyncError: LocalizedError {
    case invalidTextPayload
    case invalidImagePayload
    case missingImagePath
    case missingCloudImage
    case unsupportedKind(String)
    case unsupportedPayloadVersion(Int16)
    case corruptPayload
    case localPersistenceFailed
    case permanentFailureRequiresAcknowledgement
    case retryScheduled(Date)
    case cursorPersistenceFailed

    var failureKind: InboundItemJournal.FailureKind {
        switch self {
        case .unsupportedKind, .unsupportedPayloadVersion: .incompatible
        case .invalidTextPayload, .invalidImagePayload, .missingImagePath, .corruptPayload: .corrupt
        case .missingCloudImage, .localPersistenceFailed, .permanentFailureRequiresAcknowledgement, .retryScheduled,
             .cursorPersistenceFailed: .retryable
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidTextPayload: "The incoming text payload is missing or invalid."
        case .invalidImagePayload: "The incoming image payload is malformed, unsupported, oversized, or does not match its declared MIME type."
        case .missingImagePath: "The incoming image has no storage path."
        case .missingCloudImage: "This image is no longer in cloud storage."
        case .unsupportedKind(let kind): "Unsupported incoming clipboard kind: \(kind)."
        case .unsupportedPayloadVersion(let version): "Clipboard payload version \(version) requires a newer ClipSync build."
        case .corruptPayload: "The encrypted clipboard payload is corrupt or cannot be authenticated."
        case .localPersistenceFailed: "The incoming clipboard item could not be saved locally."
        case .permanentFailureRequiresAcknowledgement: "A corrupt or incompatible clipboard item requires acknowledgement before catch-up can continue."
        case .retryScheduled(let date): "The incoming clipboard item is scheduled to retry at \(date.formatted())."
        case .cursorPersistenceFailed: "ClipSync could not durably advance the inbound sync cursor."
        }
    }
}
