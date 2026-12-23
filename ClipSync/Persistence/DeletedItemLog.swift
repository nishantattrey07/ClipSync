import Foundation

/// Remembers which cloud items were deleted on this Mac so sync does not bring them back.
///
/// Cloud history is immutable, so catch-up and automatic restore can deliver an item again after
/// its local copy was removed. The log is an append-only text file, `+uuid` for a deletion and
/// `-uuid` for an explicit restore, and is compacted when it is opened.
@MainActor
final class DeletedItemLog {
    static let shared = DeletedItemLog(fileURL: defaultFileURL())
    static let maximumEntries = 5_000

    private let fileURL: URL
    private let fileManager = FileManager.default
    private var ids: Set<UUID> = []

    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    func contains(_ id: UUID) -> Bool { ids.contains(id) }

    func add(_ newIds: [UUID]) throws {
        let missing = newIds.filter { !ids.contains($0) }
        guard !missing.isEmpty else { return }
        try append(missing, prefix: "+")
        ids.formUnion(missing)
    }

    func remove(_ oldIds: [UUID]) throws {
        let present = oldIds.filter { ids.contains($0) }
        guard !present.isEmpty else { return }
        try append(present, prefix: "-")
        ids.subtract(present)
    }

    private func append(_ values: [UUID], prefix: String) throws {
        // The leading newline separates this record from one cut short by a crash.
        let text = "\n" + values.map { prefix + $0.uuidString }.joined(separator: "\n") + "\n"
        if !fileManager.fileExists(atPath: fileURL.path) {
            try fileManager.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data().write(to: fileURL, options: .atomic)
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.synchronize()
    }

    private func load() {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        let text: String
        do {
            text = String(decoding: try Data(contentsOf: fileURL), as: UTF8.self)
        } catch {
            AppLogger.shared.error("Deleted-item log could not be read", category: .database, error: error)
            return
        }

        var ordered: [UUID] = []
        var live: Set<UUID> = []
        var lineCount = 0
        for line in text.split(separator: "\n") {
            lineCount += 1
            guard let id = UUID(uuidString: String(line.dropFirst())) else { continue }
            if line.hasPrefix("+"), live.insert(id).inserted {
                ordered.append(id)
            } else if line.hasPrefix("-"), live.remove(id) != nil {
                ordered.removeAll { $0 == id }
            }
        }
        let kept = Array(ordered.suffix(Self.maximumEntries))
        ids = Set(kept)

        guard lineCount > kept.count else { return }
        do {
            let compacted = kept.map { "+" + $0.uuidString + "\n" }.joined()
            try Data(compacted.utf8).write(to: fileURL, options: .atomic)
        } catch {
            AppLogger.shared.error("Deleted-item log could not be compacted", category: .database, error: error)
        }
    }

    private static func defaultFileURL() -> URL {
        let fileManager = FileManager.default
        if RuntimeEnvironment.isRunningTests {
            return fileManager.temporaryDirectory
                .appendingPathComponent("clipsync-tests-\(UUID().uuidString)")
                .appendingPathComponent("deleted-items.log")
        }
        let support = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? fileManager.temporaryDirectory
        return support
            .appendingPathComponent(
                Bundle.main.bundleIdentifier ?? BuildIsolation.productionBundleIdentifier,
                isDirectory: true
            )
            .appendingPathComponent("Sync", isDirectory: true)
            .appendingPathComponent("deleted-items.log")
    }
}
