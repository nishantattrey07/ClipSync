import Foundation
import SwiftData

@Model
public final class LocalClipboardItem {
    @Attribute(.unique) public var id: UUID
    public var kind: String // "text" | "image"
    public var preview: String
    
    public var sourceDevice: String
    public var timestamp: Date
    public var isFromThisDevice: Bool
    
    // New fields for manual sync logic
    public var isSynced: Bool
    public var isBookmarked: Bool
    
    // Original raw content for syncing later
    @Attribute(.externalStorage) public var rawData: Data?
    public var mimeType: String?
    
    public init(
        id: UUID = UUID(),
        kind: String,
        preview: String,
        sourceDevice: String,
        timestamp: Date = Date(),
        isFromThisDevice: Bool,
        isSynced: Bool = false,
        isBookmarked: Bool = false,
        rawData: Data? = nil,
        mimeType: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.preview = preview
        self.sourceDevice = sourceDevice
        self.timestamp = timestamp
        self.isFromThisDevice = isFromThisDevice
        self.isSynced = isSynced
        self.isBookmarked = isBookmarked
        self.rawData = rawData
        self.mimeType = mimeType
    }
}
