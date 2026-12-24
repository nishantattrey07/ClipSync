import AppKit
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

    // MARK: Duplicates

    private func capture(_ text: String) -> UUID? {
        persist(makeItem(text), origin: .localCapture)
    }

    private func texts() throws -> [String] {
        try context.fetch(FetchDescriptor<LocalClipboardItem>())
            .map { String(decoding: $0.rawData ?? Data(), as: UTF8.self) }
    }

    func testTheSameTextWithSpaceAtItsEndStaysOneItem() throws {
        let long = String(repeating: "A long line of text with 100% émoji 👋. ", count: 60) + "End"
        let exactly100 = String(repeating: "b", count: 100)
        for text in ["short", long, exactly100, "two\nlines"] {
            let id = capture(text + " ")
            XCTAssertNotNil(id)
            XCTAssertEqual(capture(text), id)
            XCTAssertEqual(capture(text + "\n\n"), id)
            XCTAssertEqual(capture(text), id)
        }
        XCTAssertEqual(Set(try texts()), ["short", long, exactly100, "two\nlines"], "The last copy is kept")
        XCTAssertEqual(try texts().count, 4)
    }

    func testDifferentTextsStaySeparate() throws {
        let start = String(repeating: "same start ", count: 20)
        for text in [start + "one", start + "two", "  indented", "indented", "a b", "ab", "Case", "case", " ", "\n"] {
            _ = capture(text)
        }
        XCTAssertEqual(try texts().count, 10)
    }

    func testBookmarkedAndUploadedItemsKeepTheirExactContent() throws {
        let bookmark = try insert("star ", bookmarked: true)
        let synced = try insert("cloud ", state: .synced)
        let pending = try insert("queued ", state: .pending)
        XCTAssertEqual(capture("star"), bookmark.id)
        XCTAssertEqual(capture("cloud"), synced.id)
        XCTAssertEqual(capture("queued"), pending.id)
        XCTAssertEqual(Set(try texts()), ["star ", "cloud ", "queued "])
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
        XCTAssertEqual(try BookmarkFile.decode(data(BookmarkFile.name)).bookmarks.count, 2)

        let second = try await BookmarkExporter.export(items, to: directory, now: now)
        XCTAssertNotEqual(second.folder, result.folder, "An export must never overwrite another")
    }

    // MARK: Import

    private struct Snapshot: Hashable {
        let kind: String, preview: String, raw: Data?, rtf: Data?, mimeType: String?
        let milliseconds: Int, isFromThisDevice: Bool, state: String
    }

    private func bookmarkSnapshots(_ context: ModelContext) throws -> [Snapshot: Int] {
        let items = try context.fetch(FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.isBookmarked }))
        return Dictionary(items.map {
            (Snapshot(
                kind: $0.kind, preview: $0.preview, raw: $0.rawData, rtf: $0.rtfData, mimeType: $0.mimeType,
                milliseconds: Int(($0.timestamp.timeIntervalSince1970 * 1_000).rounded(.down)),
                isFromThisDevice: $0.isFromThisDevice, state: $0.syncState
            ), 1)
        }, uniquingKeysWith: +)
    }

    private func makePNG() throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testExportedBookmarksComeBackCompleteOnAnEmptyMac() async throws {
        try insert("héllo 👋\nline two", bookmarked: true, rtf: Data("{\\rtf1 bold}".utf8))
        try insert("same text", bookmarked: true)
        try insert("same text", bookmarked: true, rtf: Data("{\\rtf1 other}".utf8))
        let synced = try insert("in the cloud", state: .synced, bookmarked: true)
        context.insert(LocalClipboardItem(
            kind: .image, preview: "Copied Image", sourceDevice: "phone", timestamp: now.addingTimeInterval(0.25),
            isFromThisDevice: false, isBookmarked: true, rawData: try makePNG(), mimeType: "image/png"
        ))
        try context.save()
        let exported = try await BookmarkExporter.export(
            BookmarkExporter.bookmarks(in: context), to: directory, now: now
        )
        // The one file is enough.
        let file = directory.appendingPathComponent("moved.json")
        try FileManager.default.copyItem(at: exported.folder.appendingPathComponent(BookmarkFile.name), to: file)

        let other = try PersistenceStoreManager.makeInMemoryFallback()
        let loaded = try await BookmarkImporter.load(from: file)
        XCTAssertEqual(loaded.unreadable, 0)
        let first = try BookmarkImporter.add(loaded.items, to: other.mainContext, deletedItems: log)
        XCTAssertEqual(first, .init(added: 5, alreadyPresent: 0))
        XCTAssertEqual(try bookmarkSnapshots(other.mainContext), try bookmarkSnapshots(context))

        let items = try other.mainContext.fetch(FetchDescriptor<LocalClipboardItem>())
        XCTAssertNotNil(items.first { $0.kind == "image" }?.thumbnailData)
        let originalIds = Set(loaded.items.map(\.entry.id))
        XCTAssertEqual(originalIds.intersection(items.map(\.id)), [synced.id], "Only a synced item keeps its ID")

        let again = try await BookmarkImporter.load(from: exported.folder)
        let second = try BookmarkImporter.add(again.items, to: other.mainContext, deletedItems: log)
        XCTAssertEqual(second, .init(added: 0, alreadyPresent: 5), "Importing twice adds nothing")
    }

    func testImportRestoresAStarWithoutReplacingContent() throws {
        let rtf = Data("{\\rtf1 mine}".utf8)
        let kept = try insert("mine", state: .synced, rtf: rtf)
        let entry = BookmarkFile.Entry(
            id: kept.id, kind: "text", timestamp: now, preview: "changed", rawDataBase64: Data("changed".utf8)
        )
        let file = directory.appendingPathComponent("file.json")
        try BookmarkFile(bookmarks: [entry]).encoded().write(to: file)
        let result = try BookmarkImporter.add(
            BookmarkImporter.read(from: file).items, to: context, deletedItems: log
        )
        XCTAssertEqual(result, .init(added: 0, alreadyPresent: 1))
        XCTAssertTrue(kept.isBookmarked)
        XCTAssertEqual(kept.rawData, Data("mine".utf8))
        XCTAssertEqual(kept.rtfData, rtf)
    }

    func testImportReadsTheFirstBackupsAndRejectsOtherFiles() throws {
        let file = directory.appendingPathComponent("file.json")
        func read(_ json: String) throws -> (items: [BookmarkImporter.Item], unreadable: Int) {
            try Data(json.utf8).write(to: file)
            return try BookmarkImporter.read(from: file)
        }
        let id = UUID().uuidString
        let old = try read("""
        [{"id":"\(id)","kind":"text","timestamp":"2026-07-08T17:09:09.021200+00:00","sourceDevice":"Mac",
          "isFromThisDevice":true,"mimeType":null,"contentHash":"x","preview":"hi","text":"hi",
          "rawDataBase64":"aGk=","rtfDataBase64":null},
         {"id":"\(UUID().uuidString)","kind":"image","timestamp":"2026-07-08T17:09:09+00:00",
          "mimeType":"image/png","rawDataBase64":"aGk="}]
        """)
        XCTAssertEqual(old.items.map(\.rawData), [Data("hi".utf8)])
        XCTAssertEqual(old.unreadable, 1, "A damaged image is skipped, not saved")
        XCTAssertEqual(old.items[0].entry.timestamp.timeIntervalSince1970, 1_783_530_549.0212, accuracy: 0.001)

        XCTAssertThrowsError(try read("{}"))
        XCTAssertThrowsError(try read("not json"))
        XCTAssertThrowsError(try read(#"{"format":"clipsync-bookmarks","version":99,"bookmarks":[]}"#)) {
            guard case BookmarkFileError.newerVersion = $0 else { return XCTFail("\($0)") }
        }
    }
}
