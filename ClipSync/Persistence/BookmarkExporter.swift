import Foundation
import SwiftData

/// Writes every bookmark to one file that can be imported again, and to ordinary files beside it
/// that can be opened without ClipSync.
enum BookmarkExporter {
    struct Item: Sendable {
        let id: UUID
        let kind: String
        let timestamp: Date
        let sourceDevice: String
        let isFromThisDevice: Bool
        let isSynced: Bool
        let mimeType: String?
        let preview: String
        let rawData: Data?
        let rtfData: Data?
    }

    struct Result: Sendable {
        let folder: URL
        let count: Int
        /// Bookmarks whose content is missing from local history; only their details are exported.
        let missingContentCount: Int
    }

    @MainActor
    static func bookmarks(in context: ModelContext) throws -> [Item] {
        try context.fetch(FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { $0.isBookmarked },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )).map {
            Item(
                id: $0.id,
                kind: $0.kind,
                timestamp: $0.timestamp,
                sourceDevice: $0.sourceDevice,
                isFromThisDevice: $0.isFromThisDevice,
                isSynced: $0.outboundState == .synced,
                mimeType: $0.mimeType,
                preview: $0.preview,
                rawData: $0.rawData,
                rtfData: $0.rtfData
            )
        }
    }

    static func export(_ items: [Item], to parent: URL, now: Date = Date()) async throws -> Result {
        try await Task.detached(priority: .userInitiated) {
            try write(items, to: parent, now: now)
        }.value
    }

    nonisolated static func write(_ items: [Item], to parent: URL, now: Date) throws -> Result {
        let fileManager = FileManager.default
        let folder = try makeFolder(in: parent, now: now)
        do {
            var entries: [BookmarkFile.Entry] = []
            for (index, item) in items.enumerated() {
                let name = String(format: "%03d", index + 1)
                var files: [String] = []
                if let data = item.rawData {
                    let file = "\(name).\(fileExtension(for: item))"
                    try data.write(to: folder.appendingPathComponent(file), options: .withoutOverwriting)
                    files.append(file)
                }
                if let rtf = item.rtfData {
                    // Rich text with attachments uses a different format from plain RTF.
                    let file = "\(name).\(rtf.starts(with: Data("{\\rtf".utf8)) ? "rtf" : "rtfd-data")"
                    try rtf.write(to: folder.appendingPathComponent(file), options: .withoutOverwriting)
                    files.append(file)
                }
                entries.append(BookmarkFile.Entry(
                    id: item.id,
                    kind: item.kind,
                    timestamp: item.timestamp,
                    sourceDevice: item.sourceDevice,
                    isFromThisDevice: item.isFromThisDevice,
                    isSynced: item.isSynced,
                    mimeType: item.mimeType,
                    preview: item.preview,
                    rawDataBase64: item.rawData,
                    rtfDataBase64: item.rtfData,
                    files: files
                ))
            }
            try BookmarkFile(bookmarks: entries).encoded()
                .write(to: folder.appendingPathComponent(BookmarkFile.name))
            return Result(
                folder: folder,
                count: items.count,
                missingContentCount: items.count { $0.rawData == nil }
            )
        } catch {
            // This folder was created above, so an incomplete export can be removed safely.
            try? fileManager.removeItem(at: folder)
            throw error
        }
    }

    nonisolated private static func makeFolder(in parent: URL, now: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = "ClipSync Bookmarks \(formatter.string(from: now))"
        var folder = parent.appendingPathComponent(base, isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: folder.path) {
            folder = parent.appendingPathComponent("\(base) (\(suffix))", isDirectory: true)
            suffix += 1
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    nonisolated private static func fileExtension(for item: Item) -> String {
        switch (item.kind, item.mimeType) {
        case ("text", _): "txt"
        case (_, "image/png"): "png"
        case (_, "image/jpeg"): "jpg"
        default: "data"
        }
    }
}
