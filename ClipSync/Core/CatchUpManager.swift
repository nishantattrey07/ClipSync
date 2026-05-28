import Foundation

public struct HistoryItem: Identifiable {
    public let id: UUID
    public let kind: String           // "text" | "image"
    public let preview: String        // first 100 chars for text, or "Image (2.3 MB)"
    public let rawText: String?
    public let rawData: Data?
    public let imageUrl: String?
    public let sourceDevice: String   // "macOS_device" or "Android"
    public let timestamp: Date
    public let isFromThisDevice: Bool
}

@MainActor
public final class CatchUpManager {
    public init() {}
    
    public func catchUp(
        channelId: String,
        deviceId: String
    ) async throws -> [ClipboardItemRecord] {
        // We fetch the last 50 items. In a real app we'd paginate or use `afterId`.
        let items = try await ClipboardRepository.shared.getClipboardItems(
            channelId: channelId,
            limit: 50,
            afterId: nil
        )
        
        return items
    }
}
