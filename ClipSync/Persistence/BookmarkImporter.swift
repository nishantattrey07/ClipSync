import Foundation
import SwiftData

/// Adds bookmarks from an exported file. It never deletes an item or replaces saved content.
enum BookmarkImporter {
    struct Result: Equatable {
        var added = 0
        /// Items already on this Mac, including those that only needed their star back.
        var alreadyPresent = 0
    }

    struct Item: Sendable {
        let entry: BookmarkFile.Entry
        let kind: ClipboardItemKind
        let rawData: Data
        let contentHash: String
        let thumbnailData: Data?
    }

    /// Accepts the file itself or the exported folder around it.
    static func load(from url: URL) async throws -> (items: [Item], unreadable: Int) {
        try await Task.detached(priority: .userInitiated) {
            try read(from: url)
        }.value
    }

    nonisolated static func read(from url: URL) throws -> (items: [Item], unreadable: Int) {
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        let file = isFolder ? url.appendingPathComponent(BookmarkFile.name) : url
        let entries = try BookmarkFile.decode(Data(contentsOf: file)).bookmarks
        let items = entries.compactMap(checked)
        return (items, entries.count - items.count)
    }

    nonisolated private static func checked(_ entry: BookmarkFile.Entry) -> Item? {
        guard let data = entry.rawDataBase64 else { return nil }
        let kind = ClipboardItemKind(persistedValue: entry.kind)
        var thumbnail: Data?
        switch kind {
        case .text:
            guard String(data: data, encoding: .utf8) != nil else { return nil }
        case .image:
            thumbnail = ContentProcessor.validateInboundImage(data, mimeType: entry.mimeType)
            guard thumbnail != nil else { return nil }
        case .unknown:
            return nil
        }
        return Item(
            entry: entry,
            kind: kind,
            rawData: data,
            contentHash: LocalClipboardItemFactory.stableHash(data),
            thumbnailData: thumbnail
        )
    }

    @MainActor
    static func add(
        _ items: [Item],
        to context: ModelContext,
        deletedItems: DeletedItemLog = .shared
    ) throws -> Result {
        // Find every match before adding anything, so that two bookmarks in the file with the
        // same text both come back.
        var seen: Set<UUID> = []
        let planned = try items
            .filter { seen.insert($0.entry.id).inserted }
            .map { (item: $0, match: try existing($0, in: context)) }

        var result = Result()
        var importedCloudIds: [UUID] = []
        do {
            for (item, match) in planned {
                if let match {
                    match.isBookmarked = true
                    if match.rawData == nil { match.rawData = item.rawData }
                    if match.rtfData == nil { match.rtfData = item.entry.rtfDataBase64 }
                    if match.thumbnailData == nil { match.thumbnailData = item.thumbnailData }
                    result.alreadyPresent += 1
                } else {
                    let new = makeItem(item)
                    context.insert(new)
                    if item.entry.isSynced == true { importedCloudIds.append(new.id) }
                    result.added += 1
                }
            }
            try deletedItems.remove(importedCloudIds)
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        return result
    }

    @MainActor
    private static func existing(_ item: Item, in context: ModelContext) throws -> LocalClipboardItem? {
        let id = item.entry.id, hash = item.contentHash
        if let match = try context.fetch(FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { $0.id == id }
        )).first {
            return match
        }
        let sameContent = try context.fetch(FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { $0.contentHash == hash }
        ))
        // The same text with other formatting is a different bookmark.
        let rtf = item.entry.rtfDataBase64
        return sameContent.first { $0.rtfData == rtf }
            ?? sameContent.first { $0.rtfData == nil || rtf == nil }
    }

    @MainActor
    private static func makeItem(_ item: Item) -> LocalClipboardItem {
        let entry = item.entry
        let isSynced = entry.isSynced == true
        let text = item.kind == .text ? String(decoding: item.rawData, as: UTF8.self) : "Copied Image"
        return LocalClipboardItem(
            // One ID must never be encrypted twice. Unless the cloud is known to hold this item,
            // it gets a new ID so that a later upload cannot clash with an earlier one.
            id: isSynced ? entry.id : UUID(),
            kind: item.kind,
            preview: entry.preview ?? (text.count > 100 ? String(text.prefix(100)) + "..." : text),
            sourceDevice: entry.sourceDevice ?? "Imported",
            timestamp: entry.timestamp,
            isFromThisDevice: entry.isFromThisDevice ?? true,
            syncState: isSynced ? .synced : .local,
            contentHash: item.contentHash,
            isBookmarked: true,
            rawData: item.rawData,
            rtfData: entry.rtfDataBase64,
            thumbnailData: item.thumbnailData,
            mimeType: entry.mimeType
        )
    }
}
