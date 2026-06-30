import Foundation

public final class Preferences {
    public static let shared = Preferences()
    
    private let defaults = UserDefaults.standard
    
    private init() {
        // Generate device ID if not exists
        if defaults.string(forKey: "deviceId") == nil {
            defaults.set(UUID().uuidString, forKey: "deviceId")
        }
        // Generate device name if not exists
        if defaults.string(forKey: "deviceName") == nil {
            let hostName = Host.current().localizedName ?? "Mac"
            defaults.set(hostName, forKey: "deviceName")
        }
        
        // Default auto-sync to enabled for new users
        defaults.register(defaults: [
            "autoSyncEnabled": true,
            "urlPreviewsEnabled": false
        ])
    }
    
    public var pollingInterval: TimeInterval {
        get {
            let val = defaults.double(forKey: "pollingInterval")
            return val > 0 ? val : 1.0
        }
        set { defaults.set(newValue, forKey: "pollingInterval") }
    }
    
    public var deviceId: String {
        if let existing = defaults.string(forKey: "deviceId") {
            return existing
        }
        // Re-generate if the key was somehow cleared (prevents crash)
        let newId = UUID().uuidString
        defaults.set(newId, forKey: "deviceId")
        AppLogger.shared.warning("deviceId was nil — regenerated: \(newId)", category: .general)
        return newId
    }
    
    public var deviceName: String {
        get { defaults.string(forKey: "deviceName") ?? "Mac" }
        set { defaults.set(newValue, forKey: "deviceName") }
    }
    
    public var isConfigured: Bool {
        get { defaults.bool(forKey: "isConfigured") }
        set { defaults.set(newValue, forKey: "isConfigured") }
    }
    
    /// Retention period for text items in seconds. 0 = never auto-delete.
    public var textRetentionPeriod: TimeInterval {
        get { defaults.double(forKey: "textRetentionPeriod") }
        set { defaults.set(newValue, forKey: "textRetentionPeriod") }
    }
    
    /// Retention period for image items in seconds. 0 = never auto-delete.
    public var imageRetentionPeriod: TimeInterval {
        get { defaults.double(forKey: "imageRetentionPeriod") }
        set { defaults.set(newValue, forKey: "imageRetentionPeriod") }
    }
    
    public var autoSyncEnabled: Bool {
        get { defaults.bool(forKey: "autoSyncEnabled") }
        set { defaults.set(newValue, forKey: "autoSyncEnabled") }
    }

    public var urlPreviewsEnabled: Bool {
        get { defaults.bool(forKey: "urlPreviewsEnabled") }
        set { defaults.set(newValue, forKey: "urlPreviewsEnabled") }
    }
    
    /// The UUID of the most recent remote item we've already processed.
    /// Used by CatchUpManager for incremental fetch instead of re-downloading everything.
    public var lastSeenItemId: String? {
        get { defaults.string(forKey: "lastSeenItemId") }
        set { defaults.set(newValue, forKey: "lastSeenItemId") }
    }
}

public enum RetentionOption: Double, CaseIterable, Identifiable {
    case never = 0
    case oneHour = 3600
    case sixHours = 21600
    case twentyFourHours = 86400
    case sevenDays = 604800
    case thirtyDays = 2592000
    
    public var id: Double { rawValue }
    
    public var label: String {
        switch self {
        case .never: return "Never"
        case .oneHour: return "1 Hour"
        case .sixHours: return "6 Hours"
        case .twentyFourHours: return "24 Hours"
        case .sevenDays: return "7 Days"
        case .thirtyDays: return "30 Days"
        }
    }
}
