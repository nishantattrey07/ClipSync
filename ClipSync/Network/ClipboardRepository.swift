import Foundation
import Supabase

public final class ClipboardRepository {
    public static let shared = ClipboardRepository()
    
    private func getClient() throws -> SupabaseClient {
        guard let client = SupabaseManager.shared.client else {
            throw SupabaseError.notInitialized
        }
        return client
    }
    
    private init() {}
    
    public func insertClipboardItem(
        id: UUID,
        channelId: String,
        deviceId: String,
        kind: String,
        ciphertext: String?,
        imageUrl: String?,
        metadata: String?,
        deviceName: String?
    ) async throws {
        struct InsertParams: Encodable {
            let p_id: UUID
            let p_channel_id: String
            let p_device_id: String
            let p_kind: String
            let p_ciphertext: String?
            let p_image_url: String?
            let p_metadata: String?
            let p_device_name: String?
        }
        
        let params = InsertParams(
            p_id: id,
            p_channel_id: channelId,
            p_device_id: deviceId,
            p_kind: kind,
            p_ciphertext: ciphertext,
            p_image_url: imageUrl,
            p_metadata: metadata,
            p_device_name: deviceName
        )
        
        try await getClient().rpc("insert_clipboard_item", params: params).execute()
    }
    
    public func getClipboardItems(
        channelId: String,
        limit: Int = 50,
        afterId: UUID? = nil
    ) async throws -> [ClipboardItemRecord] {
        struct GetParams: Encodable {
            let p_channel_id: String
            let p_limit: Int
            let p_after_id: UUID?
        }
        
        let params = GetParams(
            p_channel_id: channelId,
            p_limit: limit,
            p_after_id: afterId
        )
        
        let response = try await getClient().rpc("get_clipboard_items", params: params).execute()
        let data = response.data
        let items = try JSONDecoder().decode([ClipboardItemRecord].self, from: data)
        return items
    }
    
    public func fetchCloudItems(
        channelId: String,
        limit: Int = 50,
        beforeTimestamp: Date? = nil,
        deviceId: String? = nil
    ) async throws -> [ClipboardItemRecord] {
        struct FetchParams: Encodable {
            let p_channel_id: String
            let p_limit: Int
            let p_before_timestamp: String?
            let p_device_id: String?
        }
        
        let timestampStr: String?
        if let ts = beforeTimestamp {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            timestampStr = formatter.string(from: ts)
        } else {
            timestampStr = nil
        }
        
        let params = FetchParams(
            p_channel_id: channelId,
            p_limit: limit,
            p_before_timestamp: timestampStr,
            p_device_id: deviceId
        )
        
        let response = try await getClient().rpc("get_clipboard_items_paginated", params: params).execute()
        let data = response.data
        let items = try JSONDecoder().decode([ClipboardItemRecord].self, from: data)
        return items
    }
    
    public func uploadImage(id: UUID, data: Data) async throws -> String {
        let path = "\(id.uuidString).enc"
        
        // Use upload with an empty FileOptions, or specify contentType if needed
        _ = try await getClient().storage
            .from("clipboard-images")
            .upload(
                path,
                data: data,
                options: FileOptions(contentType: "application/octet-stream")
            )
        
        return path
    }
    
    public func downloadImage(path: String) async throws -> Data {
        return try await getClient().storage
            .from("clipboard-images")
            .download(path: path)
    }
}

public struct ClipboardItemRecord: Decodable {
    public let id: UUID
    public let channelId: String
    public let deviceId: String
    public let kind: String
    public let ciphertext: String?
    public let imageUrl: String?
    public let metadata: String?
    public let deviceName: String?
    public let createdAt: Date
    
    enum CodingKeys: String, CodingKey {
        case id
        case channelId = "channel_id"
        case deviceId = "device_id"
        case kind
        case ciphertext
        case imageUrl = "image_url"
        case metadata
        case deviceName = "device_name"
        case createdAtString = "created_at"
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        channelId = try container.decode(String.self, forKey: .channelId)
        deviceId = try container.decode(String.self, forKey: .deviceId)
        kind = try container.decode(String.self, forKey: .kind)
        ciphertext = try container.decodeIfPresent(String.self, forKey: .ciphertext)
        imageUrl = try container.decodeIfPresent(String.self, forKey: .imageUrl)
        metadata = try container.decodeIfPresent(String.self, forKey: .metadata)
        deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName)
        
        let dateString = try container.decode(String.self, forKey: .createdAtString)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = formatter.date(from: dateString) {
            createdAt = d
        } else {
            formatter.formatOptions = [.withInternetDateTime]
            if let d = formatter.date(from: dateString) {
                createdAt = d
            } else {
                throw DecodingError.dataCorruptedError(forKey: .createdAtString, in: container, debugDescription: "Expected date string to be ISO8601-formatted")
            }
        }
    }
}
