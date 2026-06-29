import Foundation

/// Durable handoff between Realtime delivery and local clipboard persistence.
/// Records remain here until their payload has been saved to SwiftData.
final class InboundItemJournal {
    struct Entry: Codable, Equatable {
        let record: ClipboardItemRecord
        var attemptCount: Int
        var lastError: String?

        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.record.id == rhs.record.id
                && lhs.attemptCount == rhs.attemptCount
                && lhs.lastError == rhs.lastError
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
            entriesById[record.id] = Entry(record: record, attemptCount: 0, lastError: nil)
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

    func markFailed(id: UUID, error: Error) throws {
        guard var entry = entriesById[id] else { return }
        entry.attemptCount += 1
        entry.lastError = error.localizedDescription
        entriesById[id] = entry
        try persist()
    }

    func remove(id: UUID) throws {
        guard entriesById.removeValue(forKey: id) != nil else { return }
        try persist()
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
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}
