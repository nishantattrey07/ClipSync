import CryptoKit
import Foundation
import XCTest
@testable import ClipSync

@MainActor
final class SharedItemsStoreRaceTests: XCTestCase {
    func testStaleFilterResponseCannotReplaceNewerGeneration() async {
        let deviceA = UUID()
        let deviceB = UUID()
        let repository = DelayedClipboardRepository(
            responses: [
                deviceA: (.milliseconds(120), [record(deviceId: deviceA, preview: "A")]),
                deviceB: (.milliseconds(5), [record(deviceId: deviceB, preview: "B")])
            ]
        )
        let store = SharedItemsStore(repository: repository)
        store.configure(keys: testKeys())

        let first = Task { await store.loadInitial(deviceFilter: deviceA) }
        try? await Task.sleep(for: .milliseconds(10))
        let second = Task { await store.loadInitial(deviceFilter: deviceB) }
        await second.value
        await first.value

        XCTAssertEqual(store.deviceFilter, deviceB)
        XCTAssertEqual(store.items.map(\.deviceId), [deviceB])
        XCTAssertFalse(store.isLoading)
    }

    func testRealtimeRespectsActiveDeviceFilterAndDeduplicates() async {
        let deviceA = UUID()
        let deviceB = UUID()
        let repository = DelayedClipboardRepository(responses: [
            deviceA: (.zero, [])
        ])
        let store = SharedItemsStore(repository: repository)
        store.configure(keys: testKeys())
        await store.loadInitial(deviceFilter: deviceA)

        let matching = record(deviceId: deviceA, preview: "Matching")
        store.applyRealtime(record(deviceId: deviceB, preview: "Other"))
        store.applyRealtime(matching)
        store.applyRealtime(matching)

        XCTAssertEqual(store.items.map(\.id), [matching.id])
    }

    func testLocalAvailabilityIndexTracksUUIDBookmarkAndDeletionWithoutContentFallback() {
        let sharedId = UUID()
        let duplicateContentId = UUID()
        let payload = Data("same content".utf8)
        let bookmarked = LocalClipboardItem(
            id: sharedId,
            kind: .text,
            preview: "same content",
            sourceDevice: "device",
            isFromThisDevice: false,
            isBookmarked: true,
            rawData: payload
        )
        let duplicate = LocalClipboardItem(
            id: duplicateContentId,
            kind: .text,
            preview: "same content",
            sourceDevice: "device",
            isFromThisDevice: false,
            isBookmarked: false,
            rawData: payload
        )
        let index = SharedLocalAvailabilityIndex()

        index.rebuild(from: [bookmarked])
        XCTAssertEqual(index.state(for: sharedId), .init(available: true, bookmarked: true))
        XCTAssertEqual(index.state(for: duplicateContentId), .unavailable)

        index.rebuild(from: [duplicate])
        XCTAssertEqual(index.state(for: sharedId), .unavailable)
        XCTAssertEqual(
            index.state(for: duplicateContentId),
            .init(available: true, bookmarked: false)
        )
    }

    func testPaginationContinuesPastFiftyUsingNormalizedBoundary() async {
        let records = (0..<51).map { index in
            record(
                id: UUID(uuidString: String(format: "10000000-0000-0000-0000-%012d", index + 1))!,
                deviceId: UUID(),
                preview: "Item \(index)",
                createdAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(index))
            )
        }
        let repository = PagingClipboardRepository(records: records)
        let store = SharedItemsStore(repository: repository)
        store.configure(keys: testKeys())

        await store.loadInitial()
        XCTAssertEqual(store.items.count, 50)
        XCTAssertTrue(store.hasMore)

        await store.loadNextPage()
        XCTAssertEqual(store.items.count, 51)
        XCTAssertFalse(store.hasMore)
        let requestedBoundaries = await repository.requestedBoundaries
        XCTAssertEqual(
            requestedBoundaries,
            [nil, ServerDate.microseconds(since1970: records[49].createdAt)]
        )
    }

    func testRefreshSupersedesPaginationWithoutLeakingState() async {
        let repository = ControlledClipboardRepository()
        let store = SharedItemsStore(repository: repository)
        let deviceA = UUID()
        let deviceB = UUID()
        store.configure(keys: testKeys())

        let initial = Task { await store.loadInitial(deviceFilter: deviceA) }
        await repository.waitForRequestCount(1)
        let firstPage = (0..<50).map { index in
            record(
                id: UUID(uuidString: String(format: "20000000-0000-0000-0000-%012d", index + 1))!,
                deviceId: deviceA,
                preview: "A \(index)",
                createdAt: Date(timeIntervalSince1970: 1_900_000_000 - Double(index))
            )
        }
        await repository.completeRequest(0, with: .success(firstPage))
        await initial.value
        XCTAssertTrue(store.hasMore)

        let stalePagination = Task { await store.loadNextPage() }
        await repository.waitForRequestCount(2)
        let replacement = Task { await store.loadInitial(deviceFilter: deviceB) }
        await repository.waitForRequestCount(3)

        await repository.completeRequest(
            1,
            with: .failure(URLError(.networkConnectionLost))
        )
        await stalePagination.value
        XCTAssertTrue(store.isLoading)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.items.isEmpty)

        let replacementPage = (0..<50).map { index in
            record(
                id: UUID(uuidString: String(format: "30000000-0000-0000-0000-%012d", index + 1))!,
                deviceId: deviceB,
                preview: "B \(index)",
                createdAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(index))
            )
        }
        await repository.completeRequest(2, with: .success(replacementPage))
        await replacement.value

        XCTAssertEqual(store.deviceFilter, deviceB)
        XCTAssertEqual(Set(store.items.map(\.deviceId)), Set([deviceB]))
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isLoading)
        XCTAssertTrue(store.hasMore)

        let currentPagination = Task { await store.loadNextPage() }
        await repository.waitForRequestCount(4)
        let request = await repository.request(at: 3)
        XCTAssertEqual(request.deviceId, deviceB)
        XCTAssertEqual(request.beforeId, replacementPage.last?.id)
        XCTAssertEqual(
            request.beforeTimestampMicroseconds,
            replacementPage.last.map { ServerDate.microseconds(since1970: $0.createdAt) }
        )
        await repository.completeRequest(3, with: .success([]))
        await currentPagination.value
        XCTAssertFalse(store.hasMore)
        XCTAssertFalse(store.isLoading)
    }

    func testRefreshingKeepsItemsOnScreenEvenWhenItFails() async {
        let repository = ControlledClipboardRepository()
        let store = SharedItemsStore(repository: repository)
        let keys = testKeys()
        store.configure(keys: keys)
        func page(_ range: Range<Int>) -> [ClipboardItemRecord] {
            range.map { index in
                record(
                    id: UUID(uuidString: String(format: "40000000-0000-0000-0000-%012d", index))!,
                    deviceId: UUID(),
                    preview: "Item \(index)",
                    createdAt: Date(timeIntervalSince1970: 1_900_000_000 + Double(index))
                )
            }.reversed()
        }
        let initial = Task { await store.loadInitial() }
        await repository.waitForRequestCount(1)
        await repository.completeRequest(0, with: .success(page(0..<50)))
        await initial.value

        store.configure(keys: keys)
        let failing = Task { await store.loadInitial() }
        await repository.waitForRequestCount(2)
        XCTAssertEqual(store.items.count, 50, "Still visible while loading")
        await repository.completeRequest(1, with: .failure(URLError(.notConnectedToInternet)))
        await failing.value
        XCTAssertEqual(store.items.count, 50, "Still visible after a failure")
        XCTAssertNotNil(store.errorMessage)

        // 70 items arrived while offline: the page must continue from the new gap.
        let newest = page(70..<120)
        let recovered = Task { await store.loadInitial() }
        await repository.waitForRequestCount(3)
        await repository.completeRequest(2, with: .success(newest))
        await recovered.value
        XCTAssertEqual(store.items.count, 100)
        XCTAssertNil(store.errorMessage)

        let more = Task { await store.loadNextPage() }
        await repository.waitForRequestCount(4)
        let request = await repository.request(at: 3)
        XCTAssertEqual(request.beforeId, newest.last?.id)
        await repository.completeRequest(3, with: .success(page(20..<70)))
        await more.value
        XCTAssertEqual(store.items.count, 120)
    }

    func testFiveHundredRowAvailabilityLookupsStayInMemory() {
        let items = (0..<500).map { index in
            LocalClipboardItem(
                id: UUID(),
                kind: .text,
                preview: "Item \(index)",
                sourceDevice: "device",
                isFromThisDevice: false,
                isBookmarked: index.isMultiple(of: 2)
            )
        }
        let index = SharedLocalAvailabilityIndex()
        index.rebuild(from: items)
        let started = ProcessInfo.processInfo.systemUptime
        var availableCount = 0
        var bookmarkedCount = 0

        for _ in 0..<100 {
            for item in items {
                let state = index.state(for: item.id)
                if state.available { availableCount += 1 }
                if state.bookmarked { bookmarkedCount += 1 }
            }
        }

        XCTAssertEqual(index.states.count, 500)
        XCTAssertEqual(availableCount, 50_000)
        XCTAssertEqual(bookmarkedCount, 25_000)
        XCTAssertLessThan(
            ProcessInfo.processInfo.systemUptime - started,
            1.0,
            "50,000 availability lookups must remain dictionary-only; per-row persistence work exceeds this budget."
        )
    }

    private func testKeys() -> DerivedKeys {
        DerivedKeys(
            channelId: String(repeating: "a", count: 64),
            encryptionKey: SymmetricKey(size: .bits256),
            hmacKey: SymmetricKey(size: .bits256)
        )
    }

    private func record(
        id: UUID = UUID(),
        deviceId: UUID,
        preview: String,
        createdAt: Date = Date()
    ) -> ClipboardItemRecord {
        let encrypted = try! Encryption.encrypt(
            Data(preview.utf8),
            using: testKeys().encryptionKey
        ).base64EncodedString()
        return ClipboardItemRecord(
            id: id,
            channelId: String(repeating: "a", count: 64),
            deviceId: deviceId,
            kind: "text",
            ciphertext: encrypted,
            createdAt: createdAt
        )
    }
}

@MainActor
private final class PagingClipboardRepository: ClipboardRepositoryProtocol {
    private let records: [ClipboardItemRecord]
    private(set) var requestedBoundaries: [Int64?] = []

    init(records: [ClipboardItemRecord]) {
        self.records = records
    }

    func fetchCloudItems(
        channelId: String,
        limit: Int,
        beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?,
        deviceId: UUID?
    ) async throws -> [ClipboardItemRecord] {
        requestedBoundaries.append(beforeTimestampMicroseconds)
        let start: Int
        if let beforeId, let index = records.firstIndex(where: { $0.id == beforeId }) {
            start = index + 1
        } else {
            start = 0
        }
        return Array(records.dropFirst(start).prefix(limit))
    }

    func downloadImage(path: String) async throws -> Data {
        throw SharedItemsError.contentUnavailable
    }
}

private final class DelayedClipboardRepository: ClipboardRepositoryProtocol {
    typealias Response = (delay: Duration, records: [ClipboardItemRecord])
    private let responses: [UUID: Response]

    init(responses: [UUID: Response]) {
        self.responses = responses
    }

    func fetchCloudItems(
        channelId: String,
        limit: Int,
        beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?,
        deviceId: UUID?
    ) async throws -> [ClipboardItemRecord] {
        guard let deviceId, let response = responses[deviceId] else { return [] }
        try await Task.sleep(for: response.delay)
        return response.records
    }

    func downloadImage(path: String) async throws -> Data {
        throw SharedItemsError.contentUnavailable
    }
}

@MainActor
private final class ControlledClipboardRepository: ClipboardRepositoryProtocol {
    struct Request {
        let beforeTimestampMicroseconds: Int64?
        let beforeId: UUID?
        let deviceId: UUID?
    }

    private var requests: [Request] = []
    private var continuations: [CheckedContinuation<[ClipboardItemRecord], Error>] = []

    func fetchCloudItems(
        channelId: String,
        limit: Int,
        beforeTimestampMicroseconds: Int64?,
        beforeId: UUID?,
        deviceId: UUID?
    ) async throws -> [ClipboardItemRecord] {
        requests.append(Request(
            beforeTimestampMicroseconds: beforeTimestampMicroseconds,
            beforeId: beforeId,
            deviceId: deviceId
        ))
        return try await withCheckedThrowingContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func downloadImage(path: String) async throws -> Data {
        throw SharedItemsError.contentUnavailable
    }

    func waitForRequestCount(_ count: Int) async {
        while requests.count < count {
            await Task.yield()
        }
    }

    func completeRequest(
        _ index: Int,
        with result: Result<[ClipboardItemRecord], Error>
    ) {
        continuations[index].resume(with: result)
    }

    func request(at index: Int) -> Request {
        requests[index]
    }
}
