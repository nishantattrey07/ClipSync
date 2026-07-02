import SwiftData
import XCTest
@testable import ClipSync

@MainActor
final class PersistenceStoreManagerTests: XCTestCase {
    private let fileManager = FileManager.default

    func testSchemaHasAnExplicitVersionAndMigrationPlan() {
        XCTAssertEqual(ClipSyncSchema.current.version, Schema.Version(2, 0, 0))
        if #available(macOS 15, *) {
            XCTAssertEqual(Schema.entityName(for: LocalClipboardItem.self), "LocalClipboardItem")
        }
        XCTAssertEqual(ClipSyncMigrationPlan.schemas.count, 2)
        XCTAssertEqual(ClipSyncMigrationPlan.stages.count, 1)
    }

    func testFreshStoreUsesClipSyncOwnedDirectoryWithoutCreatingSnapshot() throws {
        let fixture = try makeFixture()
        let manager = PersistenceStoreManager(locations: fixture.locations)

        let opened = try manager.openStore()

        XCTAssertEqual(opened.container.configurations.first?.url, fixture.locations.storeURL)
        XCTAssertTrue(fileManager.fileExists(atPath: fixture.locations.storeURL.path))
        XCTAssertTrue(fileManager.fileExists(atPath: fixture.locations.stateURL.path))
        XCTAssertNil(opened.migrationSnapshotURL)
        XCTAssertFalse(opened.relocatedLegacyStore)
    }

    func testLegacyStoreRelocationPreservesPayloadAndCreatesSingleSnapshot() throws {
        let fixture = try makeFixture()
        let itemId = UUID()
        let payload = Data(repeating: 0xA5, count: 1_500_000)
        let rtf = Data("{\\rtf1 migration}".utf8)
        let thumbnail = Data(repeating: 0x5A, count: 2_048)
        let syncedAt = Date(timeIntervalSince1970: 1_800_000_100)
        try createLegacyStore(
            at: fixture.locations.legacyStoreURL,
            item: ClipSyncSchemaV1.LocalClipboardItem(
                id: itemId,
                kind: "image",
                preview: "Migration fixture",
                sourceDevice: UUID().uuidString,
                timestamp: Date(timeIntervalSince1970: 1_800_000_000),
                isFromThisDevice: true,
                syncState: "synced",
                syncError: "preserved diagnostic",
                syncedAt: syncedAt,
                contentHash: "preserved-hash",
                isBookmarked: true,
                rawData: payload,
                rtfData: rtf,
                thumbnailData: thumbnail,
                mimeType: "image/png"
            )
        )
        let manager = PersistenceStoreManager(locations: fixture.locations)

        let opened = try manager.openStore()
        let items = try opened.container.mainContext.fetch(FetchDescriptor<LocalClipboardItem>())

        XCTAssertTrue(opened.relocatedLegacyStore)
        XCTAssertEqual(opened.migrationSnapshotURL, fixture.locations.migrationSnapshotDirectory)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.id, itemId)
        XCTAssertEqual(items.first?.rawData, payload)
        XCTAssertEqual(items.first?.rtfData, rtf)
        XCTAssertEqual(items.first?.thumbnailData, thumbnail)
        XCTAssertTrue(items.first?.isBookmarked == true)
        XCTAssertEqual(items.first?.outboundState, .synced)
        XCTAssertEqual(items.first?.syncError, "preserved diagnostic")
        XCTAssertEqual(items.first?.syncedAt, syncedAt)
        XCTAssertEqual(items.first?.contentHash, "preserved-hash")
        XCTAssertEqual(items.first?.syncAttemptCount, 0)
        XCTAssertNil(items.first?.syncNextRetryAt)
        XCTAssertNil(items.first?.pendingCiphertext)
        XCTAssertTrue(
            fileManager.fileExists(
                atPath: fixture.locations.migrationSnapshotDirectory
                    .appendingPathComponent("manifest.json").path
            )
        )
        XCTAssertFalse(fileManager.fileExists(atPath: fixture.locations.legacyStoreURL.path))

        let manifestBefore = try Data(
            contentsOf: fixture.locations.migrationSnapshotDirectory
                .appendingPathComponent("manifest.json")
        )
        let secondOpen = try manager.openStore()
        let manifestAfter = try Data(
            contentsOf: fixture.locations.migrationSnapshotDirectory
                .appendingPathComponent("manifest.json")
        )

        XCTAssertNil(secondOpen.migrationSnapshotURL)
        XCTAssertEqual(manifestAfter, manifestBefore)
    }

    func testSchemaVersionTransitionCreatesAndReusesOneSnapshot() throws {
        let fixture = try makeFixture()
        let manager = PersistenceStoreManager(locations: fixture.locations)
        _ = try manager.openStore()
        try writeState(version: "0.9.0", to: fixture.locations.stateURL)

        let migrationSnapshotURL = try autoreleasepool {
            try manager.openStore().migrationSnapshotURL
        }
        let manifestURL = fixture.locations.migrationSnapshotDirectory
            .appendingPathComponent("manifest.json")
        let manifestBefore = try Data(contentsOf: manifestURL)

        XCTAssertEqual(
            migrationSnapshotURL,
            fixture.locations.migrationSnapshotDirectory
        )

        // Simulate retrying a migration that did not get to commit its version marker.
        try writeState(version: "0.9.0", to: fixture.locations.stateURL)
        let retryOpen = try manager.openStore()
        let manifestAfter = try Data(contentsOf: manifestURL)

        XCTAssertEqual(retryOpen.migrationSnapshotURL, fixture.locations.migrationSnapshotDirectory)
        XCTAssertEqual(manifestAfter, manifestBefore)
    }

    func testDamagedMigrationSnapshotIsRebuiltBeforeReuse() throws {
        let fixture = try makeFixture()
        let manager = PersistenceStoreManager(locations: fixture.locations)
        _ = try manager.openStore()
        try writeState(version: "0.9.0", to: fixture.locations.stateURL)
        _ = try manager.openStore()

        let snapshotStoreURL = fixture.locations.migrationSnapshotDirectory
            .appendingPathComponent("Store/ClipSync.store")
        let manifestURL = fixture.locations.migrationSnapshotDirectory
            .appendingPathComponent("manifest.json")
        let damagedBytes = Data("damaged snapshot".utf8)
        try damagedBytes.write(to: snapshotStoreURL, options: .atomic)

        try writeState(version: "0.9.0", to: fixture.locations.stateURL)
        let reopened = try manager.openStore()
        let rebuiltManifest = try Data(contentsOf: manifestURL)

        XCTAssertEqual(reopened.migrationSnapshotURL, fixture.locations.migrationSnapshotDirectory)
        XCTAssertNotEqual(try Data(contentsOf: snapshotStoreURL), damagedBytes)
        XCTAssertTrue(String(decoding: rebuiltManifest, as: UTF8.self).contains("sha256"))
    }

    func testInsufficientCapacityPreservesSourceBeforeSnapshotCopy() throws {
        let fixture = try makeFixture()
        let normalManager = PersistenceStoreManager(locations: fixture.locations)
        _ = try normalManager.openStore()
        try writeState(version: "0.9.0", to: fixture.locations.stateURL)
        let originalStore = try Data(contentsOf: fixture.locations.storeURL)
        let constrainedManager = PersistenceStoreManager(
            locations: fixture.locations,
            availableCapacity: { _ in 0 }
        )

        XCTAssertThrowsError(try constrainedManager.openStore()) { error in
            guard case PersistenceStoreManager.StoreError.insufficientDiskSpace = error else {
                return XCTFail("Expected insufficient disk space, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: fixture.locations.storeURL), originalStore)
        XCTAssertFalse(
            fileManager.fileExists(atPath: fixture.locations.migrationSnapshotDirectory.path)
        )
    }

    func testPreparedOutboundPayloadSurvivesStoreReopen() throws {
        let fixture = try makeFixture()
        let manager = PersistenceStoreManager(locations: fixture.locations)
        let textItemId = UUID()
        let imageItemId = UUID()
        let encryptedImage = Data("stable-encrypted-image".utf8)
        do {
            let opened = try manager.openStore()
            let textItem = LocalClipboardItem(
                id: textItemId,
                kind: .text,
                preview: "Pending",
                sourceDevice: UUID().uuidString,
                isFromThisDevice: true,
                syncState: .retryWaiting,
                syncError: "Offline",
                syncAttemptCount: 3,
                syncNextRetryAt: Date(timeIntervalSince1970: 2_000_000_000),
                pendingChannelId: String(repeating: "a", count: 64),
                pendingCiphertext: "stable-encrypted-request",
                rawData: Data("payload".utf8)
            )
            let imageItem = LocalClipboardItem(
                id: imageItemId,
                kind: .image,
                preview: "Pending image",
                sourceDevice: UUID().uuidString,
                isFromThisDevice: true,
                syncState: .pending,
                pendingChannelId: String(repeating: "a", count: 64),
                pendingEncryptedImage: encryptedImage,
                pendingThumbnailCiphertext: "stable-encrypted-thumbnail",
                rawData: Data("image".utf8)
            )
            opened.container.mainContext.insert(textItem)
            opened.container.mainContext.insert(imageItem)
            try opened.container.mainContext.save()
        }

        let reopened = try manager.openStore()
        let items = try reopened.container.mainContext.fetch(FetchDescriptor<LocalClipboardItem>())
        let textItem = try XCTUnwrap(items.first { $0.id == textItemId })
        let imageItem = try XCTUnwrap(items.first { $0.id == imageItemId })
        XCTAssertEqual(textItem.syncAttemptCount, 3)
        XCTAssertEqual(textItem.pendingCiphertext, "stable-encrypted-request")
        XCTAssertEqual(textItem.pendingChannelId, String(repeating: "a", count: 64))
        XCTAssertEqual(imageItem.pendingEncryptedImage, encryptedImage)
        XCTAssertEqual(imageItem.pendingThumbnailCiphertext, "stable-encrypted-thumbnail")
        XCTAssertEqual(imageItem.pendingChannelId, String(repeating: "a", count: 64))
    }

    func testOpenFailurePreservesLegacyStoreAndSafetySnapshot() throws {
        let fixture = try makeFixture()
        let originalBytes = Data("not a sqlite store".utf8)
        try fileManager.createDirectory(
            at: fixture.locations.legacyStoreURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try originalBytes.write(to: fixture.locations.legacyStoreURL)
        let manager = PersistenceStoreManager(locations: fixture.locations)

        XCTAssertThrowsError(try manager.openStore())
        XCTAssertEqual(try Data(contentsOf: fixture.locations.legacyStoreURL), originalBytes)
        XCTAssertTrue(
            fileManager.fileExists(
                atPath: fixture.locations.migrationSnapshotDirectory
                    .appendingPathComponent("Store/default.store").path
            )
        )
    }

    func testClearAndRetentionPreserveBookmarks() throws {
        let schema = ClipSyncSchema.current
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(
                "BookmarkRetentionTest",
                schema: schema,
                isStoredInMemoryOnly: true,
                cloudKitDatabase: .none
            )
        )
        let context = container.mainContext
        let oldTimestamp = Date(timeIntervalSince1970: 1)
        let bookmark = LocalClipboardItem(
            kind: .text,
            preview: "Keep",
            sourceDevice: UUID().uuidString,
            timestamp: oldTimestamp,
            isFromThisDevice: true,
            isBookmarked: true,
            rawData: Data("Keep".utf8)
        )
        let ordinary = LocalClipboardItem(
            kind: .text,
            preview: "Remove",
            sourceDevice: UUID().uuidString,
            timestamp: oldTimestamp,
            isFromThisDevice: true,
            isBookmarked: false,
            rawData: Data("Remove".utf8)
        )
        context.insert(bookmark)
        context.insert(ordinary)
        try context.save()

        let previousTextRetention = Preferences.shared.textRetentionPeriod
        defer { Preferences.shared.textRetentionPeriod = previousTextRetention }
        Preferences.shared.textRetentionPeriod = 1
        ClipboardHistoryStore.performRetentionCleanup(context: context)
        ClipboardHistoryStore.clearAllNonBookmarked(context: context)

        let remaining = try context.fetch(FetchDescriptor<LocalClipboardItem>())
        XCTAssertEqual(remaining.map(\.id), [bookmark.id])
        XCTAssertTrue(remaining[0].isBookmarked)
    }

    private func makeFixture() throws -> Fixture {
        let base = fileManager.temporaryDirectory.appendingPathComponent(
            "ClipSyncPersistenceTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { [fileManager] in
            try? fileManager.removeItem(at: base)
        }
        return Fixture(
            locations: .locations(
                rootDirectory: base.appendingPathComponent("ApplicationSupport/ClipSync"),
                legacyStoreURL: base.appendingPathComponent("ApplicationSupport/default.store")
            )
        )
    }

    private func createLegacyStore(
        at storeURL: URL,
        item: ClipSyncSchemaV1.LocalClipboardItem
    ) throws {
        try fileManager.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let schema = Schema(versionedSchema: ClipSyncSchemaV1.self)
        let configuration = ModelConfiguration(
            "LegacyClipSync",
            schema: schema,
            url: storeURL,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        container.mainContext.insert(item)
        try container.mainContext.save()
    }

    private func writeState(version: String, to url: URL) throws {
        let data = try JSONEncoder().encode(
            PersistenceStoreManager.StoreState(schemaVersion: version)
        )
        try data.write(to: url, options: .atomic)
    }

    private struct Fixture {
        let locations: PersistenceStoreManager.Locations
    }
}
