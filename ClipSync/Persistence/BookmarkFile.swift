import Foundation

/// The contents of `bookmarks.json`. The file is complete on its own: it can be moved without the
/// readable copies that are exported beside it, and imported on this or another Mac.
nonisolated struct BookmarkFile: Codable, Sendable {
    static let name = "bookmarks.json"
    static let currentVersion = 1
    private static let formatName = "clipsync-bookmarks"

    struct Entry: Codable, Sendable {
        var id: UUID
        var kind: String
        var timestamp: Date
        var sourceDevice: String?
        var isFromThisDevice: Bool?
        /// Whether the cloud is known to hold this item under the same ID.
        var isSynced: Bool?
        var mimeType: String?
        var preview: String?
        var rawDataBase64: Data?
        var rtfDataBase64: Data?
        /// Readable copies in the same folder. Importing does not need them.
        var files: [String]?
    }

    var format = Self.formatName
    var version = Self.currentVersion
    var bookmarks: [Entry]

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Self.dateStyle))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> BookmarkFile {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = try? Date(text, strategy: dateStyle) { return date }
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle()) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date")
        }
        do {
            let file = try decoder.decode(BookmarkFile.self, from: data)
            guard file.format == formatName else { throw BookmarkFileError.notABookmarkFile }
            guard file.version <= currentVersion else { throw BookmarkFileError.newerVersion }
            return file
        } catch let error as BookmarkFileError {
            throw error
        } catch {
            // The first backups were a plain list with the same fields.
            guard let entries = try? decoder.decode([Entry].self, from: data) else {
                throw BookmarkFileError.notABookmarkFile
            }
            return BookmarkFile(bookmarks: entries)
        }
    }

    private static let dateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
}

nonisolated enum BookmarkFileError: LocalizedError {
    case notABookmarkFile
    case newerVersion

    var errorDescription: String? {
        switch self {
        case .notABookmarkFile: "This is not a ClipSync bookmarks file, or it is damaged. Nothing was changed."
        case .newerVersion: "This file was made by a newer version of ClipSync. Nothing was changed."
        }
    }
}
