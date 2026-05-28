import Foundation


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
