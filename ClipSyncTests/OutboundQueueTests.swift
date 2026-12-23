import CryptoKit
import Foundation
import SwiftData
import Supabase
import XCTest
@testable import ClipSync

@MainActor
final class OutboundQueueTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 2_000_000_000)

    func testInterruptedAndLegacyStatesRecoverDeterministically() {
        XCTAssertEqual(OutboundQueueStateMachine.recoveredState(from: .legacySyncing), .pending)
        XCTAssertEqual(OutboundQueueStateMachine.recoveredState(from: .uploading), .pending)
        XCTAssertEqual(OutboundQueueStateMachine.recoveredState(from: .legacyFailed), .terminalFailure)
        XCTAssertNil(OutboundQueueStateMachine.recoveredState(from: .local))
        XCTAssertNil(OutboundQueueStateMachine.recoveredState(from: .pending))
        XCTAssertNil(OutboundQueueStateMachine.recoveredState(from: .retryWaiting))
        XCTAssertNil(OutboundQueueStateMachine.recoveredState(from: .synced))
        XCTAssertNil(OutboundQueueStateMachine.recoveredState(from: .terminalFailure))
        XCTAssertNil(OutboundQueueStateMachine.recoveredState(from: .unknown("future")))
    }

    func testAutomaticPendingWorkPausesWhileManualWorkRemainsEligible() {
        XCTAssertFalse(
            OutboundQueueStateMachine.isEligible(
                state: .pending,
                nextRetryAt: nil,
                requestedAutomatically: true,
                autoSyncEnabled: false,
                now: fixedNow
            )
        )
        XCTAssertTrue(
            OutboundQueueStateMachine.isEligible(
                state: .pending,
                nextRetryAt: nil,
                requestedAutomatically: false,
                autoSyncEnabled: false,
                now: fixedNow
            )
        )
    }

    func testRetryDeadlineAndBackoffAreBounded() {
        XCTAssertFalse(
            OutboundQueueStateMachine.isEligible(
                state: .retryWaiting,
                nextRetryAt: fixedNow.addingTimeInterval(10),
                requestedAutomatically: false,
                autoSyncEnabled: true,
                now: fixedNow
            )
        )
        XCTAssertTrue(
            OutboundQueueStateMachine.isEligible(
                state: .retryWaiting,
                nextRetryAt: fixedNow,
                requestedAutomatically: false,
                autoSyncEnabled: true,
                now: fixedNow
            )
        )
        XCTAssertEqual(OutboundRetryPolicy.delay(forAttempt: 1), 2)
        XCTAssertEqual(OutboundRetryPolicy.delay(forAttempt: 20), 300)
    }

    func testPayloadServicesPreserveTypedLocalAndPreparedOutboundContracts() async throws {
        let now = fixedNow
        let keys = testKeys()
        let rtf = Data("rtf".utf8)
        let created = await LocalClipboardItemFactory().makeItem(
            from: .text("Hello", rtfData: rtf),
            id: UUID(),
            deviceId: UUID(),
            now: now,
            autoSync: true
        )
        let local = try XCTUnwrap(created)
        XCTAssertEqual(local.clipboardKind, .text)
        XCTAssertEqual(local.outboundState, .pending)
        XCTAssertEqual(local.rtfData, rtf)

        let preparer = OutboundPayloadPreparer()
        let first = try await preparer.prepare(local, keys: keys)
        XCTAssertTrue(first.requiresPersistence)
        local.pendingChannelId = keys.channelId
        local.pendingCiphertext = first.ciphertext
        let retry = try await preparer.prepare(local, keys: keys)
        XCTAssertFalse(retry.requiresPersistence)
        XCTAssertEqual(first.ciphertext, retry.ciphertext)
    }

    func testTransitionsUpdateStateAndMetadataAtomically() throws {
        let item = makeItem(
            state: .terminalFailure,
            attemptCount: 4,
            nextRetryAt: fixedNow.addingTimeInterval(30),
            error: "Previous failure",
            requestedAutomatically: true
        )

        try item.transitionSyncState(.queueManual, now: fixedNow)
        XCTAssertEqual(item.outboundState, .pending)
        XCTAssertEqual(item.syncState, "pending")
        XCTAssertEqual(item.syncAttemptCount, 0)
        XCTAssertNil(item.syncNextRetryAt)
        XCTAssertNil(item.syncError)
        XCTAssertFalse(item.syncRequestedAutomatically)

        try item.transitionSyncState(.beginUpload, now: fixedNow)
        XCTAssertEqual(item.outboundState, .uploading)
        XCTAssertEqual(item.syncAttemptCount, 1)

        let retryAt = fixedNow.addingTimeInterval(2)
        try item.transitionSyncState(
            .scheduleRetry(message: "Offline", retryAt: retryAt),
            now: fixedNow
        )
        XCTAssertEqual(item.outboundState, .retryWaiting)
        XCTAssertEqual(item.syncNextRetryAt, retryAt)
        XCTAssertEqual(item.syncError, "Offline")

        XCTAssertThrowsError(try item.transitionSyncState(.uploadSucceeded, now: fixedNow))
        XCTAssertEqual(item.outboundState, .retryWaiting)
    }

    func testRecoveryOnlyMutatesActuallyInterruptedRows() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let states: [OutboundSyncState] = [
            .local,
            .pending,
            .retryWaiting,
            .synced,
            .terminalFailure,
            .uploading,
            .legacySyncing,
            .legacyFailed,
            .unknown("future-state")
        ]
        let items = states.map { state in
            makeItem(state: state, updatedAt: nil)
        }
        items.forEach(context.insert)
        try context.save()

        let engine = makeEngine()
        engine.modelContext = context
        engine.recoverInterruptedUploads()

        XCTAssertEqual(items[0].outboundState, .local)
        XCTAssertEqual(items[1].outboundState, .pending)
        XCTAssertEqual(items[2].outboundState, .retryWaiting)
        XCTAssertEqual(items[3].outboundState, .synced)
        XCTAssertEqual(items[4].outboundState, .terminalFailure)
        XCTAssertEqual(items[5].outboundState, .pending)
        XCTAssertEqual(items[6].outboundState, .pending)
        XCTAssertEqual(items[7].outboundState, .terminalFailure)
        XCTAssertEqual(items[8].outboundState, .unknown("future-state"))

        for index in 0...4 {
            XCTAssertNil(items[index].syncUpdatedAt)
        }
        XCTAssertEqual(items[5].syncUpdatedAt, fixedNow)
        XCTAssertEqual(items[6].syncUpdatedAt, fixedNow)
        XCTAssertEqual(items[7].syncUpdatedAt, fixedNow)
        XCTAssertNil(items[8].syncUpdatedAt)
    }

    func testManualRetryRepairsLegacyAndUnknownStates() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let legacy = makeItem(state: .legacyFailed, attemptCount: 3, error: "Legacy")
        let unknown = makeItem(state: .unknown("future-state"), attemptCount: 2, error: "Unknown")
        context.insert(legacy)
        context.insert(unknown)
        try context.save()

        let engine = makeEngine()
        engine.modelContext = context
        engine.syncItemManually(itemId: legacy.id)
        engine.syncItemManually(itemId: unknown.id)

        for item in [legacy, unknown] {
            XCTAssertEqual(item.outboundState, .pending)
            XCTAssertEqual(item.syncAttemptCount, 0)
            XCTAssertNil(item.syncError)
            XCTAssertFalse(item.syncRequestedAutomatically)
        }
    }

    func testUnknownStateIsNeverAutomaticallyEligible() {
        let unknown = OutboundSyncState(persistedValue: "mystery-state")
        XCTAssertFalse(
            OutboundQueueStateMachine.isEligible(
                state: unknown,
                nextRetryAt: nil,
                requestedAutomatically: false,
                autoSyncEnabled: true,
                now: fixedNow
            )
        )
        XCTAssertNil(OutboundQueueStateMachine.recoveredState(from: unknown))
        XCTAssertNil(OutboundQueueStateMachine.nextState(from: unknown, via: .beginUpload))
        XCTAssertEqual(OutboundQueueStateMachine.nextState(from: unknown, via: .queueManual), .pending)
    }

    func testRetryPolicySeparatesNetworkAndImmutablePayloadFailures() {
        XCTAssertTrue(OutboundRetryPolicy.isRetryable(URLError(.notConnectedToInternet)))
        XCTAssertFalse(
            OutboundRetryPolicy.isRetryable(
                ClipboardRepositoryError.storageObjectCollision("item.enc")
            )
        )
        XCTAssertFalse(
            OutboundRetryPolicy.isRetryable(
                NSError(domain: "PostgREST", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "42501 Device credential rejected"
                ])
            )
        )
    }

    func testPreparedCiphertextSurvivesAutomaticRetryAndIsReusedOnSuccess() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let repository = FlakyOutboundRepository()
        let identity = DeviceIdentity(
            deviceId: UUID(uuidString: "00000000-0000-0000-0000-0000000000AB")!,
            secret: String(repeating: "B", count: 43)
        )
        let engine = makeEngine(repository: repository, identity: identity)
        engine.modelContext = context
        let item = LocalClipboardItem(
            kind: .text,
            preview: "durable",
            sourceDevice: UUID().uuidString,
            isFromThisDevice: true,
            syncState: .pending,
            rawData: Data("durable payload".utf8)
        )
        context.insert(item)
        try context.save()
        let keys = testKeys()

        await engine.uploadQueuedItem(id: item.id, keys: keys, context: context)
        let firstCiphertext = try XCTUnwrap(item.pendingCiphertext)
        XCTAssertEqual(item.outboundState, .retryWaiting)
        XCTAssertEqual(item.syncNextRetryAt, fixedNow.addingTimeInterval(2))

        await repository.allowSuccess()
        await engine.uploadQueuedItem(id: item.id, keys: keys, context: context)

        XCTAssertEqual(item.outboundState, .synced)
        XCTAssertNil(item.pendingCiphertext)
        let attemptedCiphertexts = await repository.attemptedCiphertexts
        XCTAssertEqual(attemptedCiphertexts, [firstCiphertext, firstCiphertext])
        let insertedIdentity = await repository.insertedIdentity
        XCTAssertEqual(insertedIdentity?.deviceId, identity.deviceId)
        XCTAssertEqual(insertedIdentity?.deviceSecret, identity.secret)
    }

    func testCommittedInsertWithLostResponseConvergesWithoutDuplicateRows() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let repository = LostResponseOutboundRepository()
        let engine = makeEngine(repository: repository)
        engine.modelContext = context
        let item = LocalClipboardItem(
            kind: .text,
            preview: "committed before timeout",
            sourceDevice: UUID().uuidString,
            isFromThisDevice: true,
            syncState: .pending,
            rawData: Data("one immutable payload".utf8)
        )
        context.insert(item)
        try context.save()
        let keys = testKeys()

        await engine.uploadQueuedItem(id: item.id, keys: keys, context: context)

        let preparedCiphertext = try XCTUnwrap(item.pendingCiphertext)
        XCTAssertEqual(item.outboundState, .retryWaiting)
        let firstSnapshot = await repository.snapshot()
        XCTAssertEqual(firstSnapshot.rowCount, 1)
        XCTAssertEqual(firstSnapshot.attemptCount, 1)

        await engine.uploadQueuedItem(id: item.id, keys: keys, context: context)

        XCTAssertEqual(item.outboundState, .synced)
        XCTAssertNil(item.pendingCiphertext)
        let finalSnapshot = await repository.snapshot()
        XCTAssertEqual(finalSnapshot.rowCount, 1)
        XCTAssertEqual(finalSnapshot.attemptCount, 2)
        XCTAssertEqual(finalSnapshot.committedCiphertext, preparedCiphertext)
    }

    func testInterruptedImageUploadResumesWithSameBytesWithoutDuplicates() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let repository = InterruptedImageRepository()
        let firstEngine = makeEngine(repository: repository)
        firstEngine.modelContext = context
        let item = LocalClipboardItem(
            kind: .image,
            preview: "Interrupted image",
            sourceDevice: UUID().uuidString,
            isFromThisDevice: true,
            syncState: .pending,
            rawData: Data(repeating: 0xA5, count: 4_096),
            thumbnailData: Data(repeating: 0x5A, count: 256),
            mimeType: "image/jpeg"
        )
        context.insert(item)
        try context.save()
        let keys = testKeys()

        await firstEngine.uploadQueuedItem(id: item.id, keys: keys, context: context)

        let preparedImage = try XCTUnwrap(item.pendingEncryptedImage)
        XCTAssertEqual(item.outboundState, .retryWaiting)
        let interrupted = await repository.snapshot()
        XCTAssertEqual(interrupted.objectCount, 1)
        XCTAssertEqual(interrupted.rowCount, 0)

        let restartedEngine = makeEngine(repository: repository)
        restartedEngine.modelContext = context
        await restartedEngine.uploadQueuedItem(id: item.id, keys: keys, context: context)

        XCTAssertEqual(item.outboundState, .synced)
        XCTAssertNil(item.pendingEncryptedImage)
        let recovered = await repository.snapshot()
        XCTAssertEqual(recovered.objectCount, 1)
        XCTAssertEqual(recovered.rowCount, 1)
        XCTAssertEqual(recovered.uploadAttempts, 2)
        XCTAssertEqual(recovered.committedImage, preparedImage)
    }

    func testTerminalServerFailureRemainsActionableAndManualRetrySucceeds() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let repository = TerminalFailureRepository()
        let engine = makeEngine(repository: repository)
        engine.modelContext = context
        let item = LocalClipboardItem(
            kind: .text,
            preview: "Terminal retry",
            sourceDevice: UUID().uuidString,
            isFromThisDevice: true,
            syncState: .pending,
            rawData: Data("retry after server correction".utf8)
        )
        context.insert(item)
        try context.save()
        let keys = testKeys()

        await engine.uploadQueuedItem(id: item.id, keys: keys, context: context)

        XCTAssertEqual(item.outboundState, .terminalFailure)
        XCTAssertTrue(item.syncError?.contains("Device credential rejected") == true)
        XCTAssertNil(item.syncNextRetryAt)

        await repository.allowSuccess()
        engine.syncItemManually(itemId: item.id)
        XCTAssertEqual(item.outboundState, .pending)
        XCTAssertNil(item.syncError)
        await engine.uploadQueuedItem(id: item.id, keys: keys, context: context)

        XCTAssertEqual(item.outboundState, .synced)
        let completedRowCount = await repository.completedRowCount()
        let attempts = await repository.attempts()
        XCTAssertEqual(completedRowCount, 1)
        XCTAssertEqual(attempts, 2)
    }

    func testSuccessfulEmptyCatchUpClearsItsPreviousDegradedStatus() async {
        let realtime = FakeRealtimeManager()
        let catchUp = RecoveringCatchUpManager()
        let engine = makeEngine(
            realtimeManager: realtime,
            catchUpManager: catchUp,
            appState: FakeAppState(derivedKeys: testKeys())
        )

        engine.startRemoteSync()
        await waitUntil {
            if case .error("Synthetic catch-up failure") = engine.syncStatus { return true }
            return false
        }

        catchUp.shouldFail = false
        realtime.simulateReconnect()
        await waitUntil {
            if case .idle = engine.syncStatus { return true }
            return false
        }
    }

    func testCatchUpDoesNotAdvanceCursorWhenPersistenceReturnsDifferentUUID() async throws {
        let keys = testKeys()
        let cloudId = UUID(uuidString: "00000000-0000-0000-0000-0000000000BB")!
        let ciphertext = try Encryption.encrypt(Data("cloud payload".utf8), using: keys.encryptionKey)
            .base64EncodedString()
        let record = ClipboardItemRecord(
            id: cloudId,
            channelId: keys.channelId,
            deviceId: UUID(),
            kind: "text",
            ciphertext: ciphertext,
            createdAt: fixedNow
        )
        let cursorStore = FakeCursorStore()
        let engine = makeEngine(
            catchUpManager: SinglePageCatchUpManager(record: record),
            appState: FakeAppState(derivedKeys: keys),
            cursorStore: cursorStore
        )
        engine.onLocalItemCopied = { _, _ in UUID() }

        engine.startRemoteSync()

        await waitUntil {
            if case .error(let message) = engine.syncStatus {
                return message.contains("persist") || message.contains("save")
            }
            return false
        }
        XCTAssertNil(cursorStore.load(channelId: keys.channelId))
    }

    func testAuthenticatedNonImagePayloadIsCorruptAndCannotAdvanceCursor() async throws {
        let keys = testKeys()
        let cloudId = UUID()
        let encryptedBytes = try Encryption.encrypt(
            Data("not actually an image".utf8),
            using: keys.encryptionKey
        )
        let record = ClipboardItemRecord(
            id: cloudId,
            channelId: keys.channelId,
            deviceId: UUID(),
            kind: "image",
            imagePath: "\(cloudId).enc",
            mimeType: "image/png",
            createdAt: fixedNow
        )
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PR005-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let journal = InboundItemJournal(fileURL: journalURL)
        let cursorStore = FakeCursorStore()
        let engine = makeEngine(
            repository: InboundImageRepository(encryptedImage: encryptedBytes),
            catchUpManager: SinglePageCatchUpManager(record: record),
            appState: FakeAppState(derivedKeys: keys),
            cursorStore: cursorStore,
            inboundJournal: journal
        )
        engine.onLocalItemCopied = { item, _ in item.id }

        engine.startRemoteSync()

        await waitUntil {
            journal.entry(id: cloudId)?.failureKind == .corrupt
        }
        XCTAssertNil(cursorStore.load(channelId: keys.channelId))
        XCTAssertEqual(journal.entry(id: cloudId)?.failureKind, .corrupt)
    }

    func testAcknowledgedInboundFailureIsRemovedAfterCursorCoversIt() throws {
        let channelId = String(repeating: "d", count: 64)
        let record = ClipboardItemRecord(
            id: UUID(),
            channelId: channelId,
            deviceId: UUID(),
            kind: "text",
            ciphertext: "unreadable",
            createdAt: fixedNow
        )
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AcknowledgedJournal-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let journal = InboundItemJournal(fileURL: journalURL)
        try journal.enqueue([record])
        try journal.markFailed(
            id: record.id,
            error: NSError(domain: "Inbound", code: 1),
            kind: .corrupt,
            now: fixedNow
        )
        try journal.acknowledgePermanentFailure(id: record.id, now: fixedNow)

        let cursorStore = FakeCursorStore()
        cursorStore.save(
            SyncCursor(channelId: channelId, createdAt: record.createdAt, id: record.id)
        )
        let engine = makeEngine(cursorStore: cursorStore, inboundJournal: journal)

        engine.removeAcknowledgedEntriesCoveredByCursor(channelId: channelId)

        XCTAssertNil(journal.entry(id: record.id))
        XCTAssertTrue(journal.pending(channelId: channelId).isEmpty)
    }

    func testDeletingAnItemDuringItsUploadStopsCleanlyAndIsRemembered() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let item = makeItem(state: .pending)
        context.insert(item)
        try context.save()
        let itemId = item.id

        let repository = DeletingOutboundRepository()
        let engine = makeEngine(repository: repository)
        engine.modelContext = context
        repository.onInsert = { _ = try? engine.deleteLocalItem(id: itemId) }

        await engine.uploadQueuedItem(id: itemId, keys: testKeys(), context: context)

        XCTAssertEqual(repository.insertCount, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LocalClipboardItem>()), 0)
        XCTAssertTrue(engine.deletedItems.contains(itemId))
    }

    func testManualRetrySendsTheSameEncryptedBytes() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let keys = testKeys()
        let item = makeItem(state: .terminalFailure)
        item.pendingChannelId = keys.channelId
        item.pendingCiphertext = "already-sent"
        let moved = makeItem(state: .terminalFailure)
        moved.pendingChannelId = "previous channel"
        moved.pendingCiphertext = "other channel"
        context.insert(item)
        context.insert(moved)
        try context.save()
        let appState = FakeAppState(derivedKeys: keys)
        let engine = makeEngine(appState: appState)
        engine.modelContext = context

        engine.syncItemManually(itemId: item.id)
        XCTAssertEqual(item.pendingCiphertext, "already-sent")
        engine.cancelSync(itemId: item.id)
        XCTAssertEqual(item.pendingCiphertext, "already-sent")

        appState.derivedKeys = nil
        engine.syncItemManually(itemId: moved.id)
        XCTAssertEqual(moved.pendingCiphertext, "other channel", "Unknown channel: keep the bytes")
        engine.cancelSync(itemId: moved.id)
        appState.derivedKeys = keys
        engine.syncItemManually(itemId: moved.id)
        XCTAssertNil(moved.pendingCiphertext, "A different channel needs new encryption")
        XCTAssertNil(moved.pendingChannelId)
    }

    func testUploadsWaitUntilThisMacIsRegistered() async throws {
        let container = try makeContainer()
        let item = makeItem(state: .pending)
        container.mainContext.insert(item)
        try container.mainContext.save()
        let appState = FakeAppState(derivedKeys: testKeys())
        appState.isDeviceRegistered = false
        let repository = DeletingOutboundRepository()
        let engine = makeEngine(repository: repository, appState: appState)
        engine.modelContext = container.mainContext

        engine.startRemoteSync()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(repository.insertCount, 0)
        XCTAssertEqual(item.outboundState, .pending)

        appState.isDeviceRegistered = true
        engine.deviceRegistrationChanged()
        await waitUntil { item.outboundState == .synced }
        XCTAssertEqual(repository.insertCount, 1)
        engine.stop()
    }

    func testRetryAndReconnectKeepTheSharedListButDisconnectClearsIt() {
        let store = FakeSharedStore()
        let engine = makeEngine(appState: FakeAppState(derivedKeys: testKeys()), sharedStore: store)
        engine.startRemoteSync()
        engine.prepareForRetry()
        XCTAssertEqual(store.resetCount, 0)
        engine.stop()
        XCTAssertEqual(store.resetCount, 1)
    }

    func testMissingCloudImageIsRetriedThenOfferedForAcknowledgement() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-image-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = InboundItemJournal(fileURL: directory.appendingPathComponent("journal.json"))
        let keys = testKeys()
        let id = UUID()
        let record = ClipboardItemRecord(
            id: id, channelId: keys.channelId, deviceId: UUID(), kind: "image",
            ciphertext: nil, imagePath: "\(id.uuidString).enc", mimeType: "image/png", createdAt: fixedNow
        )
        try journal.enqueue([record])
        let repository = DeletingOutboundRepository()
        let engine = makeEngine(repository: repository, inboundJournal: journal)

        func attempt(_ error: Error) async throws -> InboundItemJournal.FailureKind? {
            repository.downloadError = error
            try journal.retryNow(id: id)
            do {
                try await engine.persistIncomingItem(record, derivedKeys: keys)
                XCTFail("The download should have failed")
            } catch {
                engine.recordInboundFailure(item: record, error: error)
            }
            return journal.entry(id: id)?.failureKind
        }
        let missing = StorageError(statusCode: "404", message: "Object not found", error: "not_found")
        for error in [missing, missing, URLError(.timedOut), missing, missing] as [Error] {
            let kind = try await attempt(error)
            XCTAssertEqual(kind, .retryable)
        }
        let kind = try await attempt(missing)
        XCTAssertEqual(kind, .corrupt, "Three in a row")
    }

    func testInboundRetryFinishesInsteadOfCancellingItself() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inbound-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = InboundItemJournal(fileURL: directory.appendingPathComponent("journal.json"))
        let keys = testKeys()
        let encrypted = try Encryption.encrypt(Data("hello".utf8), using: keys.encryptionKey)
        let record = ClipboardItemRecord(
            id: UUID(), channelId: keys.channelId, deviceId: UUID(), kind: "text",
            ciphertext: encrypted.base64EncodedString(), createdAt: fixedNow
        )
        let engine = makeEngine(appState: FakeAppState(derivedKeys: keys), inboundJournal: journal)
        var wasCancelled: [Bool] = []
        engine.onLocalItemCopied = { item, _ in
            wasCancelled.append(Task.isCancelled)
            return wasCancelled.count < 3 ? nil : item.id
        }
        try journal.enqueue([record])
        try journal.markFailed(
            id: record.id, error: URLError(.timedOut), kind: .retryable, now: fixedNow.addingTimeInterval(-10)
        )
        // The first failure sets a retry time in the future, so make it due each time.
        for _ in 0..<3 {
            try journal.retryNow(id: record.id)
            engine.scheduleInboundRetry(channelId: keys.channelId, derivedKeys: keys)
            let before = wasCancelled.count
            await waitUntil { wasCancelled.count > before }
        }
        await waitUntil { journal.entry(id: record.id) == nil }
        XCTAssertFalse(wasCancelled.contains(true))
    }

    func testInboundWorkThatOutlivesADisconnectDoesNotScheduleRetries() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("late-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = InboundItemJournal(fileURL: directory.appendingPathComponent("journal.json"))
        let keys = testKeys()
        let record = ClipboardItemRecord(
            id: UUID(), channelId: keys.channelId, deviceId: UUID(), kind: "text",
            ciphertext: "AA==", createdAt: fixedNow
        )
        try journal.enqueue([record])
        try journal.markFailed(id: record.id, error: URLError(.timedOut), kind: .retryable, now: fixedNow)

        let appState = FakeAppState(derivedKeys: keys)
        let engine = makeEngine(appState: appState, inboundJournal: journal)
        engine.scheduleInboundRetry(channelId: keys.channelId, derivedKeys: keys)
        XCTAssertNotNil(engine.inboundRetryTask)
        engine.stop()
        appState.derivedKeys = nil
        engine.scheduleInboundRetry(channelId: keys.channelId, derivedKeys: keys)
        XCTAssertNil(engine.inboundRetryTask)
    }

    func testCatchUpContinuesWhenAPageFailsAfterAManualRetry() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("page-failure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = InboundItemJournal(fileURL: directory.appendingPathComponent("journal.json"))
        let keys = testKeys()
        let record = ClipboardItemRecord(
            id: UUID(), channelId: keys.channelId, deviceId: UUID(), kind: "text",
            ciphertext: try Encryption.encrypt(Data("hello".utf8), using: keys.encryptionKey)
                .base64EncodedString(),
            createdAt: fixedNow
        )
        let catchUp = FlakyCatchUpManager()
        let engine = makeEngine(
            catchUpManager: catchUp, appState: FakeAppState(derivedKeys: keys), inboundJournal: journal
        )
        engine.onLocalItemCopied = { item, _ in item.id }
        engine.startRemoteSync()
        await waitUntil { catchUp.calls >= 1 }
        try journal.enqueue([record])
        try journal.markFailed(id: record.id, error: URLError(.timedOut), kind: .retryable, now: fixedNow)

        let before = catchUp.calls
        catchUp.failures = 1
        engine.retryInboundItem(id: record.id)
        await waitUntil { catchUp.calls >= before + 2 }
        XCTAssertNil(journal.entry(id: record.id))
        engine.stop()
    }

    func testQuickCopiesAreAllSavedInOrder() async throws {
        let engine = makeEngine()
        var saved: [String] = []
        let existingId = UUID()
        engine.onLocalItemCopied = { item, _ in
            saved.append(item.preview)
            return item.preview == "third" ? existingId : item.id
        }
        for text in ["first", "second", "third"] { engine.handleClipboardChange(.text(text)) }
        engine.handleClipboardChange(.unsupported)
        await waitUntil { saved.count == 3 }

        XCTAssertEqual(saved, ["first", "second", "third"])
        await waitUntil { engine.activeItemId == existingId }
        if case .error(let message) = engine.syncStatus { XCTFail(message) }

        engine.handleClipboardChange(.tooLarge)
        await waitUntil { if case .error = engine.syncStatus { true } else { false } }
        XCTAssertEqual(engine.activeItemId, existingId, "Nothing new was saved")
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = ClipSyncSchema.current
        return try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    private func makeItem(
        state: OutboundSyncState,
        attemptCount: Int = 0,
        nextRetryAt: Date? = nil,
        error: String? = nil,
        requestedAutomatically: Bool = false,
        updatedAt: Date? = nil
    ) -> LocalClipboardItem {
        LocalClipboardItem(
            kind: .text,
            preview: state.persistedValue,
            sourceDevice: UUID().uuidString,
            isFromThisDevice: true,
            syncState: state,
            syncError: error,
            syncAttemptCount: attemptCount,
            syncNextRetryAt: nextRetryAt,
            syncUpdatedAt: updatedAt,
            syncRequestedAutomatically: requestedAutomatically,
            rawData: Data("payload".utf8)
        )
    }

    private func makeEngine(
        identity: DeviceIdentity = DeviceIdentity(
            deviceId: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!,
            secret: String(repeating: "A", count: 43)
        ),
        realtimeManager: (any RealtimeManaging)? = nil,
        catchUpManager: (any CatchUpManaging)? = nil,
        appState: (any AppStateProviding)? = nil,
        cursorStore: (any SyncCursorStoring)? = nil,
        inboundJournal: (any InboundItemJournaling)? = nil,
        sharedStore: (any SharedItemsStoring)? = nil
    ) -> SyncEngine {
        makeEngine(
            repository: FlakyOutboundRepository(),
            identity: identity,
            realtimeManager: realtimeManager,
            catchUpManager: catchUpManager,
            appState: appState,
            cursorStore: cursorStore,
            inboundJournal: inboundJournal,
            sharedStore: sharedStore
        )
    }

    private func makeEngine<Repository>(
        repository: Repository,
        identity: DeviceIdentity = DeviceIdentity(
            deviceId: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!,
            secret: String(repeating: "A", count: 43)
        ),
        realtimeManager: (any RealtimeManaging)? = nil,
        catchUpManager: (any CatchUpManaging)? = nil,
        appState: (any AppStateProviding)? = nil,
        cursorStore: (any SyncCursorStoring)? = nil,
        inboundJournal: (any InboundItemJournaling)? = nil,
        sharedStore: (any SharedItemsStoring)? = nil
    ) -> SyncEngine where Repository: OutboundClipboardRepositoryProtocol & ClipboardRepositoryProtocol {
        let clockNow = fixedNow
        let resolvedRealtimeManager = realtimeManager ?? FakeRealtimeManager()
        let resolvedCatchUpManager = catchUpManager ?? FakeCatchUpManager()
        let resolvedAppState = appState ?? FakeAppState()
        return SyncEngine(
            dependencies: SyncEngineDependencies(
                sharedStore: sharedStore ?? FakeSharedStore(),
                deviceDirectory: FakeDeviceDirectory(),
                clipboardMonitor: FakeClipboardMonitor(),
                realtimeManager: resolvedRealtimeManager,
                catchUpManager: resolvedCatchUpManager,
                inboundJournal: inboundJournal ?? FakeInboundJournal(),
                outboundRepository: repository,
                clipboardRepository: repository,
                deviceIdentityStore: FakeIdentityStore(identity: identity),
                appState: resolvedAppState,
                preferences: FakePreferences(),
                cursorStore: cursorStore ?? FakeCursorStore(),
                notificationCenter: NotificationCenter(),
                clock: SyncClock(now: { clockNow }, sleep: { _ in await Task.yield() })
            )
        )
    }

    private func waitUntil(
        _ condition: @escaping @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition was not satisfied", file: file, line: line)
    }

    private func testKeys() -> DerivedKeys {
        DerivedKeys(
            channelId: String(repeating: "a", count: 64),
            encryptionKey: SymmetricKey(size: .bits256),
            hmacKey: SymmetricKey(size: .bits256)
        )
    }
}

@MainActor
private final class FlakyOutboundRepository: OutboundClipboardRepositoryProtocol, ClipboardRepositoryProtocol {
    private var shouldFail = true
    private(set) var attemptedCiphertexts: [String] = []
    private(set) var insertedIdentity: (deviceId: UUID, deviceSecret: String)?

    func allowSuccess() {
        shouldFail = false
    }

    func insertClipboardItem(
        id: UUID,
        channelId: String,
        deviceId: UUID,
        deviceSecret: String,
        kind: String,
        payloadVersion: Int16,
        ciphertext: String?,
        imagePath: String?,
        thumbnailCiphertext: String?,
        mimeType: String?
    ) async throws -> ClipboardInsertResult {
        insertedIdentity = (deviceId, deviceSecret)
        if let ciphertext { attemptedCiphertexts.append(ciphertext) }
        if shouldFail { throw URLError(.networkConnectionLost) }
        return .inserted
    }

    func uploadImage(id: UUID, data: Data) async throws -> String {
        "\(id.uuidString).enc"
    }

    func fetchCloudItems(
        channelId: String,
        limit: Int,
        beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?,
        deviceId: UUID?
    ) async throws -> [ClipboardItemRecord] {
        []
    }

    func downloadImage(path: String) async throws -> Data {
        Data()
    }
}

@MainActor
private final class InboundImageRepository: OutboundClipboardRepositoryProtocol, ClipboardRepositoryProtocol {
    let encryptedImage: Data

    init(encryptedImage: Data) {
        self.encryptedImage = encryptedImage
    }

    func insertClipboardItem(
        id: UUID,
        channelId: String,
        deviceId: UUID,
        deviceSecret: String,
        kind: String,
        payloadVersion: Int16,
        ciphertext: String?,
        imagePath: String?,
        thumbnailCiphertext: String?,
        mimeType: String?
    ) async throws -> ClipboardInsertResult { .inserted }

    func uploadImage(id: UUID, data: Data) async throws -> String { "\(id).enc" }

    func fetchCloudItems(
        channelId: String,
        limit: Int,
        beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?,
        deviceId: UUID?
    ) async throws -> [ClipboardItemRecord] { [] }

    func downloadImage(path: String) async throws -> Data { encryptedImage }
}

@MainActor
private final class LostResponseOutboundRepository: OutboundClipboardRepositoryProtocol, ClipboardRepositoryProtocol {
    private struct InsertRequest: Equatable {
        let id: UUID
        let channelId: String
        let deviceId: UUID
        let deviceSecret: String
        let kind: String
        let payloadVersion: Int16
        let ciphertext: String?
        let imagePath: String?
        let thumbnailCiphertext: String?
        let mimeType: String?
    }

    private var rows: [UUID: InsertRequest] = [:]
    private(set) var attemptCount = 0

    func snapshot() -> (rowCount: Int, attemptCount: Int, committedCiphertext: String?) {
        (rows.count, attemptCount, rows.values.first?.ciphertext)
    }

    func insertClipboardItem(
        id: UUID,
        channelId: String,
        deviceId: UUID,
        deviceSecret: String,
        kind: String,
        payloadVersion: Int16,
        ciphertext: String?,
        imagePath: String?,
        thumbnailCiphertext: String?,
        mimeType: String?
    ) async throws -> ClipboardInsertResult {
        attemptCount += 1
        let request = InsertRequest(
            id: id,
            channelId: channelId,
            deviceId: deviceId,
            deviceSecret: deviceSecret,
            kind: kind,
            payloadVersion: payloadVersion,
            ciphertext: ciphertext,
            imagePath: imagePath,
            thumbnailCiphertext: thumbnailCiphertext,
            mimeType: mimeType
        )

        if let existing = rows[id] {
            guard existing == request else {
                throw ClipboardRepositoryError.storageObjectCollision(id.uuidString)
            }
            return .alreadyPresent
        }

        rows[id] = request
        throw URLError(.networkConnectionLost)
    }

    func uploadImage(id: UUID, data: Data) async throws -> String {
        "\(id.uuidString).enc"
    }

    func fetchCloudItems(
        channelId: String,
        limit: Int,
        beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?,
        deviceId: UUID?
    ) async throws -> [ClipboardItemRecord] {
        []
    }

    func downloadImage(path: String) async throws -> Data {
        Data()
    }
}

@MainActor
private final class InterruptedImageRepository: OutboundClipboardRepositoryProtocol, ClipboardRepositoryProtocol {
    private var objects: [UUID: Data] = [:]
    private var rows: Set<UUID> = []
    private var uploadAttemptCount = 0

    func snapshot() -> (
        objectCount: Int,
        rowCount: Int,
        uploadAttempts: Int,
        committedImage: Data?
    ) {
        (objects.count, rows.count, uploadAttemptCount, objects.values.first)
    }

    func uploadImage(id: UUID, data: Data) async throws -> String {
        uploadAttemptCount += 1
        if let existing = objects[id] {
            guard existing == data else {
                throw ClipboardRepositoryError.storageObjectCollision(id.uuidString)
            }
            return "\(id.uuidString).enc"
        }
        objects[id] = data
        throw URLError(.networkConnectionLost)
    }

    func insertClipboardItem(
        id: UUID,
        channelId: String,
        deviceId: UUID,
        deviceSecret: String,
        kind: String,
        payloadVersion: Int16,
        ciphertext: String?,
        imagePath: String?,
        thumbnailCiphertext: String?,
        mimeType: String?
    ) async throws -> ClipboardInsertResult {
        guard objects[id] != nil, imagePath == "\(id.uuidString).enc" else {
            throw ClipboardRepositoryError.invalidUploadPayload
        }
        return rows.insert(id).inserted ? .inserted : .alreadyPresent
    }

    func fetchCloudItems(
        channelId: String,
        limit: Int,
        beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?,
        deviceId: UUID?
    ) async throws -> [ClipboardItemRecord] { [] }

    func downloadImage(path: String) async throws -> Data { Data() }
}

@MainActor
private final class TerminalFailureRepository: OutboundClipboardRepositoryProtocol, ClipboardRepositoryProtocol {
    private var shouldReject = true
    private var attemptCount = 0
    private var rows: Set<UUID> = []

    func allowSuccess() { shouldReject = false }
    func completedRowCount() -> Int { rows.count }
    func attempts() -> Int { attemptCount }

    func insertClipboardItem(
        id: UUID,
        channelId: String,
        deviceId: UUID,
        deviceSecret: String,
        kind: String,
        payloadVersion: Int16,
        ciphertext: String?,
        imagePath: String?,
        thumbnailCiphertext: String?,
        mimeType: String?
    ) async throws -> ClipboardInsertResult {
        attemptCount += 1
        if shouldReject {
            throw NSError(
                domain: "PostgREST",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "42501 Device credential rejected"]
            )
        }
        return rows.insert(id).inserted ? .inserted : .alreadyPresent
    }

    func uploadImage(id: UUID, data: Data) async throws -> String {
        "\(id.uuidString).enc"
    }

    func fetchCloudItems(
        channelId: String,
        limit: Int,
        beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?,
        deviceId: UUID?
    ) async throws -> [ClipboardItemRecord] { [] }

    func downloadImage(path: String) async throws -> Data { Data() }
}

@MainActor
private final class FakeSharedStore: SharedItemsStoring {
    private(set) var resetCount = 0
    var deviceFilter: UUID?
    private var items: [UUID: SharedClipboardItem] = [:]

    func configure(keys: DerivedKeys) {}
    func resetConnection() { resetCount += 1 }
    func loadInitial(deviceFilter: UUID?) async { self.deviceFilter = deviceFilter }
    func applyRealtime(_ record: ClipboardItemRecord) {}
    func item(id: UUID) -> SharedClipboardItem? { items[id] }
    func setInboundFailure(id: UUID, failure: SharedItemFailure) {}
    func clearInboundFailure(id: UUID) {}

    func ensureFullContent(id: UUID) async throws -> SharedClipboardItem {
        guard let item = items[id] else { throw SharedItemsError.itemMissing }
        return item
    }
}

@MainActor
private final class FakeDeviceDirectory: DeviceDirectoryManaging {
    func configure(keys: DerivedKeys) {}
    func refresh() async throws {}
    func applyRealtime(_ record: ClipboardDeviceRecord) {}
}

@MainActor
private final class FakeClipboardMonitor: ClipboardMonitoring {
    var onClipboardChanged: ((ClipboardContent) -> Void)?
    func startMonitoring(interval: TimeInterval) {}
    func writeToClipboard(_ content: ClipboardContent) {}
    func writeSecretToClipboard(_ text: String) {}
}

@MainActor
private final class FakeRealtimeManager: RealtimeManaging {
    var onItemReceived: ((ClipboardItemRecord) -> Void)?
    var onDeviceProfileChanged: ((ClipboardDeviceRecord) -> Void)?
    var onReconnected: (() -> Void)?
    var onConnectionStateChanged: ((RealtimeConnectionState) -> Void)?
    func subscribe(channelId: String) async throws {}
    func unsubscribe() {}

    func simulateReconnect() {
        onReconnected?()
    }
}

@MainActor
private final class FakeCatchUpManager: CatchUpManaging {
    let pageSize = 50
    func nextPage(channelId: String, after cursor: SyncCursor?) async throws -> [ClipboardItemRecord] { [] }
}

@MainActor
private final class FlakyCatchUpManager: CatchUpManaging {
    let pageSize = 50
    var failures = 0
    private(set) var calls = 0

    func nextPage(channelId: String, after cursor: SyncCursor?) async throws -> [ClipboardItemRecord] {
        calls += 1
        guard failures > 0 else { return [] }
        failures -= 1
        throw URLError(.timedOut)
    }
}

@MainActor
private final class SinglePageCatchUpManager: CatchUpManaging {
    let pageSize = 50
    private let record: ClipboardItemRecord

    init(record: ClipboardItemRecord) {
        self.record = record
    }

    func nextPage(channelId: String, after cursor: SyncCursor?) async throws -> [ClipboardItemRecord] {
        cursor == nil ? [record] : []
    }
}

@MainActor
private final class RecoveringCatchUpManager: CatchUpManaging {
    let pageSize = 50
    var shouldFail = true

    func nextPage(channelId: String, after cursor: SyncCursor?) async throws -> [ClipboardItemRecord] {
        if shouldFail {
            throw NSError(
                domain: "CatchUpTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Synthetic catch-up failure"]
            )
        }
        return []
    }
}

@MainActor
private final class FakeInboundJournal: InboundItemJournaling {
    func enqueue(_ records: [ClipboardItemRecord]) throws {}
    func remove(id: UUID) throws {}
    func entry(id: UUID) -> InboundItemJournal.Entry? { nil }
    func retryCandidates(channelId: String, now: Date) -> [InboundItemJournal.Entry] { [] }
    func retryNow(id: UUID) throws {}
    func acknowledgePermanentFailure(id: UUID, now: Date) throws {}
    func markFailed(id: UUID, error: Error, kind: InboundItemJournal.FailureKind, now: Date) throws {}
    func pending(channelId: String) -> [InboundItemJournal.Entry] { [] }
}

@MainActor
private final class FakeIdentityStore: DeviceIdentityProviding {
    let identity: DeviceIdentity

    init(identity: DeviceIdentity) {
        self.identity = identity
    }

    var deviceId: UUID? { identity.deviceId }
    func requireIdentity() throws -> DeviceIdentity { identity }
}

@MainActor
private final class FakeAppState: AppStateProviding {
    var derivedKeys: DerivedKeys?
    var isDeviceRegistered = true

    init(derivedKeys: DerivedKeys? = nil) {
        self.derivedKeys = derivedKeys
    }
}

private final class FakePreferences: PreferencesProviding {
    var autoSyncEnabled = true
}

private final class FakeCursorStore: SyncCursorStoring {
    private var cursors: [String: SyncCursor] = [:]
    func save(_ cursor: SyncCursor) { cursors[cursor.channelId] = cursor }
    func load(channelId: String) -> SyncCursor? { cursors[channelId] }
}

@MainActor
private final class DeletingOutboundRepository: OutboundClipboardRepositoryProtocol, ClipboardRepositoryProtocol {
    var onInsert: (() -> Void)?
    private(set) var insertCount = 0

    func insertClipboardItem(
        id: UUID, channelId: String, deviceId: UUID, deviceSecret: String, kind: String,
        payloadVersion: Int16, ciphertext: String?, imagePath: String?,
        thumbnailCiphertext: String?, mimeType: String?
    ) async throws -> ClipboardInsertResult {
        insertCount += 1
        onInsert?()
        return .inserted
    }

    func uploadImage(id: UUID, data: Data) async throws -> String { "\(id.uuidString).enc" }

    func fetchCloudItems(
        channelId: String, limit: Int, beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?, deviceId: UUID?
    ) async throws -> [ClipboardItemRecord] { [] }

    var downloadError: Error?
    func downloadImage(path: String) async throws -> Data {
        if let downloadError { throw downloadError }
        return Data()
    }
}
