import Foundation
import Combine
import CryptoKit
import SwiftData

@MainActor
public final class SyncEngine: ObservableObject {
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

    public var onLocalItemCopied: ((LocalClipboardItem) -> UUID?)?
    public var modelContext: SwiftData.ModelContext?
    
    private let sharedStore: any SharedItemsStoring
    private let deviceDirectory: any DeviceDirectoryManaging
    private let clipboardMonitor: any ClipboardMonitoring
    private let realtimeManager: any RealtimeManaging
    private let catchUpManager: any CatchUpManaging
    private let inboundJournal: any InboundItemJournaling
    private let outboundRepository: any OutboundClipboardRepositoryProtocol
    private let clipboardRepository: any ClipboardRepositoryProtocol
    private let deviceIdentityStore: any DeviceIdentityProviding
    private let appState: any AppStateProviding
    private let preferences: any PreferencesProviding
    private let cursorStore: any SyncCursorStoring
    private let notificationCenter: NotificationCenter
    private let clock: SyncClock
    
    private var outboundDrainTask: Task<Void, Never>?
    private var outboundRetryTask: Task<Void, Never>?
    private var currentOutboundItemId: UUID?
    private var debounceTask: Task<Void, Never>?
    private var inboundRetryTask: Task<Void, Never>?
    private var isDrainingRealtimeJournal = false
    private var lastCatchUpError: String?
    
    private var isRunning = false
    
    struct PreparedUpload: Sendable {
        let ciphertext: String?
        let encryptedImage: Data?
        let thumbnailCiphertext: String?
    }
    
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
    
    private func handleClipboardChange(_ content: ClipboardContent) {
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
    
    private func catchUpAfterReconnect() async {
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
    
    private func catchUpAndStoreMissedItems(channelId: String, derivedKeys: DerivedKeys) async throws {
        do {
            try await runCatchUp(channelId: channelId, derivedKeys: derivedKeys)
            clearResolvedCatchUpError()
        } catch {
            let message = error.localizedDescription
            lastCatchUpError = message
            syncStatus = .error(message)
            throw error
        }
    }

    private func runCatchUp(channelId: String, derivedKeys: DerivedKeys) async throws {
        var cursor = cursorStore.load(channelId: channelId)
        var processedCount = 0

        while true {
            let page = try await catchUpManager.nextPage(channelId: channelId, after: cursor)
            guard !page.isEmpty else { break }
            try inboundJournal.enqueue(page)

            for item in page {
                if let existingFailure = inboundJournal.entry(id: item.id) {
                    if existingFailure.failureKind == .retryable,
                       let nextRetryAt = existingFailure.nextRetryAt,
                       nextRetryAt > clock.now() {
                        publishFailure(existingFailure)
                        scheduleInboundRetry(channelId: channelId, derivedKeys: derivedKeys)
                        throw InboundSyncError.retryScheduled(nextRetryAt)
                    }
                    if existingFailure.failureKind == .corrupt
                        || existingFailure.failureKind == .incompatible {
                        publishFailure(existingFailure)
                        if existingFailure.acknowledgedAt != nil {
                            saveCursor(for: item)
                            cursor = SyncCursor(
                                channelId: item.channelId,
                                createdAt: item.createdAt,
                                id: item.id
                            )
                            continue
                        }
                        throw InboundSyncError.permanentFailureRequiresAcknowledgement
                    }
                }
                do {
                    try await persistIncomingItem(item, derivedKeys: derivedKeys)
                    try inboundJournal.remove(id: item.id)
                    sharedStore.clearInboundFailure(id: item.id)
                    saveCursor(for: item)
                    cursor = SyncCursor(
                        channelId: item.channelId,
                        createdAt: item.createdAt,
                        id: item.id
                    )
                    processedCount += 1
                } catch {
                    recordInboundFailure(item: item, error: error)
                    throw error
                }
            }

            if page.count < catchUpManager.pageSize { break }
        }

        AppLogger.shared.info(
            "Catch-up durably processed \(processedCount) items",
            category: .sync
        )
    }

    private func clearResolvedCatchUpError() {
        guard let lastCatchUpError else { return }
        if case .error(let currentMessage) = syncStatus,
           currentMessage == lastCatchUpError {
            syncStatus = .idle
        }
        self.lastCatchUpError = nil
    }
    
    private func processOutbound(_ content: ClipboardContent) async {
        AppLogger.shared.info("processOutbound started", category: .sync)
        
        guard ContentProcessor.isWithinSizeLimit(content) else {
            AppLogger.shared.warning("Content too large to sync", category: .sync)
            syncStatus = .error("Content too large to sync")
            return
        }
        
        // 1. Unconditionally create and save the local item
        let itemId = UUID()
        self.activeItemId = itemId
        let deviceId = deviceIdentityStore.deviceId
        
        let kind: ClipboardItemKind
        let previewStr: String
        var rawData: Data? = nil
        var mimeType: String? = nil
        
        var rtfData: Data? = nil
        var thumbnailData: Data? = nil
        
        switch content {
        case .text(let text, let rtf):
            kind = .text
            previewStr = text.count > 100 ? String(text.prefix(100)) + "..." : text
            rawData = text.data(using: .utf8)
            rtfData = rtf
        case .image(let data, let mime, let thumb):
            kind = .image
            previewStr = "Copied Image"
            rawData = data
            mimeType = mime
            thumbnailData = thumb
        case .unsupported:
            return
        }
        
        let canonicalBytes = ContentProcessor.canonicalBytes(for: content)
        let contentHash = await Task.detached(priority: .utility) {
            canonicalBytes.map(Self.stableContentHash)
        }.value
        
        let shouldAutoSync = preferences.autoSyncEnabled
        let localItem = LocalClipboardItem(
            id: itemId,
            kind: kind,
            preview: previewStr,
            sourceDevice: deviceId?.uuidString ?? "This device",
            timestamp: clock.now(),
            isFromThisDevice: true,
            syncState: shouldAutoSync ? .pending : .local,
            contentHash: contentHash,
            syncUpdatedAt: clock.now(),
            syncRequestedAutomatically: shouldAutoSync,
            isBookmarked: false,
            rawData: rawData,
            rtfData: rtfData,
            thumbnailData: thumbnailData,
            mimeType: mimeType
        )
        
        // Pass to the app to save to SwiftData (unencrypted local DB)
        // Already on @MainActor — call directly
        guard let persistedItemId = self.onLocalItemCopied?(localItem) else {
            AppLogger.shared.error("Failed to persist clipboard item before sync", category: .database)
            syncStatus = .error("Failed to save clipboard item")
            return
        }
        
        if shouldAutoSync {
            if enqueueAutomaticSync(itemId: persistedItemId) {
                scheduleOutboundDrain()
            }
        }
    }
    
    public func cancelSync(itemId: UUID) {
        guard let context = modelContext,
              let item = fetchLocalItem(id: itemId, context: context),
              item.outboundState != .synced else { return }
        guard applyTransition(.cancel, to: item) else { return }
        clearPreparedUpload(item)
        saveContext(context, message: "Failed to cancel outbound sync")
        if currentOutboundItemId == itemId {
            outboundDrainTask?.cancel()
        }
    }

    public func syncItemManually(itemId: UUID) {
        guard let context = modelContext else { return }
        guard let item = fetchLocalItem(id: itemId, context: context),
              item.outboundState != .synced else { return }
        guard applyTransition(.queueManual, to: item) else { return }
        clearPreparedUpload(item)
        if saveContext(context, message: "Failed to enqueue manual sync") {
            scheduleOutboundDrain()
        }
    }

    public func autoSyncPreferenceChanged(enabled: Bool) {
        scheduleOutboundDrain()
    }

    private func scheduleOutboundDrain() {
        guard isRunning,
              appState.derivedKeys != nil,
              outboundDrainTask == nil else { return }
        outboundRetryTask?.cancel()
        outboundRetryTask = nil
        outboundDrainTask = Task { [weak self] in
            await self?.drainOutboundQueue()
        }
    }

    private func drainOutboundQueue() async {
        defer {
            currentOutboundItemId = nil
            outboundDrainTask = nil
            if isRunning,
               let context = modelContext,
               let keys = appState.derivedKeys,
               nextEligibleOutboundItem(context: context, channelId: keys.channelId) != nil {
                scheduleOutboundDrain()
            } else {
                scheduleNextOutboundRetry()
            }
        }
        guard let context = modelContext,
              let keys = appState.derivedKeys else { return }

        while isRunning, !Task.isCancelled,
              let item = nextEligibleOutboundItem(context: context, channelId: keys.channelId) {
            currentOutboundItemId = item.id
            await uploadQueuedItem(id: item.id, keys: keys, context: context)
        }
        if case .sending = syncStatus { syncStatus = .idle }
    }

    func uploadQueuedItem(id: UUID, keys: DerivedKeys, context: ModelContext) async {
        guard let item = fetchLocalItem(id: id, context: context) else { return }
        let identity: DeviceIdentity
        let prepared: PreparedUpload
        do {
            identity = try deviceIdentityStore.requireIdentity()
            prepared = try await prepareUpload(for: item, keys: keys, context: context)
        } catch {
            markOutboundFailure(item, error: error, context: context)
            return
        }

        guard applyTransition(.beginUpload, to: item) else { return }
        guard saveContext(context, message: "Failed to mark queued item as uploading") else {
            markOutboundFailure(
                item,
                error: OutboundQueueError.persistenceFailed,
                context: context
            )
            return
        }
        syncStatus = .sending

        do {
            if item.clipboardKind == .text {
                _ = try await outboundRepository.insertClipboardItem(
                    id: item.id,
                    channelId: keys.channelId,
                    deviceId: identity.deviceId,
                    deviceSecret: identity.secret,
                    kind: ClipboardItemKind.text.persistedValue,
                    payloadVersion: 1,
                    ciphertext: prepared.ciphertext,
                    imagePath: nil,
                    thumbnailCiphertext: nil,
                    mimeType: nil
                )
            } else {
                guard let encryptedImage = prepared.encryptedImage else {
                    throw ClipboardRepositoryError.invalidUploadPayload
                }
                let storagePath = try await outboundRepository.uploadImage(
                    id: item.id,
                    data: encryptedImage
                )
                _ = try await outboundRepository.insertClipboardItem(
                    id: item.id,
                    channelId: keys.channelId,
                    deviceId: identity.deviceId,
                    deviceSecret: identity.secret,
                    kind: ClipboardItemKind.image.persistedValue,
                    payloadVersion: 1,
                    ciphertext: nil,
                    imagePath: storagePath,
                    thumbnailCiphertext: prepared.thumbnailCiphertext,
                    mimeType: item.mimeType
                )
            }

            guard let fresh = fetchLocalItem(id: id, context: context) else { return }
            guard applyTransition(.uploadSucceeded, to: fresh) else { return }
            clearPreparedUpload(fresh)
            saveContext(context, message: "Failed to mark queued item as synced")
        } catch {
            guard let fresh = fetchLocalItem(id: id, context: context) else { return }
            if Task.isCancelled {
                if fresh.outboundState == .uploading {
                    _ = fresh.recoverInterruptedSyncIfNeeded(now: clock.now())
                    saveContext(context, message: "Failed to return cancelled upload to pending")
                }
                return
            }
            markOutboundFailure(fresh, error: error, context: context)
        }
    }

    private func prepareUpload(
        for item: LocalClipboardItem,
        keys: DerivedKeys,
        context: ModelContext
    ) async throws -> PreparedUpload {
        if item.pendingChannelId == keys.channelId {
            if item.clipboardKind == .text, let ciphertext = item.pendingCiphertext {
                return PreparedUpload(ciphertext: ciphertext, encryptedImage: nil, thumbnailCiphertext: nil)
            }
            if item.clipboardKind == .image, let image = item.pendingEncryptedImage {
                return PreparedUpload(
                    ciphertext: nil,
                    encryptedImage: image,
                    thumbnailCiphertext: item.pendingThumbnailCiphertext
                )
            }
        }

        if let pendingChannelId = item.pendingChannelId,
           pendingChannelId != keys.channelId {
            throw OutboundQueueError.channelChanged
        }
        guard let rawData = item.rawData else {
            throw ClipboardRepositoryError.invalidUploadPayload
        }
        let kind = item.clipboardKind
        let thumbnailData = item.thumbnailData
        guard kind == .text || kind == .image else {
            throw ClipboardRepositoryError.invalidUploadPayload
        }
        let prepared = try await Task.detached(priority: .utility) {
            if kind == .text {
                return PreparedUpload(
                    ciphertext: try Encryption.encrypt(
                        rawData,
                        using: keys.encryptionKey
                    ).base64EncodedString(),
                    encryptedImage: nil,
                    thumbnailCiphertext: nil
                )
            }
            return PreparedUpload(
                ciphertext: nil,
                encryptedImage: try Encryption.encrypt(rawData, using: keys.encryptionKey),
                thumbnailCiphertext: try thumbnailData.map {
                    try Encryption.encrypt($0, using: keys.encryptionKey).base64EncodedString()
                }
            )
        }.value

        item.pendingChannelId = keys.channelId
        item.pendingCiphertext = prepared.ciphertext
        item.pendingEncryptedImage = prepared.encryptedImage
        item.pendingThumbnailCiphertext = prepared.thumbnailCiphertext
        try saveContextOrThrow(context)
        return prepared
    }

    private func nextEligibleOutboundItem(
        context: ModelContext,
        channelId: String
    ) -> LocalClipboardItem? {
        let pending = OutboundSyncState.pending.persistedValue
        let retryWaiting = OutboundSyncState.retryWaiting.persistedValue
        let descriptor = FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { item in
                item.isFromThisDevice
                    && (item.syncState == pending || item.syncState == retryWaiting)
            },
            sortBy: [SortDescriptor(\.timestamp, order: .forward)]
        )
        let items: [LocalClipboardItem]
        do {
            items = try context.fetch(descriptor)
        } catch {
            AppLogger.shared.error("Failed to fetch outbound queue", category: .database, error: error)
            return nil
        }
        let currentTime = clock.now()
        return items.first { item in
            item.isFromThisDevice
                && (item.pendingChannelId == nil || item.pendingChannelId == channelId)
                && OutboundQueueStateMachine.isEligible(
                state: item.outboundState,
                nextRetryAt: item.syncNextRetryAt,
                requestedAutomatically: item.syncRequestedAutomatically,
                autoSyncEnabled: preferences.autoSyncEnabled,
                now: currentTime
            )
        }
    }

    private func scheduleNextOutboundRetry() {
        guard isRunning,
              outboundRetryTask == nil,
              let context = modelContext,
              let channelId = appState.derivedKeys?.channelId else { return }
        let retryWaiting = OutboundSyncState.retryWaiting.persistedValue
        let descriptor = FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { $0.syncState == retryWaiting }
        )
        let items: [LocalClipboardItem]
        do {
            items = try context.fetch(descriptor)
        } catch {
            AppLogger.shared.error("Failed to fetch retry schedule", category: .database, error: error)
            return
        }
        guard let nextDate = items.compactMap({ item -> Date? in
            guard item.outboundState == .retryWaiting,
                  item.pendingChannelId == nil || item.pendingChannelId == channelId,
                  !item.syncRequestedAutomatically || preferences.autoSyncEnabled else {
                return nil
            }
            return item.syncNextRetryAt
        }).min() else { return }
        let delay = max(0, nextDate.timeIntervalSince(clock.now()))
        outboundRetryTask = Task { [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(delay)
            guard !Task.isCancelled else { return }
            self.outboundRetryTask = nil
            self.scheduleOutboundDrain()
        }
    }

    func recoverInterruptedUploads() {
        guard let context = modelContext else { return }
        let uploading = OutboundSyncState.uploading.persistedValue
        let legacySyncing = OutboundSyncState.legacySyncing.persistedValue
        let legacyFailed = OutboundSyncState.legacyFailed.persistedValue
        let descriptor = FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { item in
                item.syncState == uploading
                    || item.syncState == legacySyncing
                    || item.syncState == legacyFailed
            }
        )
        let items: [LocalClipboardItem]
        do {
            items = try context.fetch(descriptor)
        } catch {
            AppLogger.shared.error("Failed to inspect interrupted uploads", category: .database, error: error)
            return
        }
        let recoveryTime = clock.now()
        let changed = items.reduce(into: 0) { count, item in
            if item.recoverInterruptedSyncIfNeeded(now: recoveryTime) {
                count += 1
            }
        }
        if changed > 0 { saveContext(context, message: "Failed to recover interrupted outbound work") }
    }

    private func returnActiveUploadToPending() {
        guard let id = currentOutboundItemId,
              let context = modelContext,
              let item = fetchLocalItem(id: id, context: context),
              item.outboundState == .uploading else { return }
        guard item.recoverInterruptedSyncIfNeeded(now: clock.now()) else { return }
        saveContext(context, message: "Failed to return active upload to pending")
    }

    private func markTerminalFailure(
        _ item: LocalClipboardItem,
        error: Error,
        context: ModelContext
    ) {
        guard applyTransition(
            .failTerminal(message: error.localizedDescription),
            to: item
        ) else { return }
        saveContext(context, message: "Failed to persist terminal outbound failure")
        syncStatus = .error(error.localizedDescription)
    }

    private func markOutboundFailure(
        _ item: LocalClipboardItem,
        error: Error,
        context: ModelContext
    ) {
        if OutboundRetryPolicy.isRetryable(error) {
            let retryAt = clock.now().addingTimeInterval(
                OutboundRetryPolicy.delay(forAttempt: max(1, item.syncAttemptCount))
            )
            guard applyTransition(
                .scheduleRetry(message: error.localizedDescription, retryAt: retryAt),
                to: item
            ) else { return }
            saveContext(context, message: "Failed to persist outbound retry")
            syncStatus = .error(error.localizedDescription)
        } else {
            markTerminalFailure(item, error: error, context: context)
        }
    }

    private func enqueueAutomaticSync(itemId: UUID) -> Bool {
        guard let context = modelContext,
              let item = fetchLocalItem(id: itemId, context: context),
              item.outboundState != .synced else { return false }
        switch item.outboundState {
        case .uploading:
            return false
        case .pending:
            return true
        default:
            break
        }
        guard applyTransition(.queueAutomatic, to: item) else { return false }
        if item.pendingChannelId == nil {
            item.pendingChannelId = appState.derivedKeys?.channelId
        }
        return saveContext(context, message: "Failed to enqueue automatic sync")
    }

    private func clearPreparedUpload(_ item: LocalClipboardItem) {
        item.pendingChannelId = nil
        item.pendingCiphertext = nil
        item.pendingEncryptedImage = nil
        item.pendingThumbnailCiphertext = nil
    }

    private func fetchLocalItem(id: UUID, context: ModelContext) -> LocalClipboardItem? {
        let descriptor = FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == id })
        do {
            return try context.fetch(descriptor).first
        } catch {
            AppLogger.shared.error("Failed to fetch local clipboard item", category: .database, error: error)
            return nil
        }
    }

    private func receiveRealtimeItem(_ item: ClipboardItemRecord) async {
        guard let derivedKeys = appState.derivedKeys else { return }

        // Prevent echo
        let deviceId = deviceIdentityStore.deviceId
        if item.deviceId == deviceId { return }

        do {
            try inboundJournal.enqueue([item])
        } catch {
            syncStatus = .error("Could not journal incoming item: \(error.localizedDescription)")
            return
        }

        await drainRealtimeJournal(channelId: derivedKeys.channelId, derivedKeys: derivedKeys)
    }

    private func drainRealtimeJournal(channelId: String, derivedKeys: DerivedKeys) async {
        guard !isDrainingRealtimeJournal else { return }
        isDrainingRealtimeJournal = true
        defer { isDrainingRealtimeJournal = false }

        var attemptedIds = Set<UUID>()
        publishJournalFailures(channelId: channelId)
        while let entry = inboundJournal.retryCandidates(channelId: channelId, now: clock.now())
            .first(where: { !attemptedIds.contains($0.record.id) }) {
            attemptedIds.insert(entry.record.id)
            do {
                try await persistIncomingItem(entry.record, derivedKeys: derivedKeys)
                try inboundJournal.remove(id: entry.record.id)
                sharedStore.clearInboundFailure(id: entry.record.id)
            } catch {
                recordInboundFailure(item: entry.record, error: error)
                syncStatus = .error(error.localizedDescription)
            }
        }
        scheduleInboundRetry(channelId: channelId, derivedKeys: derivedKeys)
    }

    private func persistIncomingItem(
        _ item: ClipboardItemRecord,
        derivedKeys: DerivedKeys
    ) async throws {
        syncStatus = .receiving

        guard item.payloadVersion == 1 else {
            throw InboundSyncError.unsupportedPayloadVersion(item.payloadVersion)
        }

        let rawData: Data
        let preview: String
        let thumbnailData: Data?

        let itemKind = ClipboardItemKind(persistedValue: item.kind)
        switch itemKind {
        case .text:
            guard let ciphertext = item.ciphertext,
                  let encryptedData = Data(base64Encoded: ciphertext) else {
                throw InboundSyncError.invalidTextPayload
            }
            do {
                rawData = try Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey)
            } catch {
                throw InboundSyncError.corruptPayload
            }
            guard let text = String(data: rawData, encoding: .utf8) else {
                throw InboundSyncError.invalidTextPayload
            }
            preview = text.count > 100 ? String(text.prefix(100)) + "..." : text
            thumbnailData = nil
        case .image:
            guard let imagePath = item.imagePath else {
                throw InboundSyncError.missingImagePath
            }
            let encryptedData = try await clipboardRepository.downloadImage(path: imagePath)
            do {
                rawData = try Encryption.decrypt(encryptedData, using: derivedKeys.encryptionKey)
            } catch {
                throw InboundSyncError.corruptPayload
            }
            preview = "Received Image"
            thumbnailData = await ContentProcessor.generateThumbnailAsync(from: rawData)
        case .unknown(let kind):
            throw InboundSyncError.unsupportedKind(kind)
        }

        let localItem = LocalClipboardItem(
            id: item.id,
            kind: itemKind,
            preview: preview,
            sourceDevice: item.deviceId.uuidString,
            timestamp: item.createdAt,
            isFromThisDevice: item.deviceId == deviceIdentityStore.deviceId,
            syncState: .synced,
            contentHash: Self.stableContentHash(rawData),
            isBookmarked: false,
            rawData: rawData,
            thumbnailData: thumbnailData,
            mimeType: item.mimeType
        )

        guard onLocalItemCopied?(localItem) != nil else {
            throw InboundSyncError.localPersistenceFailed
        }
        lastSyncedItem = item
        syncStatus = .idle
    }

    public func retryInboundItem(id: UUID) {
        guard let derivedKeys = appState.derivedKeys else { return }
        do {
            try inboundJournal.retryNow(id: id)
            Task {
                await drainRealtimeJournal(
                    channelId: derivedKeys.channelId,
                    derivedKeys: derivedKeys
                )
                do {
                    try await catchUpAndStoreMissedItems(
                        channelId: derivedKeys.channelId,
                        derivedKeys: derivedKeys
                    )
                } catch {
                    syncStatus = .error(error.localizedDescription)
                }
            }
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }

    public func acknowledgeInboundFailure(id: UUID) {
        guard let derivedKeys = appState.derivedKeys else { return }
        do {
            try inboundJournal.acknowledgePermanentFailure(id: id, now: clock.now())
            Task {
                do {
                    try await catchUpAndStoreMissedItems(
                        channelId: derivedKeys.channelId,
                        derivedKeys: derivedKeys
                    )
                } catch {
                    syncStatus = .error(error.localizedDescription)
                }
            }
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }

    private func recordInboundFailure(item: ClipboardItemRecord, error: Error) {
        let kind = (error as? InboundSyncError)?.failureKind ?? .retryable
        do {
            try inboundJournal.markFailed(id: item.id, error: error, kind: kind, now: clock.now())
            if let entry = inboundJournal.entry(id: item.id) {
                publishFailure(entry)
            }
            if let derivedKeys = appState.derivedKeys {
                scheduleInboundRetry(channelId: derivedKeys.channelId, derivedKeys: derivedKeys)
            }
        } catch let journalError {
            AppLogger.shared.error(
                "Failed to persist inbound failure state",
                category: .database,
                error: journalError
            )
        }
    }

    private func publishJournalFailures(channelId: String) {
        for entry in inboundJournal.pending(channelId: channelId) where entry.failureKind != nil {
            publishFailure(entry)
        }
    }

    private func publishFailure(_ entry: InboundItemJournal.Entry) {
        guard let kind = entry.failureKind else { return }
        if sharedStore.item(id: entry.record.id) == nil {
            sharedStore.applyRealtime(entry.record)
        }
        let message = entry.lastError ?? "Incoming clipboard item could not be processed."
        let failure: SharedItemFailure
        if entry.acknowledgedAt != nil {
            sharedStore.setInboundFailure(
                id: entry.record.id,
                failure: .acknowledged(message: "Unreadable cloud item acknowledged and skipped.")
            )
            return
        }
        switch kind {
        case .retryable:
            failure = .retryable(message: message, nextRetryAt: entry.nextRetryAt)
        case .corrupt:
            failure = .corrupt(message: message)
        case .incompatible:
            failure = .incompatible(message: message)
        }
        sharedStore.setInboundFailure(id: entry.record.id, failure: failure)
    }

    private func scheduleInboundRetry(channelId: String, derivedKeys: DerivedKeys) {
        inboundRetryTask?.cancel()
        guard let nextRetry = inboundJournal.pending(channelId: channelId)
            .filter({ $0.failureKind == .retryable })
            .compactMap(\.nextRetryAt)
            .min() else {
            inboundRetryTask = nil
            return
        }
        let delay = max(0, nextRetry.timeIntervalSince(clock.now()))
        inboundRetryTask = Task { [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(delay)
            guard !Task.isCancelled else { return }
            await self.drainRealtimeJournal(channelId: channelId, derivedKeys: derivedKeys)
            do {
                try await self.catchUpAndStoreMissedItems(
                    channelId: channelId,
                    derivedKeys: derivedKeys
                )
            } catch {
                self.syncStatus = .error(error.localizedDescription)
            }
        }
    }
    
    public func copyLocalToClipboard(_ item: LocalClipboardItem) {
        activeItemId = item.id
        if item.clipboardKind == .text,
           let rawData = item.rawData,
           let str = String(data: rawData, encoding: .utf8) {
            clipboardMonitor.writeToClipboard(.text(str, rtfData: item.rtfData))
        } else if item.clipboardKind == .image, let rawData = item.rawData {
            clipboardMonitor.writeToClipboard(.image(data: rawData, mimeType: item.mimeType ?? "image/jpeg", thumbnailData: item.thumbnailData))
        }
        notificationCenter.post(name: NSNotification.Name("closePopover"), object: nil)
    }

    public func copySensitiveTextToClipboard(_ text: String) {
        clipboardMonitor.writeToClipboard(.text(text, rtfData: nil))
    }
    
    
    // MARK: - Cloud Restore & Browse
    
    /// Restores cloud items into the local SwiftData database.
    /// Used by the Settings "Restore from Cloud" button and auto-restore on empty DB.
    public func restoreFromCloud(limit: Int = 50, since: Date? = nil) async -> Int {
        guard let derivedKeys = appState.derivedKeys else { return 0 }
        let channelId = derivedKeys.channelId
        
        do {
            var allRecords: [ClipboardItemRecord] = []
            var lastTimestampMicroseconds: Int64? = nil
            var lastId: UUID? = nil
            let pageSize = min(limit, 50)
            
            // Paginate to fetch up to `limit` items
            while allRecords.count < limit {
                let remaining = limit - allRecords.count
                let fetchLimit = min(remaining, pageSize)
                
                let records = try await clipboardRepository.fetchCloudItems(
                    channelId: channelId,
                    limit: fetchLimit,
                    beforeTimestampMicroseconds: lastTimestampMicroseconds,
                    beforeId: lastId,
                    deviceId: nil
                )
                
                guard !records.isEmpty else { break }
                
                // If a time filter is specified, stop when we reach items older than `since`
                if let since = since {
                    let filtered = records.filter { $0.createdAt >= since }
                    allRecords.append(contentsOf: filtered)
                    if filtered.count < records.count {
                        break // We've passed the time boundary
                    }
                } else {
                    allRecords.append(contentsOf: records)
                }
                
                // Move pagination cursor to the oldest item in this page
                lastTimestampMicroseconds = records.last.map {
                    ServerDate.microseconds(since1970: $0.createdAt)
                }
                lastId = records.last?.id
                
                // If we got fewer than requested, there are no more items
                if records.count < fetchLimit { break }
            }
            
            var restoredCount = 0
            try inboundJournal.enqueue(allRecords)

            for record in allRecords {
                do {
                    try await persistIncomingItem(record, derivedKeys: derivedKeys)
                    try inboundJournal.remove(id: record.id)
                    sharedStore.clearInboundFailure(id: record.id)
                    restoredCount += 1
                } catch {
                    recordInboundFailure(item: record, error: error)
                }
            }
            
            AppLogger.shared.info("Cloud restore: restored \(restoredCount) items", category: .sync)
            return restoredCount
        } catch {
            AppLogger.shared.error("Cloud restore failed", category: .sync, error: error)
            return 0
        }
    }
    
    public func copySharedItemToClipboard(id: UUID) async {
        do {
            let item = try await sharedStore.ensureFullContent(id: id)
            var copied = false
            if item.kind == .text, let rawData = item.rawData,
               let string = String(data: rawData, encoding: .utf8) {
                clipboardMonitor.writeToClipboard(.text(string, rtfData: nil))
                copied = true
            } else if item.kind == .image, let rawData = item.rawData {
                clipboardMonitor.writeToClipboard(
                    .image(
                        data: rawData,
                        mimeType: item.mimeType ?? "image/jpeg",
                        thumbnailData: item.thumbnailData
                    )
                )
                copied = true
            }
            if copied {
                activeItemId = id
                notificationCenter.post(
                    name: NSNotification.Name("closePopover"),
                    object: nil
                )
            }
        } catch {
            syncStatus = .error(error.localizedDescription)
        }
    }

    @discardableResult
    public func bookmarkSharedItem(id: UUID) async -> Bool {
        guard let context = modelContext else { return false }
        do {
            let item = try await sharedStore.ensureFullContent(id: id)
            let itemId = item.id
            if let existing = try context.fetch(
                FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == itemId })
            ).first {
                existing.isBookmarked = true
                existing.rawData = existing.rawData ?? item.rawData
                existing.thumbnailData = existing.thumbnailData ?? item.thumbnailData
                saveContext(context, message: "Failed to bookmark shared item")
                return true
            }

            let localItem = LocalClipboardItem(
                id: item.id,
                kind: item.kind,
                preview: item.preview,
                sourceDevice: item.deviceId.uuidString,
                timestamp: item.timestamp,
                isFromThisDevice: item.deviceId == deviceIdentityStore.deviceId,
                syncState: .synced,
                contentHash: item.rawData.flatMap(Self.stableContentHash),
                isBookmarked: true,
                rawData: item.rawData,
                thumbnailData: item.thumbnailData,
                mimeType: item.mimeType
            )
            guard let persistedId = onLocalItemCopied?(localItem),
                  let persisted = try context.fetch(
                    FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == persistedId })
                  ).first else {
                throw SharedItemsError.contentUnavailable
            }
            persisted.isBookmarked = true
            saveContext(context, message: "Failed to persist shared bookmark")
            return true
        } catch {
            syncStatus = .error(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    private func saveContext(_ context: ModelContext, message: String) -> Bool {
        do {
            try context.save()
            return true
        } catch {
            AppLogger.shared.error(message, category: .database, error: error)
            return false
        }
    }

    private func saveContextOrThrow(_ context: ModelContext) throws {
        try context.save()
    }

    @discardableResult
    private func applyTransition(
        _ transition: OutboundSyncTransition,
        to item: LocalClipboardItem
    ) -> Bool {
        do {
            try item.transitionSyncState(transition, now: clock.now())
            return true
        } catch {
            AppLogger.shared.error(
                "Illegal outbound state transition",
                category: .sync,
                error: error
            )
            syncStatus = .error(error.localizedDescription)
            return false
        }
    }

    private func saveCursor(for item: ClipboardItemRecord) {
        if let current = cursorStore.load(channelId: item.channelId),
           !CatchUpManager.isNewer(timestamp: item.createdAt, id: item.id, than: current) {
            return
        }
        cursorStore.save(
            SyncCursor(channelId: item.channelId, createdAt: item.createdAt, id: item.id)
        )
    }

    private nonisolated static func stableContentHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum OutboundRetryPolicy {
    static func delay(forAttempt attempt: Int) -> TimeInterval {
        let exponent = min(max(attempt - 1, 0), 8)
        return min(300, 2 * pow(2, Double(exponent)))
    }

    static func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if error is ClipboardRepositoryError || error is OutboundQueueError { return false }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let terminalCodes: Set<Int> = [
                NSURLErrorBadURL,
                NSURLErrorUnsupportedURL,
                NSURLErrorUserAuthenticationRequired,
                NSURLErrorServerCertificateHasBadDate,
                NSURLErrorServerCertificateUntrusted,
                NSURLErrorServerCertificateHasUnknownRoot,
                NSURLErrorServerCertificateNotYetValid,
                NSURLErrorClientCertificateRejected,
                NSURLErrorClientCertificateRequired
            ]
            return !terminalCodes.contains(nsError.code)
        }

        let message = String(describing: error).lowercased()
        let terminalMarkers = [
            "22023", "23505", "42501", "invalid channel", "invalid device",
            "credential rejected", "uuid collision", "does not match this clipboard item",
            "unknown clipboard insert result"
        ]
        return !terminalMarkers.contains(where: message.contains)
    }
}

enum OutboundQueueError: LocalizedError {
    case channelChanged
    case persistenceFailed

    var errorDescription: String? {
        switch self {
        case .channelChanged:
            return "This upload was queued for a different clipboard channel. Send it manually to rebind it."
        case .persistenceFailed:
            return "ClipSync could not durably save the outbound upload state."
        }
    }
}

private enum InboundSyncError: LocalizedError {
    case invalidTextPayload
    case missingImagePath
    case unsupportedKind(String)
    case unsupportedPayloadVersion(Int16)
    case corruptPayload
    case localPersistenceFailed
    case permanentFailureRequiresAcknowledgement
    case retryScheduled(Date)

    var failureKind: InboundItemJournal.FailureKind {
        switch self {
        case .unsupportedKind, .unsupportedPayloadVersion:
            return .incompatible
        case .invalidTextPayload, .missingImagePath, .corruptPayload:
            return .corrupt
        case .localPersistenceFailed, .permanentFailureRequiresAcknowledgement, .retryScheduled:
            return .retryable
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidTextPayload:
            return "The incoming text payload is missing or invalid."
        case .missingImagePath:
            return "The incoming image has no storage path."
        case .unsupportedKind(let kind):
            return "Unsupported incoming clipboard kind: \(kind)."
        case .unsupportedPayloadVersion(let version):
            return "Clipboard payload version \(version) requires a newer ClipSync build."
        case .corruptPayload:
            return "The encrypted clipboard payload is corrupt or cannot be authenticated."
        case .localPersistenceFailed:
            return "The incoming clipboard item could not be saved locally."
        case .permanentFailureRequiresAcknowledgement:
            return "A corrupt or incompatible clipboard item requires acknowledgement before catch-up can continue."
        case .retryScheduled(let date):
            return "The incoming clipboard item is scheduled to retry at \(date.formatted())."
        }
    }
}
