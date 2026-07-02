import Foundation
import XCTest
@testable import ClipSync

@MainActor
final class InboundItemJournalTests: XCTestCase {
    func testSuccessfulLaterRecordDoesNotEraseFailedEarlierRecordAcrossRestart() throws {
        let fileURL = try journalURL()
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let earlier = record(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            timestamp: timestamp
        )
        let later = record(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            timestamp: timestamp.addingTimeInterval(1)
        )
        let journal = InboundItemJournal(fileURL: fileURL)

        try journal.enqueue([earlier, later])
        try journal.markFailed(
            id: earlier.id,
            error: TestError.downloadFailed,
            kind: .retryable,
            now: timestamp
        )
        try journal.remove(id: later.id)

        let relaunched = InboundItemJournal(fileURL: fileURL)
        let pending = relaunched.pending(channelId: earlier.channelId)
        XCTAssertEqual(pending.map(\.record.id), [earlier.id])
        XCTAssertEqual(pending.first?.attemptCount, 1)
        XCTAssertEqual(pending.first?.lastError, TestError.downloadFailed.localizedDescription)
    }

    func testDuplicateDeliveryIsJournaledOnce() throws {
        let journal = InboundItemJournal(fileURL: try journalURL())
        let item = record(id: UUID(), timestamp: Date(timeIntervalSince1970: 1_800_000_000))

        try journal.enqueue([item, item])
        try journal.enqueue([item])

        XCTAssertEqual(journal.pending(channelId: item.channelId).map(\.record.id), [item.id])
    }

    func testEqualTimestampsUseUUIDAsDeterministicBoundary() throws {
        let journal = InboundItemJournal(fileURL: try journalURL())
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let higher = record(
            id: UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!,
            timestamp: timestamp
        )
        let lower = record(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            timestamp: timestamp
        )

        try journal.enqueue([higher, lower])

        XCTAssertEqual(
            journal.pending(channelId: lower.channelId).map(\.record.id),
            [lower.id, higher.id]
        )
    }

    func testRetryableFailureUsesBoundedBackoffAndCanBeRetriedNow() throws {
        let journal = InboundItemJournal(fileURL: try journalURL())
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let item = record(id: UUID(), timestamp: now)
        try journal.enqueue([item])

        try journal.markFailed(
            id: item.id,
            error: TestError.downloadFailed,
            kind: .retryable,
            now: now
        )

        XCTAssertTrue(journal.retryCandidates(channelId: item.channelId, now: now).isEmpty)
        XCTAssertEqual(journal.entry(id: item.id)?.nextRetryAt, now.addingTimeInterval(2))
        try journal.retryNow(id: item.id)
        XCTAssertEqual(journal.retryCandidates(channelId: item.channelId, now: now).count, 1)
        XCTAssertEqual(InboundItemJournal.retryDelay(attempt: 20), 300)
    }

    func testPermanentFailureRequiresDurableAcknowledgement() throws {
        let fileURL = try journalURL()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let item = record(id: UUID(), timestamp: now)
        let journal = InboundItemJournal(fileURL: fileURL)
        try journal.enqueue([item])
        try journal.markFailed(
            id: item.id,
            error: TestError.downloadFailed,
            kind: .corrupt,
            now: now
        )

        XCTAssertTrue(journal.retryCandidates(channelId: item.channelId, now: .distantFuture).isEmpty)
        try journal.acknowledgePermanentFailure(id: item.id, now: now)

        let relaunched = InboundItemJournal(fileURL: fileURL)
        XCTAssertEqual(relaunched.entry(id: item.id)?.failureKind, .corrupt)
        XCTAssertEqual(relaunched.entry(id: item.id)?.acknowledgedAt, now)
    }

    private func journalURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InboundItemJournalTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent("journal.json")
    }

    private func record(id: UUID, timestamp: Date) -> ClipboardItemRecord {
        ClipboardItemRecord(
            id: id,
            channelId: String(repeating: "a", count: 64),
            deviceId: UUID(),
            kind: "text",
            ciphertext: "encrypted",
            createdAt: timestamp
        )
    }

    private enum TestError: LocalizedError {
        case downloadFailed

        var errorDescription: String? { "Download failed" }
    }
}
