import CryptoKit
import Security
import SwiftData
import XCTest
@testable import ClipSync

@MainActor
final class DeviceIdentityAndSharedTests: XCTestCase {
    func testIdentityMigratesLegacyUUIDAndKeepsSecret() throws {
        let persistence = MemoryIdentityPersistence()
        let legacyId = UUID()

        let first = try DeviceIdentityStore.loadOrCreate(
            keychain: persistence,
            legacyDeviceId: legacyId.uuidString
        )
        let second = try DeviceIdentityStore.loadOrCreate(
            keychain: persistence,
            legacyDeviceId: UUID().uuidString
        )

        XCTAssertEqual(first.deviceId, legacyId)
        XCTAssertEqual(second, first)
        XCTAssertEqual(first.secret.count, 43)
    }

    func testCorruptIdentityFailsClosedWithoutSavingReplacement() {
        let persistence = FailingIdentityPersistence(error: DeviceIdentityError.corruptOrUnsupported)

        XCTAssertThrowsError(
            try DeviceIdentityStore.loadOrCreate(keychain: persistence, legacyDeviceId: UUID().uuidString)
        )
        XCTAssertEqual(persistence.saveCount, 0)
        XCTAssertEqual(persistence.replaceCount, 0)
    }

    func testInvalidStoredSecretFailsClosed() {
        let persistence = MemoryIdentityPersistence()
        persistence.identity = DeviceIdentity(deviceId: UUID(), secret: "invalid")

        XCTAssertThrowsError(
            try DeviceIdentityStore.loadOrCreate(keychain: persistence, legacyDeviceId: nil)
        )
        XCTAssertEqual(persistence.saveCount, 0)
    }

    func testExplicitReplacementChangesUUIDAndSecret() throws {
        let first = try DeviceIdentityStore.makeReplacementIdentity()
        let second = try DeviceIdentityStore.makeReplacementIdentity()

        XCTAssertNotEqual(first.deviceId, second.deviceId)
        XCTAssertNotEqual(first.secret, second.secret)
        XCTAssertEqual(first.secret.count, 43)
        XCTAssertEqual(second.secret.count, 43)
    }

    func testUnsupportedIdentityEnvelopeFailsWithoutChangingIdentity() throws {
        let identity = try DeviceIdentityStore.makeReplacementIdentity()
        let envelope = DeviceIdentityEnvelope(version: 99, identity: identity)

        XCTAssertThrowsError(try DeviceIdentityStore.identity(from: envelope)) { error in
            XCTAssertEqual(error as? DeviceIdentityError, .unsupportedVersion(99))
        }
        XCTAssertEqual(envelope.identity, identity)
    }

    func testIdentityRecoveryDistinguishesCorruptionFromUnavailableKeychain() {
        XCTAssertEqual(
            DeviceIdentityStore.recoveryAction(for: DeviceIdentityError.corruptOrUnsupported),
            .replaceCorruptIdentity
        )
        XCTAssertEqual(
            DeviceIdentityStore.recoveryAction(for: KeychainError.invalidData),
            .replaceCorruptIdentity
        )
        XCTAssertEqual(
            DeviceIdentityStore.recoveryAction(for: KeychainError.unhandledError(status: errSecAuthFailed)),
            .retryKeychainAccess
        )
    }

    func testFailedIdentityReplacementNeverActivatesEphemeralCredentials() {
        let replacement = DeviceIdentity(
            deviceId: UUID(),
            secret: String(repeating: "R", count: 43)
        )
        let persistence = RecoveryIdentityPersistence(
            loadError: DeviceIdentityError.corruptOrUnsupported,
            replacementError: KeychainError.unhandledError(status: errSecAuthFailed)
        )
        let store = DeviceIdentityStore(
            persistence: persistence,
            replacementFactory: { replacement }
        )

        XCTAssertEqual(store.recoveryAction, .replaceCorruptIdentity)
        XCTAssertThrowsError(try store.createNewIdentityAfterFailure())
        XCTAssertNil(store.identity)
        XCTAssertEqual(store.recoveryAction, .replaceCorruptIdentity)
        XCTAssertEqual(persistence.replaceAttempts, 1)
        XCTAssertNil(persistence.persistedIdentity)
    }

    func testSuccessfulIdentityReplacementActivatesExactlyPersistedCredentials() throws {
        let replacement = DeviceIdentity(
            deviceId: UUID(),
            secret: String(repeating: "S", count: 43)
        )
        let persistence = RecoveryIdentityPersistence(
            loadError: DeviceIdentityError.corruptOrUnsupported
        )
        let store = DeviceIdentityStore(
            persistence: persistence,
            replacementFactory: { replacement }
        )

        try store.createNewIdentityAfterFailure()

        XCTAssertEqual(store.identity, replacement)
        XCTAssertEqual(try store.requireIdentity(), replacement)
        XCTAssertEqual(persistence.persistedIdentity, replacement)
        XCTAssertNil(store.recoveryAction)
        XCTAssertNil(store.errorMessage)
    }

    func testInvalidReplacementIsRejectedBeforePersistence() {
        let persistence = RecoveryIdentityPersistence(
            loadError: DeviceIdentityError.corruptOrUnsupported
        )
        let store = DeviceIdentityStore(
            persistence: persistence,
            replacementFactory: {
                DeviceIdentity(deviceId: UUID(), secret: "not-valid")
            }
        )

        XCTAssertThrowsError(try store.createNewIdentityAfterFailure())
        XCTAssertNil(store.identity)
        XCTAssertEqual(persistence.replaceAttempts, 0)
    }

    func testEncryptedProfileRoundTrip() throws {
        let keys = testKeys()
        let profile = DeviceProfile(
            ownerName: "Studio Mac",
            platform: "macOS",
            appVersion: "2.0",
            protocolVersion: 1
        )

        let ciphertext = try profile.encrypted(using: keys)

        XCTAssertFalse(ciphertext.contains("Studio Mac"))
        XCTAssertEqual(try DeviceProfile.decrypt(ciphertext, using: keys), profile)
    }

    func testDeviceNamePrecedence() {
        let currentId = UUID()
        let remoteId = UUID()
        let profile = DeviceProfile(
            ownerName: "Published Mac",
            platform: "macOS",
            appVersion: "1.0",
            protocolVersion: 1
        )

        XCTAssertEqual(
            DeviceDirectoryStore.resolveDisplayName(
                deviceId: currentId,
                currentDeviceId: currentId,
                alias: "Ignored Alias",
                profile: profile
            ),
            "This Mac"
        )
        XCTAssertEqual(
            DeviceDirectoryStore.resolveDisplayName(
                deviceId: remoteId,
                currentDeviceId: currentId,
                alias: "Work Laptop",
                profile: profile
            ),
            "Work Laptop"
        )
        XCTAssertEqual(
            DeviceDirectoryStore.resolveDisplayName(
                deviceId: remoteId,
                currentDeviceId: currentId,
                alias: nil,
                profile: profile
            ),
            "Published Mac"
        )
    }

    func testPaginationBoundaryUsesTimestampAndUUID() {
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let lower = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let cursorId = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let higher = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let cursor = SyncCursor(
            channelId: String(repeating: "a", count: 64),
            createdAt: timestamp,
            id: cursorId
        )

        XCTAssertTrue(CatchUpManager.isNewer(timestamp: timestamp, id: higher, than: cursor))
        XCTAssertFalse(CatchUpManager.isNewer(timestamp: timestamp, id: lower, than: cursor))
        XCTAssertTrue(CatchUpManager.isNewer(timestamp: timestamp.addingTimeInterval(1), id: lower, than: cursor))
    }

    func testSharedStoreDeduplicatesByUUID() {
        let store = SharedItemsStore()
        let id = UUID()
        let first = sharedItem(id: id, preview: "First", rawData: nil)
        let replacement = sharedItem(id: id, preview: "Updated", rawData: Data("value".utf8))

        store.mergeForTesting(first)
        store.mergeForTesting(replacement)

        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items.first?.preview, "Updated")
        XCTAssertEqual(store.items.first?.rawData, Data("value".utf8))
    }

    func testSharedRefreshPreservesInboundFailureState() {
        let store = SharedItemsStore()
        let id = UUID()
        let first = sharedItem(id: id, preview: "Encrypted image", rawData: nil)
        store.mergeForTesting(first)
        store.setInboundFailure(
            id: id,
            failure: .retryable(message: "Storage unavailable", nextRetryAt: nil)
        )

        store.mergeForTesting(sharedItem(id: id, preview: "Image", rawData: nil))

        XCTAssertEqual(
            store.item(id: id)?.failure,
            .retryable(message: "Storage unavailable", nextRetryAt: nil)
        )
    }

    func testURLPreviewsDoNotFetchPrivateHosts() {
        XCTAssertFalse(URLPreviewStore.isPublicPreviewHost("localhost"))
        XCTAssertFalse(URLPreviewStore.isPublicPreviewHost("printer.local"))
        XCTAssertFalse(URLPreviewStore.isPublicPreviewHost("127.0.0.1"))
        XCTAssertFalse(URLPreviewStore.isPublicPreviewHost("10.0.0.8"))
        XCTAssertFalse(URLPreviewStore.isPublicPreviewHost("192.168.1.2"))
        XCTAssertFalse(URLPreviewStore.isPublicPreviewHost("fd00::1"))
        XCTAssertTrue(URLPreviewStore.isPublicPreviewHost("example.com"))
        XCTAssertTrue(URLPreviewStore.isPublicPreviewHost("fc-example.com"))
        XCTAssertTrue(URLPreviewStore.isPublicPreviewHost("fd-news.example"))
    }

    func testURLPreviewPolicyStripsOrdinaryQueriesAndRejectsSensitiveNavigation() throws {
        let ordinary = try XCTUnwrap(URL(string: "https://Example.com/article?q=private#section"))
        XCTAssertEqual(
            URLPreviewStore.previewRequestURL(for: ordinary)?.absoluteString,
            "https://example.com/article"
        )
        XCTAssertNil(
            URLPreviewStore.previewRequestURL(
                for: try XCTUnwrap(URL(string: "https://example.com/reset?token=secret"))
            )
        )
        XCTAssertNil(
            URLPreviewStore.previewRequestURL(
                for: try XCTUnwrap(URL(string: "http://example.com/article"))
            )
        )
        XCTAssertNil(
            URLPreviewStore.previewRequestURL(
                for: try XCTUnwrap(URL(string: "https://127.0.0.1/article"))
            )
        )
    }

    func testURLPreviewCacheIsBoundedAndDisabledModeDoesNotCache() async throws {
        let store = URLPreviewStore(isEnabled: false, maxCacheEntries: 2)
        let url = try XCTUnwrap(URL(string: "https://example.com/private?q=value"))
        _ = await store.metadata(for: url)
        XCTAssertEqual(store.cacheCountForTesting, 0)

        let now = Date()
        for index in 0..<3 {
            store.insertForTesting(
                URLPreviewMetadata(title: "\(index)", host: "example.com", icon: nil),
                key: "\(index)",
                now: now.addingTimeInterval(Double(index))
            )
        }
        XCTAssertEqual(store.cacheCountForTesting, 2)
    }

    func testURLPreviewPinsValidatedAddressAndRejectsPrivateRedirect() async throws {
        let resolver = StubURLPreviewResolver(addresses: [
            "example.com": ["93.184.216.34"],
            "redirect.example": ["10.0.0.8"]
        ])
        let transport = StubURLPreviewTransport(responses: [
            URLPreviewHTTPResponse(
                statusCode: 302,
                headers: ["location": "https://redirect.example/private"],
                body: Data()
            )
        ])
        let store = URLPreviewStore(
            isEnabled: true,
            resolver: resolver,
            transport: transport
        )

        let metadata = await store.metadata(for: URL(string: "https://example.com/page")!)

        XCTAssertEqual(metadata.title, "example.com")
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.pinnedAddress, "93.184.216.34")
        XCTAssertEqual(requests.first?.url.host, "example.com")
    }

    func testURLPreviewRejectsMixedDNSAnswersBeforeTransport() async {
        let resolver = StubURLPreviewResolver(addresses: [
            "example.com": ["93.184.216.34", "192.168.1.4"]
        ])
        let transport = StubURLPreviewTransport(responses: [])
        let store = URLPreviewStore(
            isEnabled: true,
            resolver: resolver,
            transport: transport
        )

        let metadata = await store.metadata(for: URL(string: "https://example.com/")!)

        XCTAssertEqual(metadata.title, "example.com")
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testPinnedURLPreviewResponseParserEnforcesBodyLimitAndChunking() throws {
        let chunked = Data(
            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nHello\r\n6\r\n World\r\n0\r\n\r\n".utf8
        )
        let response = try PinnedURLPreviewTransport.parse(chunked)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(data: response.body, encoding: .utf8), "Hello World")

        let oversized = Data(
            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 4\r\n\r\nbody".utf8
        )
        XCTAssertThrowsError(try PinnedURLPreviewTransport.parse(oversized, bodyLimit: 3))
    }

    func testURLPreviewRendersBoundedHTMLTitleThroughPinnedTransport() async {
        let resolver = StubURLPreviewResolver(addresses: [
            "example.com": ["93.184.216.34"]
        ])
        let transport = StubURLPreviewTransport(responses: [
            URLPreviewHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/html; charset=utf-8"],
                body: Data("<html><title>Safe &amp; Bounded</title></html>".utf8)
            )
        ])
        let store = URLPreviewStore(isEnabled: true, resolver: resolver, transport: transport)

        let metadata = await store.metadata(for: URL(string: "https://example.com/")!)

        XCTAssertEqual(metadata.title, "Safe & Bounded")
    }

    func testURLPreviewCancellationReachesTransport() async {
        let resolver = StubURLPreviewResolver(addresses: [
            "example.com": ["93.184.216.34"]
        ])
        let transport = CancellableURLPreviewTransport()
        let store = URLPreviewStore(isEnabled: true, resolver: resolver, transport: transport)
        let url = URL(string: "https://example.com/slow")!

        let request = Task { await store.metadata(for: url) }
        await transport.waitUntilStarted()
        store.cancel(for: url)
        _ = await request.value

        let wasCancelled = await transport.wasCancelled
        XCTAssertTrue(wasCancelled)
    }

    func testRealtimeFailurePolicySeparatesNetworkFromActionRequiredErrors() {
        XCTAssertFalse(RealtimeConnectionPolicy.isActionRequired(URLError(.notConnectedToInternet)))
        XCTAssertTrue(
            RealtimeConnectionPolicy.isActionRequired(
                NSError(
                    domain: "Postgres",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "permission denied for relation"]
                )
            )
        )
    }

    func testConnectionPresentationKeepsRealtimeAndItemFailuresSeparate() {
        XCTAssertEqual(
            ConnectionPresentation.resolve(
                configuration: .configured,
                realtime: .reconnecting(attempt: 2),
                sync: .error("One upload failed")
            ),
            .reconnecting(attempt: 2)
        )
        XCTAssertEqual(
            ConnectionPresentation.resolve(
                configuration: .configured,
                realtime: .live,
                sync: .error("One upload failed")
            ),
            .degraded("One upload failed")
        )
        XCTAssertEqual(
            ConnectionPresentation.resolve(
                configuration: .configured,
                realtime: .actionRequired("Invalid API key"),
                sync: .idle
            ),
            .actionRequired("Invalid API key")
        )
    }

    func testRealtimeLifecycleReconnectsAndRecoversDeterministically() {
        var machine = RealtimeLifecycleMachine()

        XCTAssertEqual(machine.start(), .connecting)
        XCTAssertEqual(machine.connected(), .live)
        XCTAssertEqual(
            machine.beginReconnect(),
            RealtimeReconnectPlan(attempt: 1, delay: 1)
        )
        XCTAssertEqual(machine.state, .reconnecting(attempt: 1))
        XCTAssertEqual(
            machine.beginReconnect(),
            RealtimeReconnectPlan(attempt: 2, delay: 2)
        )
        XCTAssertEqual(machine.connected(), .live)
        XCTAssertEqual(machine.reconnectAttempt, 0)
    }

    func testRealtimeChannelOpenGateRejectsNestedReconnects() {
        var gate = RealtimeChannelOpenGate()

        XCTAssertTrue(gate.begin())
        XCTAssertTrue(gate.isOpening)
        XCTAssertFalse(gate.begin())

        gate.end()
        XCTAssertFalse(gate.isOpening)
        XCTAssertTrue(gate.begin())
    }

    func testRealtimeLifecycleActionRequiredStopsRetriesUntilExplicitStart() {
        var machine = RealtimeLifecycleMachine()
        _ = machine.start()
        XCTAssertEqual(
            machine.requireAction("Permission denied"),
            .actionRequired("Permission denied")
        )
        XCTAssertFalse(machine.wantsConnection)
        XCTAssertNil(machine.beginReconnect())

        XCTAssertEqual(machine.start(), .connecting)
        XCTAssertTrue(machine.wantsConnection)
        XCTAssertEqual(machine.stop(), .idle)
        XCTAssertNil(machine.beginReconnect())
    }

    func testTextAndImageSharedBookmarksPersist() async throws {
        let schema = Schema([LocalClipboardItem.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let engine = SyncEngine()
        engine.modelContext = context
        engine.onLocalItemCopied = { item, _ in
            context.insert(item)
            try? context.save()
            return item.id
        }

        let store = SharedItemsStore.shared
        store.resetConnection()
        store.configure(keys: testKeys())
        let text = sharedItem(id: UUID(), kind: .text, preview: "Hello", rawData: Data("Hello".utf8))
        let image = sharedItem(
            id: UUID(),
            kind: .image,
            preview: "Image",
            rawData: Data([0x89, 0x50, 0x4E, 0x47])
        )
        store.mergeForTesting(text)
        store.mergeForTesting(image)

        await engine.bookmarkSharedItem(id: text.id)
        await engine.bookmarkSharedItem(id: image.id)

        let saved = try context.fetch(FetchDescriptor<LocalClipboardItem>())
        XCTAssertEqual(Set(saved.map(\.id)), Set([text.id, image.id]))
        XCTAssertTrue(saved.allSatisfy(\.isBookmarked))
        XCTAssertEqual(saved.first(where: { $0.id == text.id })?.rawData, text.rawData)
        XCTAssertEqual(saved.first(where: { $0.id == image.id })?.rawData, image.rawData)
    }

    func testCloudItemsWithMatchingContentRetainTheirCloudUUIDs() throws {
        let schema = Schema([LocalClipboardItem.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let hash = "matching-content"
        let localId = UUID()
        let cloudId = UUID()
        let local = LocalClipboardItem(
            id: localId,
            kind: .text,
            preview: "Same text",
            sourceDevice: "This device",
            isFromThisDevice: true,
            contentHash: hash,
            rawData: Data("Same text".utf8)
        )
        context.insert(local)
        try context.save()

        let cloud = LocalClipboardItem(
            id: cloudId,
            kind: .text,
            preview: "Same text",
            sourceDevice: UUID().uuidString,
            isFromThisDevice: false,
            syncState: .synced,
            contentHash: hash,
            rawData: Data("Same text".utf8)
        )

        XCTAssertEqual(
            ClipboardHistoryStore.persist(cloud, origin: .cloud, context: context),
            cloudId
        )
        XCTAssertEqual(
            ClipboardHistoryStore.persist(cloud, origin: .cloud, context: context),
            cloudId
        )

        let saved = try context.fetch(FetchDescriptor<LocalClipboardItem>())
        XCTAssertEqual(Set(saved.map(\.id)), Set([localId, cloudId]))
    }

    func testLocalCaptureStillDeduplicatesMatchingContent() throws {
        let schema = Schema([LocalClipboardItem.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let originalId = UUID()
        let hash = "local-match"
        context.insert(LocalClipboardItem(
            id: originalId,
            kind: .text,
            preview: "Original",
            sourceDevice: "This device",
            isFromThisDevice: true,
            contentHash: hash,
            rawData: Data("Same".utf8)
        ))
        try context.save()

        let duplicate = LocalClipboardItem(
            id: UUID(),
            kind: .text,
            preview: "Updated",
            sourceDevice: "This device",
            isFromThisDevice: true,
            contentHash: hash,
            rawData: Data("Same".utf8)
        )
        XCTAssertEqual(
            ClipboardHistoryStore.persist(duplicate, origin: .localCapture, context: context),
            originalId
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LocalClipboardItem>()), 1)
    }

    private func testKeys() -> DerivedKeys {
        DerivedKeys(
            channelId: String(repeating: "a", count: 64),
            encryptionKey: SymmetricKey(size: .bits256),
            hmacKey: SymmetricKey(size: .bits256)
        )
    }

    private func sharedItem(
        id: UUID,
        kind: ClipboardItemKind = .text,
        preview: String,
        rawData: Data?
    ) -> SharedClipboardItem {
        SharedClipboardItem(
            id: id,
            kind: kind,
            deviceId: UUID(),
            timestamp: Date(),
            payloadVersion: 1,
            imagePath: kind == .image ? "\(id).enc" : nil,
            mimeType: kind == .image ? "image/png" : nil,
            preview: preview,
            rawData: rawData,
            thumbnailData: nil
        )
    }
}

private final class MemoryIdentityPersistence: DeviceIdentityPersistence {
    var identity: DeviceIdentity?
    private(set) var saveCount = 0

    func saveDeviceIdentity(_ identity: DeviceIdentity) throws {
        saveCount += 1
        self.identity = identity
    }

    func loadDeviceIdentity() throws -> DeviceIdentity? {
        identity
    }

    func replaceDeviceIdentityAfterCorruption(_ identity: DeviceIdentity) throws {
        self.identity = identity
    }
}

private final class FailingIdentityPersistence: DeviceIdentityPersistence {
    let error: Error
    private(set) var saveCount = 0
    private(set) var replaceCount = 0

    init(error: Error) {
        self.error = error
    }

    func loadDeviceIdentity() throws -> DeviceIdentity? { throw error }
    func saveDeviceIdentity(_ identity: DeviceIdentity) throws { saveCount += 1 }
    func replaceDeviceIdentityAfterCorruption(_ identity: DeviceIdentity) throws {
        replaceCount += 1
    }
}

private final class RecoveryIdentityPersistence: DeviceIdentityPersistence {
    private let loadError: Error
    private let replacementError: Error?
    private(set) var replaceAttempts = 0
    private(set) var persistedIdentity: DeviceIdentity?

    init(loadError: Error, replacementError: Error? = nil) {
        self.loadError = loadError
        self.replacementError = replacementError
    }

    func loadDeviceIdentity() throws -> DeviceIdentity? {
        if let persistedIdentity { return persistedIdentity }
        throw loadError
    }

    func saveDeviceIdentity(_ identity: DeviceIdentity) throws {
        persistedIdentity = identity
    }

    func replaceDeviceIdentityAfterCorruption(_ identity: DeviceIdentity) throws {
        replaceAttempts += 1
        if let replacementError { throw replacementError }
        persistedIdentity = identity
    }
}

private struct StubURLPreviewResolver: URLPreviewResolving {
    let addresses: [String: [String]]

    func addresses(for host: String) async throws -> [String] {
        addresses[host] ?? []
    }
}

private actor StubURLPreviewTransport: URLPreviewTransporting {
    struct Request: Sendable {
        let url: URL
        let pinnedAddress: String
    }

    private var responses: [URLPreviewHTTPResponse]
    private(set) var requests: [Request] = []

    init(responses: [URLPreviewHTTPResponse]) {
        self.responses = responses
    }

    func fetch(_ url: URL, pinnedAddress: String) async throws -> URLPreviewHTTPResponse {
        requests.append(Request(url: url, pinnedAddress: pinnedAddress))
        guard !responses.isEmpty else { throw URLPreviewError.invalidResponse }
        return responses.removeFirst()
    }
}

private actor CancellableURLPreviewTransport: URLPreviewTransporting {
    private(set) var wasCancelled = false
    private var started = false

    func fetch(_ url: URL, pinnedAddress: String) async throws -> URLPreviewHTTPResponse {
        started = true
        do {
            try await Task.sleep(for: .seconds(60))
            throw URLPreviewError.invalidResponse
        } catch is CancellationError {
            wasCancelled = true
            throw CancellationError()
        }
    }

    func waitUntilStarted() async {
        while !started { await Task.yield() }
    }
}
