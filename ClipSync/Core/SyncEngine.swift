import Foundation
import Combine
import CryptoKit
import SwiftData

@MainActor
public final class SyncEngine: ObservableObject {
    public enum PersistenceOrigin {
        case localCapture
        case cloud
        /// The user asked for this item, so an earlier local deletion no longer applies.
        case restore
    }

    public enum SyncStatus {
        case idle
        case sending
        case receiving
        case error(String)
    }
    
    @Published public var syncStatus: SyncStatus = .idle
    @Published public var lastSyncedItem: ClipboardItemRecord?
    @Published public var activeItemId: UUID?
    @Published public private(set) var realtimeState: RealtimeConnectionState = .idle

    public var onLocalItemCopied: ((LocalClipboardItem, PersistenceOrigin) -> UUID?)?
    public var modelContext: SwiftData.ModelContext?
    
    let sharedStore: any SharedItemsStoring
    let deviceDirectory: any DeviceDirectoryManaging
    let clipboardMonitor: any ClipboardMonitoring
    let realtimeManager: any RealtimeManaging
    let catchUpManager: any CatchUpManaging
    let inboundJournal: any InboundItemJournaling
    let outboundRepository: any OutboundClipboardRepositoryProtocol
    let clipboardRepository: any ClipboardRepositoryProtocol
    let deviceIdentityStore: any DeviceIdentityProviding
    let appState: any AppStateProviding
    let preferences: any PreferencesProviding
    let cursorStore: any SyncCursorStoring
    let notificationCenter: NotificationCenter
    let clock: SyncClock
    let deletedItems: DeletedItemLog
    let localItemFactory = LocalClipboardItemFactory()
    let outboundPayloadPreparer = OutboundPayloadPreparer()
    let inboundPayloadDecoder: InboundPayloadDecoder
    
    var outboundDrainTask: Task<Void, Never>?
    var outboundRetryTask: Task<Void, Never>?
    var currentOutboundItemId: UUID?
    var debounceTask: Task<Void, Never>?
    var inboundRetryTask: Task<Void, Never>?
    var inboundWorkTask: Task<Void, Never>?
    var catchUpTask: Task<Void, Never>?
    /// Consecutive downloads that found no image, by item. Other failures reset the count.
    var missingImageCounts: [UUID: Int] = [:]
    var isDrainingRealtimeJournal = false
    var lastCatchUpError: String?
    
    var isRunning = false
    
    public convenience init() {
        self.init(dependencies: .live())
    }

    init(dependencies: SyncEngineDependencies) {
        self.sharedStore = dependencies.sharedStore
        self.deviceDirectory = dependencies.deviceDirectory
        self.clipboardMonitor = dependencies.clipboardMonitor
        self.realtimeManager = dependencies.realtimeManager
        self.catchUpManager = dependencies.catchUpManager
        self.inboundJournal = dependencies.inboundJournal
        self.outboundRepository = dependencies.outboundRepository
        self.clipboardRepository = dependencies.clipboardRepository
        self.deviceIdentityStore = dependencies.deviceIdentityStore
        self.appState = dependencies.appState
        self.preferences = dependencies.preferences
        self.cursorStore = dependencies.cursorStore
        self.notificationCenter = dependencies.notificationCenter
        self.clock = dependencies.clock
        self.deletedItems = dependencies.deletedItems
        self.inboundPayloadDecoder = InboundPayloadDecoder(repository: dependencies.clipboardRepository)
        clipboardMonitor.onClipboardChanged = { [weak self] content in
            self?.handleClipboardChange(content)
        }
        
        realtimeManager.onItemReceived = { [weak self] item in
            Task { @MainActor in
                self?.sharedStore.applyRealtime(item)
                await self?.receiveRealtimeItem(item)
            }
        }

        realtimeManager.onDeviceProfileChanged = { [weak self] device in
            self?.deviceDirectory.applyRealtime(device)
        }
        
        realtimeManager.onReconnected = { [weak self] in
            self?.startCatchUp()
        }

        realtimeManager.onConnectionStateChanged = { [weak self] state in
            self?.realtimeState = state
        }
    }
    
    public func startLocalMonitoring() {
        AppLogger.shared.info("startLocalMonitoring called", category: .clipboard)
        recoverInterruptedUploads()
        clipboardMonitor.startMonitoring(interval: 1.0)
    }
    
    public func startRemoteSync() {
        AppLogger.shared.info("startRemoteSync called", category: .sync)
        guard !isRunning else { return } // Idempotent start
        guard let derivedKeys = appState.derivedKeys else { return }
        isRunning = true
        realtimeState = .connecting
        let channelIdStr = derivedKeys.channelId
        sharedStore.configure(keys: derivedKeys)
        deviceDirectory.configure(keys: derivedKeys)
        recoverInterruptedUploads()
        scheduleOutboundDrain()
        
        Task {
            do {
                try await realtimeManager.subscribe(channelId: channelIdStr)
            } catch {
                // Realtime keeps reconnecting and shows its own state. Fetching over HTTP can
                // still work, for example when only WebSockets are blocked.
                AppLogger.shared.warning("Realtime is not available yet", category: .network)
            }
            startCatchUp()
        }
    }

    /// Uploads can start once this Mac is registered on the channel.
    public func deviceRegistrationChanged() {
        scheduleOutboundDrain()
    }

    /// Disconnects from the channel and clears the Shared list.
    public func stop() {
        stopRemoteWork()
        sharedStore.resetConnection()
    }

    /// Ends the connection before a retry. Everything already on screen stays there.
    public func prepareForRetry() {
        stopRemoteWork()
        syncStatus = .idle
    }

    private func stopRemoteWork() {
        AppLogger.shared.info("Remote sync stopped", category: .sync)
        isRunning = false
        realtimeState = .idle
        // We explicitly DO NOT stop clipboardMonitor here, because local monitoring should run permanently.
        
        returnActiveUploadToPending()
        outboundDrainTask?.cancel()
        outboundRetryTask?.cancel()
        outboundRetryTask = nil
        inboundRetryTask?.cancel()
        inboundRetryTask = nil
        inboundWorkTask?.cancel()
        inboundWorkTask = nil
        catchUpTask?.cancel()
        catchUpTask = nil
        realtimeManager.unsubscribe()
    }
    
    func handleClipboardChange(_ content: ClipboardContent) {
        AppLogger.shared.debug("handleClipboardChange called", category: .clipboard)
        debounceTask?.cancel()
        debounceTask = Task {
            try? await clock.sleep(0.3)
            guard !Task.isCancelled else { 
                AppLogger.shared.debug("debounceTask cancelled", category: .clipboard)
                return 
            }
            
            AppLogger.shared.debug("Proceeding to processOutbound", category: .clipboard)
            await processOutbound(content)
        }
    }
    
    /// Fetches everything missed while disconnected, trying again until it works.
    func startCatchUp() {
        guard isRunning, let keys = appState.derivedKeys else { return }
        scheduleOutboundDrain()
        let previous = catchUpTask
        previous?.cancel()
        catchUpTask = Task { [weak self] in
            await previous?.value
            var attempt = 0
            while !Task.isCancelled {
                guard let self, await !self.catchUp(keys: keys) else { return }
                attempt += 1
                try? await self.clock.sleep(min(60, OutboundRetryPolicy.delay(forAttempt: attempt)))
            }
        }
    }

    /// - Returns: `false` if trying again soon could help.
    private func catchUp(keys: DerivedKeys) async -> Bool {
        do {
            try await deviceDirectory.refresh()
            // The current filter is kept so a reconnect does not change what is on screen.
            await sharedStore.loadInitial(deviceFilter: sharedStore.deviceFilter)
            await drainRealtimeJournal(channelId: keys.channelId, derivedKeys: keys)
            try await catchUpAndStoreMissedItems(channelId: keys.channelId, derivedKeys: keys)
            return true
        } catch {
            guard !Task.isCancelled else { return true }
            lastCatchUpError = error.localizedDescription
            syncStatus = .error(error.localizedDescription)
            // Item failures have their own retry schedule or wait for the user.
            return error is InboundSyncError
        }
    }
}
