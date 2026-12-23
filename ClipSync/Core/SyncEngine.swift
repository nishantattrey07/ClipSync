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
            Task { @MainActor in
                await self?.catchUpAfterReconnect()
            }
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
                try await deviceDirectory.refresh()
                await sharedStore.loadInitial(deviceFilter: nil)
                await drainRealtimeJournal(channelId: channelIdStr, derivedKeys: derivedKeys)
                try await catchUpAndStoreMissedItems(channelId: channelIdStr, derivedKeys: derivedKeys)
                
            } catch {
                syncStatus = .error(error.localizedDescription)
            }
        }
    }
    
    public func stop() {
        AppLogger.shared.info("stop called", category: .sync)
        isRunning = false
        realtimeState = .idle
        // We explicitly DO NOT stop clipboardMonitor here, because local monitoring should run permanently.
        
        returnActiveUploadToPending()
        outboundDrainTask?.cancel()
        outboundRetryTask?.cancel()
        outboundRetryTask = nil
        inboundRetryTask?.cancel()
        inboundRetryTask = nil
        
        Task {
            await realtimeManager.unsubscribe()
        }
        sharedStore.resetConnection()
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
    
    func catchUpAfterReconnect() async {
        guard let derivedKeys = appState.derivedKeys else { return }
        scheduleOutboundDrain()
        
        do {
            try await deviceDirectory.refresh()
            await sharedStore.loadInitial(deviceFilter: sharedStore.deviceFilter)
            await drainRealtimeJournal(channelId: derivedKeys.channelId, derivedKeys: derivedKeys)
            try await catchUpAndStoreMissedItems(channelId: derivedKeys.channelId, derivedKeys: derivedKeys)
            scheduleOutboundDrain()
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }
    
}
