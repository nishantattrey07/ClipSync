import Foundation
import Supabase

enum ClipboardRepositoryContract {
    struct RegisterDeviceParameters: Encodable {
        let p_channel_id: String
        let p_device_id: UUID
        let p_profile_ciphertext: String
        let p_profile_version: Int16
        let p_device_secret: String
    }

    struct ChannelParameters: Encodable {
        let p_channel_id: String
    }

    struct InsertItemParameters: Encodable {
        let p_id: UUID
        let p_channel_id: String
        let p_device_id: UUID
        let p_device_secret: String
        let p_kind: String
        let p_payload_version: Int16
        let p_ciphertext: String?
        let p_image_path: String?
        let p_thumbnail_ciphertext: String?
        let p_mime_type: String?
    }

    struct FetchPageParameters: Encodable {
        let p_channel_id: String
        let p_limit: Int
        let p_before_timestamp: String?
        let p_before_id: UUID?
        let p_device_id: UUID?
    }

    struct FetchAfterParameters: Encodable {
        let p_channel_id: String
        let p_limit: Int
        let p_after_timestamp: String?
        let p_after_id: UUID?
    }

    struct InsertItemResponse: Decodable {
        let status: String
    }

    static func decodeItems(_ data: Data) throws -> [ClipboardItemRecord] {
        try JSONDecoder().decode([ClipboardItemRecord].self, from: data)
    }

    static func decodeDevices(_ data: Data) throws -> [ClipboardDeviceRecord] {
        try JSONDecoder().decode([ClipboardDeviceRecord].self, from: data)
    }

    static func decodeInsertResult(_ data: Data) throws -> ClipboardInsertResult {
        let response = try JSONDecoder().decode(InsertItemResponse.self, from: data)
        guard let result = ClipboardInsertResult(rawValue: response.status) else {
            throw ClipboardRepositoryError.invalidInsertResult(response.status)
        }
        return result
    }
}

protocol ClipboardRepositoryProtocol: AnyObject {
    func fetchCloudItems(
        channelId: String,
        limit: Int,
        beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?,
        deviceId: UUID?
    ) async throws -> [ClipboardItemRecord]

    func downloadImage(path: String) async throws -> Data
}

protocol CatchUpRepositoryProtocol: AnyObject {
    func fetchCloudItemsAfter(
        channelId: String,
        limit: Int,
        afterTimestampMicroseconds: Int64?,
        afterId: UUID?
    ) async throws -> [ClipboardItemRecord]
}

protocol OutboundClipboardRepositoryProtocol: AnyObject {
    func insertClipboardItem(
        id: UUID,
        channelId: String,
        deviceId: UUID,
        deviceSecret: String,
        kind: String,
        payloadVersion: Int16,
        ciphertext: String?,
        imagePath: String?,
        thumbnailCiphertext: String?,
        mimeType: String?
    ) async throws -> ClipboardInsertResult

    func uploadImage(id: UUID, data: Data) async throws -> String
}

public final class ClipboardRepository: ClipboardRepositoryProtocol, CatchUpRepositoryProtocol, OutboundClipboardRepositoryProtocol {
    public static let shared = ClipboardRepository()

    private let fixedClient: SupabaseClient?

    private func getClient() throws -> SupabaseClient {
        if let fixedClient { return fixedClient }
        guard let client = SupabaseManager.shared.client else {
            throw SupabaseError.notInitialized
        }
        return client
    }

    /// - Parameter client: A client to use instead of the shared one, for checking new
    ///   credentials before they are saved.
    init(client: SupabaseClient? = nil) {
        fixedClient = client
    }

    public func registerDevice(
        channelId: String,
        deviceId: UUID,
        encryptedProfile: String,
        profileVersion: Int16,
        deviceSecret: String
    ) async throws -> ClipboardDeviceRecord {
        try await getClient().rpc(
            "register_clipboard_device",
            params: ClipboardRepositoryContract.RegisterDeviceParameters(
                p_channel_id: channelId,
                p_device_id: deviceId,
                p_profile_ciphertext: encryptedProfile,
                p_profile_version: profileVersion,
                p_device_secret: deviceSecret
            )
        ).execute()

        guard let record = try await fetchDevices(channelId: channelId)
            .first(where: { $0.deviceId == deviceId }) else {
            throw ClipboardRepositoryError.registeredDeviceMissing
        }
        return record
    }

    public func fetchDevices(channelId: String) async throws -> [ClipboardDeviceRecord] {
        let response = try await getClient().rpc(
            "get_clipboard_devices",
            params: ClipboardRepositoryContract.ChannelParameters(p_channel_id: channelId)
        ).execute()
        return try ClipboardRepositoryContract.decodeDevices(response.data)
    }

    public func insertClipboardItem(
        id: UUID,
        channelId: String,
        deviceId: UUID,
        deviceSecret: String,
        kind: String,
        payloadVersion: Int16 = 1,
        ciphertext: String?,
        imagePath: String?,
        thumbnailCiphertext: String?,
        mimeType: String?
    ) async throws -> ClipboardInsertResult {
        if let imagePath {
            try ClipboardStoragePath.validate(imagePath)
        }
        let response = try await getClient().rpc(
            "insert_clipboard_item",
            params: ClipboardRepositoryContract.InsertItemParameters(
                p_id: id,
                p_channel_id: channelId,
                p_device_id: deviceId,
                p_device_secret: deviceSecret,
                p_kind: kind,
                p_payload_version: payloadVersion,
                p_ciphertext: ciphertext,
                p_image_path: imagePath,
                p_thumbnail_ciphertext: thumbnailCiphertext,
                p_mime_type: mimeType
            )
        ).execute()
        return try ClipboardRepositoryContract.decodeInsertResult(response.data)
    }

    public func fetchCloudItems(
        channelId: String,
        limit: Int = 50,
        beforeTimestampMicroseconds: Int64? = nil,
        beforeId: UUID? = nil,
        deviceId: UUID? = nil
    ) async throws -> [ClipboardItemRecord] {
        let response = try await getClient().rpc(
            "get_clipboard_items_paginated",
            params: ClipboardRepositoryContract.FetchPageParameters(
                p_channel_id: channelId,
                p_limit: limit,
                p_before_timestamp: beforeTimestampMicroseconds.map(ServerDate.encode),
                p_before_id: beforeId,
                p_device_id: deviceId
            )
        ).execute()
        return try ClipboardRepositoryContract.decodeItems(response.data)
    }

    public func fetchCloudItemsAfter(
        channelId: String,
        limit: Int = 50,
        afterTimestampMicroseconds: Int64? = nil,
        afterId: UUID? = nil
    ) async throws -> [ClipboardItemRecord] {
        let response = try await getClient().rpc(
            "get_clipboard_items_after",
            params: ClipboardRepositoryContract.FetchAfterParameters(
                p_channel_id: channelId,
                p_limit: limit,
                p_after_timestamp: afterTimestampMicroseconds.map(ServerDate.encode),
                p_after_id: afterId
            )
        ).execute()
        return try ClipboardRepositoryContract.decodeItems(response.data)
    }

    public func uploadImage(id: UUID, data: Data) async throws -> String {
        let path = ClipboardStoragePath.make(for: id)
        do {
            _ = try await getClient().storage
                .from("clipboard-images")
                .upload(
                    path,
                    data: data,
                    options: FileOptions(contentType: "application/octet-stream")
                )
        } catch where Self.isObjectAlreadyExists(error) {
            let existing = try await getClient().storage
                .from("clipboard-images")
                .download(path: path)
            guard existing == data else {
                throw ClipboardRepositoryError.storageObjectCollision(path)
            }
            AppLogger.shared.info("Verified existing encrypted image: \(path)", category: .network)
        }
        return path
    }

    public func downloadImage(path: String) async throws -> Data {
        try ClipboardStoragePath.validate(path)
        return try await getClient().storage
            .from("clipboard-images")
            .download(path: path)
    }

    private static func isObjectAlreadyExists(_ error: Error) -> Bool {
        let message = String(describing: error).lowercased()
        return message.contains("already exists")
            || message.contains("duplicate")
            || message.contains("409")
    }
}

enum ClipboardStoragePath {
    static func make(for id: UUID) -> String {
        "\(id.uuidString).enc"
    }

    static func validate(_ path: String) throws {
        guard path.hasSuffix(".enc"),
              path.count == 40,
              !path.contains("/"),
              !path.contains("\\"),
              UUID(uuidString: String(path.dropLast(4))) != nil else {
            throw ClipboardRepositoryError.invalidStoragePath(path)
        }
    }
}

public enum ClipboardInsertResult: String {
    case inserted
    case alreadyPresent = "already_present"
}

public struct ClipboardDeviceRecord: Decodable {
    public let channelId: String
    public let deviceId: UUID
    public let profileCiphertext: String
    public let profileVersion: Int16
    public let createdAt: Date
    public let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case channelId = "channel_id"
        case deviceId = "device_id"
        case profileCiphertext = "profile_ciphertext"
        case profileVersion = "profile_version"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        channelId = try container.decode(String.self, forKey: .channelId)
        deviceId = try container.decode(UUID.self, forKey: .deviceId)
        profileCiphertext = try container.decode(String.self, forKey: .profileCiphertext)
        profileVersion = try container.decode(Int16.self, forKey: .profileVersion)
        createdAt = try ServerDate.decode(from: container, forKey: .createdAt)
        updatedAt = try ServerDate.decode(from: container, forKey: .updatedAt)
    }
}

public struct ClipboardItemRecord: Codable {
    public let id: UUID
    public let channelId: String
    public let deviceId: UUID
    public let kind: String
    public let payloadVersion: Int16
    public let ciphertext: String?
    public let imagePath: String?
    public let thumbnailCiphertext: String?
    public let mimeType: String?
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case channelId = "channel_id"
        case deviceId = "device_id"
        case kind
        case payloadVersion = "payload_version"
        case ciphertext
        case imagePath = "image_path"
        case thumbnailCiphertext = "thumbnail_ciphertext"
        case mimeType = "mime_type"
        case createdAt = "created_at"
    }

    public init(
        id: UUID,
        channelId: String,
        deviceId: UUID,
        kind: String,
        payloadVersion: Int16 = 1,
        ciphertext: String? = nil,
        imagePath: String? = nil,
        thumbnailCiphertext: String? = nil,
        mimeType: String? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.channelId = channelId
        self.deviceId = deviceId
        self.kind = kind
        self.payloadVersion = payloadVersion
        self.ciphertext = ciphertext
        self.imagePath = imagePath
        self.thumbnailCiphertext = thumbnailCiphertext
        self.mimeType = mimeType
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        channelId = try container.decode(String.self, forKey: .channelId)
        deviceId = try container.decode(UUID.self, forKey: .deviceId)
        kind = try container.decode(String.self, forKey: .kind)
        payloadVersion = try container.decode(Int16.self, forKey: .payloadVersion)
        ciphertext = try container.decodeIfPresent(String.self, forKey: .ciphertext)
        imagePath = try container.decodeIfPresent(String.self, forKey: .imagePath)
        thumbnailCiphertext = try container.decodeIfPresent(String.self, forKey: .thumbnailCiphertext)
        mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        createdAt = try ServerDate.decode(from: container, forKey: .createdAt)
    }
}

enum ServerDate {
    static func encode(_ date: Date) -> String {
        encode(microseconds(since1970: date))
    }

    static func encode(_ totalMicroseconds: Int64) -> String {
        let seconds = totalMicroseconds / 1_000_000
        let microseconds = abs(totalMicroseconds % 1_000_000)
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return "\(formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))).\(String(format: "%06lld", microseconds))Z"
    }

    static func microseconds(since1970 date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
    }

    static func date(fromMicroseconds value: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(value) / 1_000_000)
    }

    static func decode<Key: CodingKey>(
        from container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) throws -> Date {
        let value = try container.decode(String.self, forKey: key)
        if let date = parse(value) {
            return date
        }
        throw DecodingError.dataCorruptedError(
            forKey: key,
            in: container,
            debugDescription: "Invalid ISO-8601 date: \(value)"
        )
    }

    private static func parse(_ value: String) -> Date? {
        let timeZoneStart: String.Index
        if value.hasSuffix("Z") {
            timeZoneStart = value.index(before: value.endIndex)
        } else {
            guard let separator = value.firstIndex(of: "T"),
                  let offsetStart = value[separator...].lastIndex(where: { $0 == "+" || $0 == "-" }) else {
                return nil
            }
            timeZoneStart = offsetStart
        }

        let timestamp = value[..<timeZoneStart]
        let timeZone = value[timeZoneStart...]
        let components = timestamp.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard components.count <= 2 else { return nil }

        let fractionalMicroseconds: Int
        if components.count == 2 {
            let digits = components[1]
            guard !digits.isEmpty,
                  digits.count <= 6,
                  digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return nil
            }
            guard let parsed = Int(digits + String(repeating: "0", count: 6 - digits.count)) else {
                return nil
            }
            fractionalMicroseconds = parsed
        } else {
            fractionalMicroseconds = 0
        }

        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        guard let seconds = formatter.date(from: "\(components[0])\(timeZone)") else {
            return nil
        }
        return seconds.addingTimeInterval(TimeInterval(fractionalMicroseconds) / 1_000_000)
    }
}

public enum ClipboardRepositoryError: LocalizedError {
    case registeredDeviceMissing
    case invalidInsertResult(String)
    case storageObjectCollision(String)
    case invalidUploadPayload
    case invalidStoragePath(String)

    public var errorDescription: String? {
        switch self {
        case .registeredDeviceMissing:
            return "The server accepted the device registration but did not return its profile."
        case .invalidInsertResult(let status):
            return "The server returned an unknown clipboard insert result: \(status)."
        case .storageObjectCollision(let path):
            return "The existing encrypted image at \(path) does not match this clipboard item."
        case .invalidUploadPayload:
            return "The encrypted upload payload could not be prepared."
        case .invalidStoragePath:
            return "The encrypted image path returned by the server is invalid."
        }
    }
}
