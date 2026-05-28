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
    }
    
    public var pollingInterval: TimeInterval {
        get {
            let val = defaults.double(forKey: "pollingInterval")
            return val > 0 ? val : 1.0
        }
        set { defaults.set(newValue, forKey: "pollingInterval") }
    }
    
    public var deviceId: String {
        return defaults.string(forKey: "deviceId")!
    }
    
    public var deviceName: String {
        get { defaults.string(forKey: "deviceName") ?? "Mac" }
        set { defaults.set(newValue, forKey: "deviceName") }
    }
    
    public var isConfigured: Bool {
        get { defaults.bool(forKey: "isConfigured") }
        set { defaults.set(newValue, forKey: "isConfigured") }
    }
    
    public var retentionHours: Int {
        get {
            let val = defaults.integer(forKey: "retentionHours")
            return val > 0 ? val : 24
        }
        set { defaults.set(newValue, forKey: "retentionHours") }
    }
    
    public var autoSyncEnabled: Bool {
        get { defaults.bool(forKey: "autoSyncEnabled") }
        set { defaults.set(newValue, forKey: "autoSyncEnabled") }
    }
}
