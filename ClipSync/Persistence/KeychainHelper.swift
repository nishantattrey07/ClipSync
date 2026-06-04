import Foundation
import Security

public final class KeychainHelper {
    public static let shared = KeychainHelper()
    
    private init() {}
    
    public func save(key: String, value: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.invalidData
        }
        
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecValueData as String: data
        ]
        
        SecItemDelete(query as CFDictionary)
        
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.unhandledError(status: status)
        }
    }
    
    public func load(key: String) throws -> String? {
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
    
    public func delete(key: String) throws {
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
    }

    private var credentials: AppCredentials {
        get {
            do {
                if let jsonString = try load(key: "appCredentials") {
                    if let data = jsonString.data(using: .utf8) {
                        return try JSONDecoder().decode(AppCredentials.self, from: data)
                    }
                }
            } catch {
                AppLogger.shared.error("Error loading appCredentials", category: .general, error: error)
            }
            return AppCredentials()
        }
        set {
            if let data = try? JSONEncoder().encode(newValue),
               let jsonString = String(data: data, encoding: .utf8) {
                try? save(key: "appCredentials", value: jsonString)
            }
        }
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
}

public enum KeychainError: Error {
    case invalidData
    case unhandledError(status: OSStatus)
}
