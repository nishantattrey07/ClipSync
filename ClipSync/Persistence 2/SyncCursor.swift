import Foundation

public struct SyncCursor: Codable {
    public let createdAt: Date
    public let id: UUID
    
    public init(createdAt: Date, id: UUID) {
        self.createdAt = createdAt
        self.id = id
    }
}

public final class SyncCursorStore {
    public static let shared = SyncCursorStore()
    
    private let defaults = UserDefaults.standard
    private let key = "syncCursor"
    
    private init() {}
    
    public func save(_ cursor: SyncCursor) {
        if let encoded = try? JSONEncoder().encode(cursor) {
            defaults.set(encoded, forKey: key)
        }
    }
    
    public func load() -> SyncCursor? {
        if let data = defaults.data(forKey: key),
           let cursor = try? JSONDecoder().decode(SyncCursor.self, from: data) {
            return cursor
        }
        return nil
    }
    
    public func clear() {
        defaults.removeObject(forKey: key)
    }
}
