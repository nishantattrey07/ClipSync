import Foundation

@MainActor
public final class CatchUpManager {
    static let pageSize = 50
    private let repository: any CatchUpRepositoryProtocol

    public convenience init() {
        self.init(repository: ClipboardRepository.shared)
    }

    init(repository: any CatchUpRepositoryProtocol) {
        self.repository = repository
    }

    /// Returns the next oldest-first page after the durable cursor. A nil cursor
    /// starts at the oldest available cloud row, enabling a complete first sync.
    public func nextPage(
        channelId: String,
        after cursor: SyncCursor?
    ) async throws -> [ClipboardItemRecord] {
        let records = try await repository.fetchCloudItemsAfter(
            channelId: channelId,
            limit: Self.pageSize,
            afterTimestampMicroseconds: cursor?.createdAtMicroseconds,
            afterId: cursor?.id
        )
        guard records.allSatisfy({ $0.channelId == channelId }) else {
            throw CatchUpError.wrongChannel
        }
        guard zip(records, records.dropFirst()).allSatisfy({ lhs, rhs in
            Self.isOrderedBefore(lhs, rhs)
        }) else {
            throw CatchUpError.invalidOrdering
        }
        if let cursor,
           !records.allSatisfy({ Self.isNewer(timestamp: $0.createdAt, id: $0.id, than: cursor) }) {
            throw CatchUpError.invalidBoundary
        }
        return records
    }

    static func isNewer(timestamp: Date, id: UUID, than cursor: SyncCursor) -> Bool {
        let timestampMicroseconds = ServerDate.microseconds(since1970: timestamp)
        return timestampMicroseconds > cursor.createdAtMicroseconds
            || (timestampMicroseconds == cursor.createdAtMicroseconds
                && id.uuidString > cursor.id.uuidString)
    }

    private static func isOrderedBefore(
        _ lhs: ClipboardItemRecord,
        _ rhs: ClipboardItemRecord
    ) -> Bool {
        let lhsMicroseconds = ServerDate.microseconds(since1970: lhs.createdAt)
        let rhsMicroseconds = ServerDate.microseconds(since1970: rhs.createdAt)
        return lhsMicroseconds < rhsMicroseconds
            || (lhsMicroseconds == rhsMicroseconds && lhs.id.uuidString < rhs.id.uuidString)
    }
}

private enum CatchUpError: LocalizedError {
    case wrongChannel
    case invalidOrdering
    case invalidBoundary

    var errorDescription: String? {
        switch self {
        case .wrongChannel:
            return "The catch-up response contained an item from another channel."
        case .invalidOrdering:
            return "The catch-up response was not in deterministic server order."
        case .invalidBoundary:
            return "The catch-up response crossed its requested cursor boundary."
        }
    }
}
