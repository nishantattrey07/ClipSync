import Foundation
import Combine
import Supabase

@MainActor
public final class RealtimeManager: ObservableObject {
    @Published public var isSubscribed = false
    
    private var channel: RealtimeChannelV2?
    private var channelId: String?
    private var shouldReconnect = false
    private var reconnectAttempts = 0
    private var reconnectTask: Task<Void, Never>?
    private var statusSubscription: RealtimeSubscription?
    private var changeSubscriptions: [RealtimeSubscription] = []
    private var subscriptionGeneration = 0
    
    public var onItemReceived: ((ClipboardItemRecord) -> Void)?
    public var onDeviceProfileChanged: ((ClipboardDeviceRecord) -> Void)?
    public var onReconnected: (() -> Void)?
    
    public init() {}
    
    public func subscribe(channelId: String) async throws {
        self.channelId = channelId
        self.shouldReconnect = true
        reconnectTask?.cancel()
        reconnectTask = nil
        
        try await openChannel(channelId: channelId, isReconnect: false)
    }
    
    private func openChannel(channelId: String, isReconnect: Bool) async throws {
        guard let client = SupabaseManager.shared.client else {
            throw SupabaseError.notInitialized
        }

        subscriptionGeneration += 1
        let generation = subscriptionGeneration
        
        // Unsubscribe from any existing channel
        statusSubscription?.cancel()
        statusSubscription = nil
        changeSubscriptions.forEach { $0.cancel() }
        changeSubscriptions.removeAll()
        if let channel {
            await channel.unsubscribe()
        }
        self.channel = nil
        self.isSubscribed = false
        
        let newChannel = client.realtimeV2.channel("clipsync:channel_id=eq.\(channelId)")
        statusSubscription = newChannel.onStatusChange { [weak self] status in
            Task { @MainActor [weak self] in
                self?.handleStatusChange(status, generation: generation)
            }
        }
        
        let itemSubscription = newChannel.onPostgresChange(
            InsertAction.self,
            schema: "public",
            table: "clipboard_items",
            filter: "channel_id=eq.\(channelId)"
        ) { [weak self] action in
            guard let item = try? action.decodeRecord(
                as: ClipboardItemRecord.self,
                decoder: JSONDecoder()
            ) else {
                return
            }
            Task { @MainActor [weak self] in
                self?.onItemReceived?(item)
            }
        }
        changeSubscriptions.append(itemSubscription)

        let deviceInsertSubscription = newChannel.onPostgresChange(
            InsertAction.self,
            schema: "public",
            table: "clipboard_devices",
            filter: "channel_id=eq.\(channelId)"
        ) { [weak self] action in
            guard let device = try? action.decodeRecord(
                as: ClipboardDeviceRecord.self,
                decoder: JSONDecoder()
            ) else { return }
            Task { @MainActor [weak self] in
                self?.onDeviceProfileChanged?(device)
            }
        }
        changeSubscriptions.append(deviceInsertSubscription)

        let deviceUpdateSubscription = newChannel.onPostgresChange(
            UpdateAction.self,
            schema: "public",
            table: "clipboard_devices",
            filter: "channel_id=eq.\(channelId)"
        ) { [weak self] action in
            guard let device = try? action.decodeRecord(
                as: ClipboardDeviceRecord.self,
                decoder: JSONDecoder()
            ) else { return }
            Task { @MainActor [weak self] in
                self?.onDeviceProfileChanged?(device)
            }
        }
        changeSubscriptions.append(deviceUpdateSubscription)
        
        try await newChannel.subscribeWithError()
        self.channel = newChannel
        self.isSubscribed = true
        self.reconnectAttempts = 0
        
        if isReconnect {
            AppLogger.shared.info("Realtime reconnected", category: .network)
            onReconnected?()
        }
    }
    
    public func unsubscribe() async {
        shouldReconnect = false
        subscriptionGeneration += 1
        reconnectTask?.cancel()
        reconnectTask = nil
        statusSubscription?.cancel()
        statusSubscription = nil
        changeSubscriptions.forEach { $0.cancel() }
        changeSubscriptions.removeAll()
        if let channel = self.channel {
            await channel.unsubscribe()
        }
        self.channel = nil
        self.isSubscribed = false
        self.channelId = nil
    }
    
    private func handleStatusChange(_ status: RealtimeChannelStatus, generation: Int) {
        guard generation == subscriptionGeneration else { return }
        let wasSubscribed = isSubscribed
        isSubscribed = status == .subscribed

        if status == .subscribed {
            reconnectTask?.cancel()
            reconnectTask = nil
            reconnectAttempts = 0
        } else if status == .unsubscribed, shouldReconnect, wasSubscribed {
            scheduleReconnect()
        }
    }
    
    private func scheduleReconnect() {
        guard reconnectTask == nil, let channelId else { return }
        
        reconnectAttempts += 1
        let delaySeconds = min(30, max(1, 1 << min(reconnectAttempts - 1, 5)))
        AppLogger.shared.warning(
            "Realtime disconnected, reconnecting in \(delaySeconds)s",
            category: .network
        )
        
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            
            await MainActor.run {
                self?.reconnectTask = nil
            }
            
            do {
                try await self?.openChannel(channelId: channelId, isReconnect: true)
            } catch {
                await MainActor.run {
                    AppLogger.shared.error("Realtime reconnect failed", category: .network, error: error)
                    self?.scheduleReconnect()
                }
            }
        }
    }
}
