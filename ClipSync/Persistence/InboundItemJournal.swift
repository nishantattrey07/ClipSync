import Foundation

/// Durable handoff between Realtime delivery and local clipboard persistence.
/// Records remain here until their payload has been saved to SwiftData.
@MainActor
final class InboundItemJournal {
    enum FailureKind: String, Codable, Equatable {
        case retryable
        case corrupt
        case incompatible
    }

    struct Entry: Codable, Equatable {
        let record: ClipboardItemRecord
        var attemptCount: Int
        var lastError: String?
        var failureKind: FailureKind?
        var nextRetryAt: Date?
        var acknowledgedAt: Date?

        private enum CodingKeys: String, CodingKey {
            case record
            case attemptCount
            case lastError
            case failureKind
            case nextRetryAt
            case acknowledgedAt
        }

        init(
            record: ClipboardItemRecord,
            attemptCount: Int,
            lastError: String?,
            failureKind: FailureKind?,
            nextRetryAt: Date?,
            acknowledgedAt: Date?
        ) {
            self.record = record
            self.attemptCount = attemptCount
            self.lastError = lastError
            self.failureKind = failureKind
            self.nextRetryAt = nextRetryAt
            self.acknowledgedAt = acknowledgedAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            record = try container.decode(ClipboardItemRecord.self, forKey: .record)
            attemptCount = try container.decodeIfPresent(Int.self, forKey: .attemptCount) ?? 0
            lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
            failureKind = try container.decodeIfPresent(FailureKind.self, forKey: .failureKind)
            nextRetryAt = try container.decodeIfPresent(Date.self, forKey: .nextRetryAt)
            acknowledgedAt = try container.decodeIfPresent(Date.self, forKey: .acknowledgedAt)
        }

        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.record.id == rhs.record.id
                && lhs.attemptCount == rhs.attemptCount
                && lhs.lastError == rhs.lastError
                && lhs.failureKind == rhs.failureKind
                && lhs.nextRetryAt == rhs.nextRetryAt
                && lhs.acknowledgedAt == rhs.acknowledgedAt
        }
    }

    private let fileURL: URL
    private let fileManager: FileManager
    private var entriesById: [UUID: Entry]

    convenience init() {
        let fileManager = FileManager.default
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.nishantattrey.ClipSync"
        let applicationSupport = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? fileManager.temporaryDirectory
        let directory = applicationSupport
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("Sync", isDirectory: true)
        self.init(fileURL: directory.appendingPathComponent("inbound-journal.json"))
    }

    init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        self.entriesById = [:]
        self.entriesById = Self.readEntries(from: fileURL, fileManager: fileManager)
    }

    func enqueue(_ records: [ClipboardItemRecord]) throws {
        for record in records where entriesById[record.id] == nil {
            entriesById[record.id] = Entry(
                record: record,
                attemptCount: 0,
                lastError: nil,
                failureKind: nil,
                nextRetryAt: nil,
                acknowledgedAt: nil
            )
        }
        try persist()
    }

    func pending(channelId: String) -> [Entry] {
        entriesById.values
            .filter { $0.record.channelId == channelId }
            .sorted { lhs, rhs in
                Self.isOrderedBefore(lhs.record, rhs.record)
            }
    }

    func retryCandidates(channelId: String, now: Date = Date()) -> [Entry] {
        pending(channelId: channelId).filter { entry in
            entry.failureKind == nil
                || (entry.failureKind == .retryable && (entry.nextRetryAt ?? .distantPast) <= now)
        }
    }

    func entry(id: UUID) -> Entry? {
        entriesById[id]
    }

    func markFailed(
        id: UUID,
        error: Error,
        kind: FailureKind,
        now: Date = Date()
    ) throws {
        guard var entry = entriesById[id] else { return }
        entry.attemptCount += 1
        entry.lastError = error.localizedDescription
        entry.failureKind = kind
        entry.nextRetryAt = kind == .retryable
            ? now.addingTimeInterval(Self.retryDelay(attempt: entry.attemptCount))
            : nil
        entry.acknowledgedAt = nil
        entriesById[id] = entry
        try persist()
    }

    func retryNow(id: UUID) throws {
        guard var entry = entriesById[id], entry.failureKind == .retryable else { return }
        entry.nextRetryAt = .distantPast
        entriesById[id] = entry
        try persist()
    }

    func acknowledgePermanentFailure(id: UUID, now: Date = Date()) throws {
        guard var entry = entriesById[id],
              entry.failureKind == .corrupt || entry.failureKind == .incompatible else { return }
        entry.acknowledgedAt = now
        entriesById[id] = entry
        try persist()
    }

    func remove(id: UUID) throws {
        guard entriesById.removeValue(forKey: id) != nil else { return }
        try persist()
    }

    static func retryDelay(attempt: Int) -> TimeInterval {
        min(300, 2 * pow(2, Double(max(0, attempt - 1))))
    }

    private func persist() throws {
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let entries = entriesById.values.sorted {
            Self.isOrderedBefore($0.record, $1.record)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entries)
        try data.write(to: fileURL, options: .atomic)
    }

    private static func readEntries(
        from fileURL: URL,
        fileManager: FileManager
    ) -> [UUID: Entry] {
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let entries = try? decodeEntries(from: data) else {
            return [:]
        }
        return Dictionary(entries.map { ($0.record.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func decodeEntries(from data: Data) throws -> [Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([Entry].self, from: data)
    }

    private static func isOrderedBefore(
        _ lhs: ClipboardItemRecord,
        _ rhs: ClipboardItemRecord
    ) -> Bool {
        let lhsMicroseconds = ServerDate.microseconds(since1970: lhs.createdAt)
        let rhsMicroseconds = ServerDate.microseconds(since1970: rhs.createdAt)
        if lhsMicroseconds != rhsMicroseconds { return lhsMicroseconds < rhsMicroseconds }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}
