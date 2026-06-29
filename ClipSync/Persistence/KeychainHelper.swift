import Foundation
import Security

public final class KeychainHelper {
    public static let shared = KeychainHelper()

    private static let credentialsKey = "appCredentials"
    private static let legacyDeviceIdentityKey = "deviceIdentity.v1"
    private var cachedCredentials: AppCredentials?
    
    private init() {}
    
    private func save(key: String, value: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.invalidData
        }
        
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ]
        
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.unhandledError(status: updateStatus)
        }
        
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.unhandledError(status: status)
        }
    }
    
    private func load(key: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        
        var dataTypeRef: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &dataTypeRef)
        
        if status == errSecItemNotFound {
            return nil
        }
        
        guard status == errSecSuccess, let data = dataTypeRef as? Data else {
            throw KeychainError.unhandledError(status: status)
        }
        
        return String(data: data, encoding: .utf8)
    }
    
    private func delete(key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ]
        
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unhandledError(status: status)
        }
    }
    
    public struct AppCredentials: Codable {
        public var supabaseURL: String?
        public var publishableKey: String?
        public var clipboardSecret: String?
        public var cachedDerivedKeys: Data?
        public var deviceIdentity: DeviceIdentity?
    }

    private var credentials: AppCredentials {
        get {
            do {
                return try loadCredentials()
            } catch {
                AppLogger.shared.error("Error loading appCredentials", category: .general, error: error)
            }
            return AppCredentials()
        }
        set {
            do {
                try saveCredentials(newValue)
            } catch {
                AppLogger.shared.error("Error saving appCredentials", category: .general, error: error)
            }
        }
    }

    private func loadCredentials() throws -> AppCredentials {
        if let cachedCredentials {
            return cachedCredentials
        }
        guard let jsonString = try load(key: Self.credentialsKey) else {
            let empty = AppCredentials()
            cachedCredentials = empty
            return empty
        }
        guard let data = jsonString.data(using: .utf8) else {
            throw KeychainError.invalidData
        }
        let decoded = try JSONDecoder().decode(AppCredentials.self, from: data)
        cachedCredentials = decoded
        return decoded
    }

    private func saveCredentials(_ credentials: AppCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        guard let jsonString = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        try save(key: Self.credentialsKey, value: jsonString)
        cachedCredentials = credentials
    }

    func loadDeviceIdentity() throws -> DeviceIdentity? {
        var credentials = try loadCredentials()
        if let identity = credentials.deviceIdentity {
            return identity
        }

        guard let encoded = try load(key: Self.legacyDeviceIdentityKey),
              let data = encoded.data(using: .utf8),
              let identity = try? JSONDecoder().decode(DeviceIdentity.self, from: data) else {
            return nil
        }

        credentials.deviceIdentity = identity
        try saveCredentials(credentials)
        do {
            try delete(key: Self.legacyDeviceIdentityKey)
        } catch {
            AppLogger.shared.warning(
                "Device identity was consolidated, but its legacy Keychain record could not be removed",
                category: .general
            )
        }
        return identity
    }

    func saveDeviceIdentity(_ identity: DeviceIdentity) throws {
        var credentials = try loadCredentials()
        credentials.deviceIdentity = identity
        try saveCredentials(credentials)
    }

    public var supabaseURL: String? {
        get { credentials.supabaseURL }
        set { 
            var creds = credentials
            creds.supabaseURL = newValue
            credentials = creds 
        }
    }
    
    public var publishableKey: String? {
        get { credentials.publishableKey }
        set { 
            var creds = credentials
            creds.publishableKey = newValue
            credentials = creds 
        }
    }
    
    public var clipboardSecret: String? {
        get { credentials.clipboardSecret }
        set { 
            var creds = credentials
            creds.clipboardSecret = newValue
            credentials = creds 
        }
    }
    
    public var cachedDerivedKeys: Data? {
        get { credentials.cachedDerivedKeys }
        set { 
            var creds = credentials
            creds.cachedDerivedKeys = newValue
            credentials = creds 
        }
    }
    
    /// Reads credentials once, applies all mutations in the block, and writes once.
    /// Use this instead of setting multiple properties sequentially to avoid
    /// redundant keychain reads and writes.
    ///
    /// Example:
    /// ```
    /// KeychainHelper.shared.batchUpdate { creds in
    ///     creds.supabaseURL = url
    ///     creds.publishableKey = key
    ///     creds.clipboardSecret = secret
    /// }
    /// ```
    public func batchUpdate(_ block: (inout AppCredentials) -> Void) {
        var creds = credentials
        block(&creds)
        credentials = creds
    }
}

public enum KeychainError: Error {
    case invalidData
    case unhandledError(status: OSStatus)
}
