import Foundation
import Combine
import Supabase

@MainActor
public final class RealtimeManager: ObservableObject {
    @Published public var isSubscribed = false
    
    private var channel: RealtimeChannelV2?
    
    public var onItemReceived: ((ClipboardItemRecord) -> Void)?
    
    public init() {}
    
    public func subscribe(channelId: String) async throws {
        guard let client = SupabaseManager.shared.client else {
            throw SupabaseError.notInitialized
        }
        
        // Unsubscribe from any existing channel
        await unsubscribe()
        
        let newChannel = client.realtimeV2.channel("public:clipboard_items:channel_id=eq.\(channelId)")
        
        _ = newChannel.onPostgresChange(
            InsertAction.self,
            schema: "public",
            table: "clipboard_items",
            filter: "channel_id=eq.\(channelId)"
        ) { [weak self] action in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                let container = try decoder.singleValueContainer()
                let dateString = try container.decode(String.self)
                
                // Create formatter inside closure to avoid Sendable capture warnings
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = formatter.date(from: dateString) {
                    return date
                }
                
                let fallback = ISO8601DateFormatter()
                if let date = fallback.date(from: dateString) {
                    return date
                }
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date: \\(dateString)")
            }
            
            guard let item = try? action.decodeRecord(as: ClipboardItemRecord.self, decoder: decoder) else {
                return
            }
            
            // We got a new item!
            Task { @MainActor [weak self] in
                self?.onItemReceived?(item)
            }
        }
        
        try await newChannel.subscribeWithError()
        self.channel = newChannel
        self.isSubscribed = true
    }
    
    public func unsubscribe() async {
        if let channel = self.channel {
            await channel.unsubscribe()
        }
        self.channel = nil
        self.isSubscribed = false
    }
}
