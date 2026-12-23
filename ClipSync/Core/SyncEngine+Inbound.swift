import Foundation

@MainActor
extension SyncEngine {
    func catchUpAndStoreMissedItems(channelId: String, derivedKeys: DerivedKeys) async throws {
        do {
            try await runCatchUp(channelId: channelId, derivedKeys: derivedKeys)
            clearResolvedCatchUpError()
        } catch {
            guard !Task.isCancelled else { throw error }
            let message = error.localizedDescription
            lastCatchUpError = message
            syncStatus = .error(message)
            throw error
        }
    }

    func runCatchUp(channelId: String, derivedKeys: DerivedKeys) async throws {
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
                            guard saveCursor(for: item) else {
                                throw InboundSyncError.cursorPersistenceFailed
                            }
                            try inboundJournal.remove(id: item.id)
                            sharedStore.clearInboundFailure(id: item.id)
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
                    // Stopping is not a failure of the item.
                    if !Task.isCancelled { recordInboundFailure(item: item, error: error) }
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

    func clearResolvedCatchUpError() {
        guard let lastCatchUpError else { return }
        if case .error(let currentMessage) = syncStatus,
           currentMessage == lastCatchUpError {
            syncStatus = .idle
        }
        self.lastCatchUpError = nil
    }
    

    func receiveRealtimeItem(_ item: ClipboardItemRecord) async {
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

    func drainRealtimeJournal(channelId: String, derivedKeys: DerivedKeys) async {
        guard !isDrainingRealtimeJournal else { return }
        isDrainingRealtimeJournal = true
        defer { isDrainingRealtimeJournal = false }

        var attemptedIds = Set<UUID>()
        publishJournalFailures(channelId: channelId)
        while !Task.isCancelled, let entry = inboundJournal.retryCandidates(channelId: channelId, now: clock.now())
            .first(where: { !attemptedIds.contains($0.record.id) }) {
            attemptedIds.insert(entry.record.id)
            do {
                try await persistIncomingItem(entry.record, derivedKeys: derivedKeys)
                try inboundJournal.remove(id: entry.record.id)
                sharedStore.clearInboundFailure(id: entry.record.id)
            } catch {
                guard !Task.isCancelled else { return }
                recordInboundFailure(item: entry.record, error: error)
                syncStatus = .error(error.localizedDescription)
            }
        }
        if !Task.isCancelled { scheduleInboundRetry(channelId: channelId, derivedKeys: derivedKeys) }
    }

    func persistIncomingItem(
        _ item: ClipboardItemRecord,
        derivedKeys: DerivedKeys,
        origin: PersistenceOrigin = .cloud
    ) async throws {
        syncStatus = .receiving

        let localItem = try await inboundPayloadDecoder.decode(
            item,
            keys: derivedKeys,
            currentDeviceId: deviceIdentityStore.deviceId
        )

        guard let persistedId = onLocalItemCopied?(localItem, origin),
              persistedId == item.id else {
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

    func recordInboundFailure(item: ClipboardItemRecord, error: Error) {
        let kind = inboundFailureKind(for: item.id, error: error)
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

    /// A missing image is retried a few times, then offered to the user to acknowledge so that it
    /// cannot hold back newer items for ever.
    private func inboundFailureKind(for id: UUID, error: Error) -> InboundItemJournal.FailureKind {
        guard case .missingCloudImage? = error as? InboundSyncError else {
            missingImageCounts[id] = nil
            return (error as? InboundSyncError)?.failureKind ?? .retryable
        }
        let count = missingImageCounts[id, default: 0] + 1
        missingImageCounts[id] = count
        return count >= Self.missingImageAttemptLimit ? .corrupt : .retryable
    }

    private static var missingImageAttemptLimit: Int { 3 }

    func publishJournalFailures(channelId: String) {
        removeAcknowledgedEntriesCoveredByCursor(channelId: channelId)
        for entry in inboundJournal.pending(channelId: channelId) where entry.failureKind != nil {
            publishFailure(entry)
        }
    }

    func removeAcknowledgedEntriesCoveredByCursor(channelId: String) {
        guard let cursor = cursorStore.load(channelId: channelId) else { return }
        for entry in inboundJournal.pending(channelId: channelId)
        where entry.acknowledgedAt != nil
            && !CatchUpManager.isNewer(
                timestamp: entry.record.createdAt,
                id: entry.record.id,
                than: cursor
            ) {
            do {
                try inboundJournal.remove(id: entry.record.id)
                sharedStore.clearInboundFailure(id: entry.record.id)
            } catch {
                AppLogger.shared.error(
                    "Failed to remove an acknowledged inbound journal entry",
                    category: .database,
                    error: error
                )
            }
        }
    }

    func publishFailure(_ entry: InboundItemJournal.Entry) {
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

    func scheduleInboundRetry(channelId: String, derivedKeys: DerivedKeys) {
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
            // Scheduling the next retry cancels `inboundRetryTask`, so the work must not run in it.
            self.inboundRetryTask = nil
            self.startInboundRetryWork(channelId: channelId, derivedKeys: derivedKeys)
        }
    }

    private func startInboundRetryWork(channelId: String, derivedKeys: DerivedKeys) {
        let previous = inboundWorkTask
        inboundWorkTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await drainRealtimeJournal(channelId: channelId, derivedKeys: derivedKeys)
            // Failures are recorded and rescheduled where they happen.
            try? await catchUpAndStoreMissedItems(channelId: channelId, derivedKeys: derivedKeys)
        }
    }
    
}
