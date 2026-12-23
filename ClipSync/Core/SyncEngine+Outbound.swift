import Foundation
import SwiftData

@MainActor
extension SyncEngine {
    func processOutbound(_ content: ClipboardContent) async {
        AppLogger.shared.info("processOutbound started", category: .sync)
        
        guard ContentProcessor.isWithinSizeLimit(content) else {
            AppLogger.shared.warning("Content too large to sync", category: .sync)
            syncStatus = .error("Content too large to sync")
            return
        }
        
        let itemId = UUID()
        let shouldAutoSync = preferences.autoSyncEnabled
        guard let localItem = await localItemFactory.makeItem(
            from: content,
            id: itemId,
            deviceId: deviceIdentityStore.deviceId,
            now: clock.now(),
            autoSync: shouldAutoSync
        ) else { return }
        
        // Pass to the app to save to SwiftData (unencrypted local DB)
        // Already on @MainActor — call directly
        guard let persistedItemId = self.onLocalItemCopied?(localItem, .localCapture) else {
            AppLogger.shared.error("Failed to persist clipboard item before sync", category: .database)
            syncStatus = .error("Failed to save clipboard item")
            return
        }
        activeItemId = persistedItemId
        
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
        clearPreparedUploadForOtherChannel(item)
        saveContext(context, message: "Failed to cancel outbound sync")
        if currentOutboundItemId == itemId {
            outboundDrainTask?.cancel()
        }
    }

    /// Removes the local copy. Any copy already in the cloud is unchanged.
    /// - Returns: `false` if the item was already gone.
    public func deleteLocalItem(id: UUID) throws -> Bool {
        guard let context = modelContext else { return false }
        // Delete before cancelling: cancelling erases the evidence that an upload was attempted.
        let isUploading = currentOutboundItemId == id
        let deleted = try ClipboardHistoryStore.delete(id: id, context: context, deletedItems: deletedItems)
        if isUploading { outboundDrainTask?.cancel() }
        return deleted
    }

    public func syncItemManually(itemId: UUID) {
        guard let context = modelContext else { return }
        guard let item = fetchLocalItem(id: itemId, context: context),
              item.outboundState != .synced else { return }
        guard applyTransition(.queueManual, to: item) else { return }
        clearPreparedUploadForOtherChannel(item)
        if saveContext(context, message: "Failed to enqueue manual sync") {
            scheduleOutboundDrain()
        }
    }

    public func autoSyncPreferenceChanged(enabled: Bool) {
        scheduleOutboundDrain()
    }

    func scheduleOutboundDrain() {
        guard isRunning,
              appState.derivedKeys != nil,
              appState.isDeviceRegistered,
              outboundDrainTask == nil else { return }
        outboundRetryTask?.cancel()
        outboundRetryTask = nil
        outboundDrainTask = Task { [weak self] in
            await self?.drainOutboundQueue()
        }
    }

    func drainOutboundQueue() async {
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
        guard let queued = fetchLocalItem(id: id, context: context) else { return }
        let identity: DeviceIdentity
        let prepared: PreparedOutboundUpload
        do {
            identity = try deviceIdentityStore.requireIdentity()
            prepared = try await prepareUpload(for: queued, keys: keys, context: context)
        } catch {
            if let fresh = fetchLocalItem(id: id, context: context) {
                markOutboundFailure(fresh, error: error, context: context)
            }
            return
        }

        // The item can be deleted during any suspension, so fetch it again after each one and
        // keep plain copies of the values the upload needs.
        guard let item = fetchLocalItem(id: id, context: context) else { return }
        let kind = item.clipboardKind
        let mimeType = item.mimeType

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
            if kind == .text {
                _ = try await outboundRepository.insertClipboardItem(
                    id: id,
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
                    id: id,
                    data: encryptedImage
                )
                _ = try await outboundRepository.insertClipboardItem(
                    id: id,
                    channelId: keys.channelId,
                    deviceId: identity.deviceId,
                    deviceSecret: identity.secret,
                    kind: ClipboardItemKind.image.persistedValue,
                    payloadVersion: 1,
                    ciphertext: nil,
                    imagePath: storagePath,
                    thumbnailCiphertext: prepared.thumbnailCiphertext,
                    mimeType: mimeType
                )
            }

            guard let fresh = fetchLocalItem(id: id, context: context) else { return }
            guard applyTransition(.uploadSucceeded, to: fresh) else { return }
            clearPreparedUpload(fresh)
            guard saveContext(context, message: "Failed to mark queued item as synced") else {
                // Preserve the last durable uploading state and prepared bytes. Startup
                // recovery can retry the same idempotent cloud item UUID safely.
                context.rollback()
                syncStatus = .error(
                    "The cloud upload completed, but its local state could not be saved. Restart ClipSync to recover it safely."
                )
                return
            }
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

    func prepareUpload(
        for item: LocalClipboardItem,
        keys: DerivedKeys,
        context: ModelContext
    ) async throws -> PreparedOutboundUpload {
        let itemId = item.id
        let prepared = try await outboundPayloadPreparer.prepare(item, keys: keys)
        guard prepared.requiresPersistence else { return prepared }
        guard let item = fetchLocalItem(id: itemId, context: context) else { throw CancellationError() }
        item.pendingChannelId = keys.channelId
        item.pendingCiphertext = prepared.ciphertext
        item.pendingEncryptedImage = prepared.encryptedImage
        item.pendingThumbnailCiphertext = prepared.thumbnailCiphertext
        try saveContextOrThrow(context)
        return prepared
    }

    func nextEligibleOutboundItem(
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

    func scheduleNextOutboundRetry() {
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

    func returnActiveUploadToPending() {
        guard let id = currentOutboundItemId,
              let context = modelContext,
              let item = fetchLocalItem(id: id, context: context),
              item.outboundState == .uploading else { return }
        guard item.recoverInterruptedSyncIfNeeded(now: clock.now()) else { return }
        saveContext(context, message: "Failed to return active upload to pending")
    }

    func markTerminalFailure(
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

    func markOutboundFailure(
        _ item: LocalClipboardItem,
        error: Error,
        context: ModelContext
    ) {
        let isRetryable = OutboundRetryPolicy.isRetryable(error)
        // The message can quote server data, so only its type and code are logged.
        AppLogger.shared.warning(
            "Upload failed: item \(item.id), attempt \(item.syncAttemptCount), "
                + "\(SupabaseFailure.logDescription(error)), \(isRetryable ? "will retry" : "needs attention")",
            category: .sync
        )
        if isRetryable {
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

    func enqueueAutomaticSync(itemId: UUID) -> Bool {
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

    /// An item ID may already be stored with these exact bytes, so a retry must send them again.
    /// Only sending to a different channel may encrypt the item anew.
    private func clearPreparedUploadForOtherChannel(_ item: LocalClipboardItem) {
        guard let pending = item.pendingChannelId,
              let current = appState.derivedKeys?.channelId,
              pending != current else { return }
        clearPreparedUpload(item)
    }

    func clearPreparedUpload(_ item: LocalClipboardItem) {
        item.pendingChannelId = nil
        item.pendingCiphertext = nil
        item.pendingEncryptedImage = nil
        item.pendingThumbnailCiphertext = nil
    }

    func fetchLocalItem(id: UUID, context: ModelContext) -> LocalClipboardItem? {
        let descriptor = FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == id })
        do {
            return try context.fetch(descriptor).first
        } catch {
            AppLogger.shared.error("Failed to fetch local clipboard item", category: .database, error: error)
            return nil
        }
    }

}
