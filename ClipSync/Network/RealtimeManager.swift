import Foundation
import Combine
import Supabase

public enum RealtimeConnectionState: Equatable {
    case idle
    case connecting
    case live
    case reconnecting(attempt: Int)
    case actionRequired(String)
}

struct RealtimeReconnectPlan: Equatable {
    let attempt: Int
    let delay: TimeInterval
}

struct RealtimeChannelOpenGate {
    private(set) var isOpening = false

    mutating func begin() -> Bool {
        guard !isOpening else { return false }
        isOpening = true
        return true
    }

    mutating func end() {
        isOpening = false
    }
}

struct RealtimeLifecycleMachine {
    private(set) var state: RealtimeConnectionState = .idle
    private(set) var wantsConnection = false
    private(set) var reconnectAttempt = 0

    mutating func start() -> RealtimeConnectionState {
        wantsConnection = true
        reconnectAttempt = 0
        state = .connecting
        return state
    }

    mutating func connected() -> RealtimeConnectionState {
        reconnectAttempt = 0
        state = .live
        return state
    }

    mutating func beginReconnect() -> RealtimeReconnectPlan? {
        guard wantsConnection else { return nil }
        reconnectAttempt += 1
        state = .reconnecting(attempt: reconnectAttempt)
        return RealtimeReconnectPlan(
            attempt: reconnectAttempt,
            delay: min(30, max(1, TimeInterval(1 << min(reconnectAttempt - 1, 5))))
        )
    }

    mutating func requireAction(_ message: String) -> RealtimeConnectionState {
        wantsConnection = false
        state = .actionRequired(message)
        return state
    }

    mutating func stop() -> RealtimeConnectionState {
        wantsConnection = false
        reconnectAttempt = 0
        state = .idle
        return state
    }
}

@MainActor
public final class RealtimeManager: ObservableObject {
    @Published public var isSubscribed = false
    @Published public private(set) var connectionState: RealtimeConnectionState = .idle
    
    private var channel: RealtimeChannelV2?
    private var channelId: String?
    private var lifecycle = RealtimeLifecycleMachine()
    private var reconnectTask: Task<Void, Never>?
    private var clientStatusSubscription: RealtimeSubscription?
    private var statusSubscription: RealtimeSubscription?
    private var changeSubscriptions: [RealtimeSubscription] = []
    private var subscriptionGeneration = 0
    private var channelOpenGate = RealtimeChannelOpenGate()
    
    public var onItemReceived: ((ClipboardItemRecord) -> Void)?
    public var onDeviceProfileChanged: ((ClipboardDeviceRecord) -> Void)?
    public var onReconnected: (() -> Void)?
    public var onConnectionStateChanged: ((RealtimeConnectionState) -> Void)?
    
    public init() {}
    
    public func subscribe(channelId: String) async throws {
        self.channelId = channelId
        reconnectTask?.cancel()
        reconnectTask = nil
        
        setConnectionState(lifecycle.start())
        do {
            try await openChannel(channelId: channelId, isReconnect: false)
        } catch {
            handleConnectionFailure(error)
            throw error
        }
    }
    
    private func openChannel(channelId: String, isReconnect: Bool) async throws {
        guard channelOpenGate.begin() else { return }
        defer { channelOpenGate.end() }

        guard let client = SupabaseManager.shared.client else {
            throw SupabaseError.notInitialized
        }

        subscriptionGeneration += 1
        let generation = subscriptionGeneration
        
        // Unsubscribe from any existing channel
        statusSubscription?.cancel()
        statusSubscription = nil
        clientStatusSubscription?.cancel()
        clientStatusSubscription = client.realtimeV2.onStatusChange { [weak self] status in
            Task { @MainActor [weak self] in
                self?.handleClientStatusChange(status, generation: generation)
            }
        }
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
        setConnectionState(lifecycle.connected())
        
        if isReconnect {
            AppLogger.shared.info("Realtime reconnected", category: .network)
            onReconnected?()
        }
    }
    
    public func unsubscribe() async {
        subscriptionGeneration += 1
        reconnectTask?.cancel()
        reconnectTask = nil
        clientStatusSubscription?.cancel()
        clientStatusSubscription = nil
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
        setConnectionState(lifecycle.stop())
    }
    
    private func handleStatusChange(_ status: RealtimeChannelStatus, generation: Int) {
        guard generation == subscriptionGeneration else { return }
        let wasSubscribed = isSubscribed
        isSubscribed = status == .subscribed

        if status == .subscribed {
            reconnectTask?.cancel()
            reconnectTask = nil
            setConnectionState(lifecycle.connected())
        } else if status == .unsubscribed, lifecycle.wantsConnection, wasSubscribed {
            scheduleReconnect()
        }
    }

    private func handleClientStatusChange(_ status: RealtimeClientStatus, generation: Int) {
        guard generation == subscriptionGeneration, lifecycle.wantsConnection else { return }
        switch status {
        case .connected:
            break
        case .connecting:
            if isSubscribed {
                isSubscribed = false
                scheduleReconnect()
            } else if connectionState == .idle {
                setConnectionState(.connecting)
            }
        case .disconnected:
            isSubscribed = false
            switch connectionState {
            case .live, .reconnecting:
                scheduleReconnect()
            case .idle, .connecting, .actionRequired:
                break
            }
        }
    }
    
    private func scheduleReconnect() {
        guard !channelOpenGate.isOpening,
              reconnectTask == nil, let channelId,
              let plan = lifecycle.beginReconnect() else { return }

        setConnectionState(lifecycle.state)
        AppLogger.shared.warning(
            "Realtime disconnected, reconnecting in \(Int(plan.delay))s",
            category: .network
        )
        
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(plan.delay))
            guard !Task.isCancelled else { return }
            
            await MainActor.run {
                self?.reconnectTask = nil
            }
            
            do {
                try await self?.openChannel(channelId: channelId, isReconnect: true)
            } catch {
                await MainActor.run {
                    AppLogger.shared.error("Realtime reconnect failed", category: .network, error: error)
                    self?.handleConnectionFailure(error)
                }
            }
        }
    }

    private func handleConnectionFailure(_ error: Error) {
        if RealtimeConnectionPolicy.isActionRequired(error) {
            reconnectTask?.cancel()
            reconnectTask = nil
            clientStatusSubscription?.cancel()
            clientStatusSubscription = nil
            statusSubscription?.cancel()
            statusSubscription = nil
            changeSubscriptions.forEach { $0.cancel() }
            changeSubscriptions.removeAll()
            setConnectionState(lifecycle.requireAction(error.localizedDescription))
        } else {
            scheduleReconnect()
        }
    }

    private func setConnectionState(_ state: RealtimeConnectionState) {
        guard connectionState != state else { return }
        connectionState = state
        onConnectionStateChanged?(state)
    }
}

enum RealtimeConnectionPolicy {
    static func isActionRequired(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.code == 401 || nsError.code == 403 { return true }
        let message = error.localizedDescription.lowercased()
        let permanentMarkers = [
            "42501", "authentication", "authorization", "invalid api key", "invalid jwt",
            "permission denied", "publication", "relation", "schema", "table"
        ]
        return permanentMarkers.contains(where: message.contains)
    }
}
