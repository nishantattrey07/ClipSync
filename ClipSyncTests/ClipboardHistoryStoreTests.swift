import Foundation
import SwiftData
import XCTest
@testable import ClipSync

@MainActor
final class ClipboardHistoryStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private var directory: URL!
    private var container: ModelContainer!
    private var context: ModelContext { container.mainContext }
    private var log: DeletedItemLog!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("history-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        container = try PersistenceStoreManager.makeInMemoryFallback()
        log = DeletedItemLog(fileURL: logURL)
    }

    override func tearDown() async throws {
        container = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private var logURL: URL { directory.appendingPathComponent("Sync/deleted-items.log") }

    private func policy(
        limit: Int = 200,
        text: TimeInterval = 0,
        image: TimeInterval = 0,
        connected: Bool = true,
        channel: String? = "current"
    ) -> ClipboardCleanupPolicy {
        ClipboardCleanupPolicy(
            historyLimit: limit,
            textRetention: text,
            imageRetention: image,
            hasSavedConnection: connected,
            currentChannelId: channel,
            now: now
        )
    }

    @discardableResult
    private func insert(
        _ text: String,
        age: TimeInterval = 0,
        kind: ClipboardItemKind = .text,
        state: OutboundSyncState = .local,
        automatic: Bool = false,
        attempts: Int = 0,
        channel: String? = nil,
        fromThisDevice: Bool = true,
        bookmarked: Bool = false,
        rtf: Data? = nil
    ) throws -> LocalClipboardItem {
        let item = makeItem(
            text, age: age, kind: kind, state: state, automatic: automatic, attempts: attempts,
            channel: channel, fromThisDevice: fromThisDevice, bookmarked: bookmarked, rtf: rtf
        )
        context.insert(item)
        try context.save()
        return item
    }

    private func makeItem(
        _ text: String,
        age: TimeInterval = 0,
        kind: ClipboardItemKind = .text,
        state: OutboundSyncState = .local,
        automatic: Bool = false,
        attempts: Int = 0,
        channel: String? = nil,
        fromThisDevice: Bool = true,
        bookmarked: Bool = false,
        rtf: Data? = nil
    ) -> LocalClipboardItem {
        let data = Data(text.utf8)
        return LocalClipboardItem(
            kind: kind, preview: text, sourceDevice: "test", timestamp: now.addingTimeInterval(-age),
            isFromThisDevice: fromThisDevice, syncState: state,
            contentHash: LocalClipboardItemFactory.stableHash(data), syncAttemptCount: attempts,
            syncRequestedAutomatically: automatic, pendingChannelId: channel,
            isBookmarked: bookmarked, rawData: data, rtfData: rtf
        )
    }

    private func previews() throws -> Set<String> {
        Set(try context.fetch(FetchDescriptor<LocalClipboardItem>()).map(\.preview))
    }

    private func persist(
        _ item: LocalClipboardItem,
        origin: SyncEngine.PersistenceOrigin,
        policy: ClipboardCleanupPolicy? = nil
    ) -> UUID? {
        ClipboardHistoryStore.persist(
            item, origin: origin, context: context, deletedItems: log, policy: policy ?? self.policy()
        )
    }

    // MARK: Bookmarks

    func testCopyingBookmarkAsPlainTextKeepsItsFormatting() throws {
        let rtf = Data("{\\rtf1 hello}".utf8)
        let bookmark = try insert("hello", age: 60, bookmarked: true, rtf: rtf)

        XCTAssertEqual(persist(makeItem("hello"), origin: .localCapture), bookmark.id)

        XCTAssertEqual(bookmark.rtfData, rtf)
        XCTAssertTrue(bookmark.isBookmarked)
        XCTAssertEqual(bookmark.timestamp, now)
    }

    func testCopyingUnbookmarkedItemAsPlainTextUsesTheNewCopy() throws {
        let item = try insert("hello", rtf: Data("{\\rtf1 hello}".utf8))
        _ = persist(makeItem("hello"), origin: .localCapture)
        XCTAssertNil(item.rtfData)
    }

    func testCleanupNeverRemovesBookmarks() throws {
        try insert("star", age: 1_000_000, bookmarked: true)
        _ = persist(makeItem("new"), origin: .localCapture, policy: policy(limit: 1, text: 60))
        ClipboardHistoryStore.clearAllNonBookmarked(context: context, deletedItems: log)
        XCTAssertEqual(try previews(), ["star"])
    }

    func testUnbookmarkingWarnsOnlyWhenCleanupWouldRemoveTheItem() throws {
        let old = try insert("old", age: 7_200, bookmarked: true)
        let recent = try insert("recent", age: 1, bookmarked: true)
        for index in 0..<3 { try insert("filler \(index)", age: 10) }

        func warns(_ item: LocalClipboardItem, _ policy: ClipboardCleanupPolicy) -> Bool {
            ClipboardHistoryStore.wouldBeRemovedWithoutBookmark(item, context: context, policy: policy)
        }
        XCTAssertTrue(warns(old, policy(text: 3_600)))
        XCTAssertFalse(warns(old, policy()))
        XCTAssertTrue(warns(old, policy(limit: 3)))
        XCTAssertFalse(warns(recent, policy(limit: 3, text: 3_600)))
    }

    // MARK: Waiting uploads

    func testCleanupKeepsItemsWaitingToUpload() throws {
        try insert("queued, never prepared", age: 9_000, state: .pending, automatic: true)
        try insert("prepared", age: 9_000, state: .pending, automatic: true, channel: "current")
        try insert("uploading", age: 9_000, state: .uploading)
        try insert("retrying", age: 9_000, state: .retryWaiting, channel: "current")
        try insert("other channel", age: 9_000, state: .pending, channel: "previous")
        try insert("local", age: 9_000)

        ClipboardHistoryStore.performRetentionCleanup(
            context: context, policy: policy(text: 3_600), deletedItems: log
        )

        XCTAssertEqual(try previews(), ["queued, never prepared", "prepared", "uploading", "retrying"])
    }

    func testHistoryLimitKeepsItemsWaitingToUpload() throws {
        try insert("queued", age: 100, state: .pending, automatic: true)
        try insert("local", age: 50)
        _ = persist(makeItem("new"), origin: .localCapture, policy: policy(limit: 1))
        XCTAssertEqual(try previews(), ["queued", "new"])
    }

    func testAutomaticItemsDoNotPileUpWithoutASavedConnection() throws {
        for index in 0..<4 {
            try insert("queued \(index)", age: 100 - Double(index), state: .pending, automatic: true)
        }
        _ = persist(
            makeItem("new"), origin: .localCapture,
            policy: policy(limit: 2, connected: false, channel: nil)
        )
        XCTAssertEqual(try previews(), ["queued 3", "new"])
    }

    // MARK: Deleted items

    func testDeletedCloudItemStaysDeletedButIsReportedAsHandled() throws {
        let item = try insert("synced", state: .synced)
        let id = item.id
        XCTAssertTrue(try ClipboardHistoryStore.delete(id: id, context: context, deletedItems: log))

        let again = makeItem("synced", state: .synced)
        again.id = id
        XCTAssertEqual(persist(again, origin: .cloud), id, "Sync must still be able to advance")
        XCTAssertEqual(try previews(), [])
    }

    func testDeletionIsRememberedAfterRelaunchAndSurvivesADamagedLine() throws {
        let first = UUID(), second = UUID(), restored = UUID()
        try log.add([first, restored])
        try log.remove([restored])
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("+1234-cut".utf8))
        try handle.close()
        try log.add([second])

        let reopened = DeletedItemLog(fileURL: logURL)
        XCTAssertTrue(reopened.contains(first))
        XCTAssertTrue(reopened.contains(second))
        XCTAssertFalse(reopened.contains(restored))
    }

    func testEveryDeletePathRemembersCloudItemsOnly() throws {
        let received = try insert("received", state: .synced, fromThisDevice: false).id
        let attempted = try insert("lost response", state: .retryWaiting, attempts: 1).id
        let localOnly = try insert("local only").id
        ClipboardHistoryStore.clearAllNonBookmarked(context: context, deletedItems: log)
        XCTAssertTrue(log.contains(received))
        XCTAssertTrue(log.contains(attempted))
        XCTAssertFalse(log.contains(localOnly))

        let expired = try insert("expired", age: 9_000, state: .synced).id
        ClipboardHistoryStore.performRetentionCleanup(
            context: context, policy: policy(text: 3_600), deletedItems: log
        )
        XCTAssertTrue(log.contains(expired))
    }

    func testExplicitRestoreBringsADeletedItemBackAndIsNotCleanedUpAtOnce() throws {
        let item = makeItem("old", age: 9_000, state: .synced)
        let id = item.id
        try log.add([id])

        XCTAssertEqual(persist(item, origin: .restore, policy: policy(text: 3_600)), id)

        XCTAssertEqual(try previews(), ["old"])
        XCTAssertFalse(log.contains(id))
    }

    func testCloudCopyNeverReplacesAnExistingBookmark() throws {
        let bookmark = try insert("star", state: .synced, bookmarked: true)
        let copy = makeItem("different", state: .synced)
        copy.id = bookmark.id
        XCTAssertEqual(persist(copy, origin: .cloud), bookmark.id)
        XCTAssertEqual(try previews(), ["star"])
        XCTAssertTrue(bookmark.isBookmarked)
    }

    // MARK: Export

    func testExportWritesEveryBookmarkByteForByte() async throws {
        let rtf = Data("{\\rtf1 bold}".utf8)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0xFF])
        try insert("héllo 👋\nline two", bookmarked: true, rtf: rtf)
        let image = LocalClipboardItem(
            kind: .image, preview: "Copied Image", sourceDevice: "test",
            timestamp: now.addingTimeInterval(-5), isFromThisDevice: true,
            isBookmarked: true, rawData: png, mimeType: "image/png"
        )
        context.insert(image)
        try insert("not a bookmark")

        let items = try BookmarkExporter.bookmarks(in: context)
        let result = try await BookmarkExporter.export(items, to: directory, now: now)

        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.missingContentCount, 0)
        func data(_ name: String) throws -> Data {
            try Data(contentsOf: result.folder.appendingPathComponent(name))
        }
        XCTAssertEqual(try data("001.txt"), Data("héllo 👋\nline two".utf8))
        XCTAssertEqual(try data("001.rtf"), rtf)
        XCTAssertEqual(try data("002.png"), png)
        let manifest = try JSONSerialization.jsonObject(with: data("bookmarks.json")) as? [[String: Any]]
        XCTAssertEqual(manifest?.count, 2)

        let second = try await BookmarkExporter.export(items, to: directory, now: now)
        XCTAssertNotEqual(second.folder, result.folder, "An export must never overwrite another")
    }
}
