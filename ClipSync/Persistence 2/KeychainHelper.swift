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
    
    // Convenience for our three credentials
    public var supabaseURL: String? {
        get { try? load(key: "supabaseURL") }
        set { 
            if let val = newValue { try? save(key: "supabaseURL", value: val) } 
            else { try? delete(key: "supabaseURL") }
        }
    }
    
    public var publishableKey: String? {
        get { try? load(key: "publishableKey") }
        set { 
            if let val = newValue { try? save(key: "publishableKey", value: val) } 
            else { try? delete(key: "publishableKey") }
        }
    }
    
    public var clipboardSecret: String? {
        get { try? load(key: "clipboardSecret") }
        set { 
            if let val = newValue { try? save(key: "clipboardSecret", value: val) } 
            else { try? delete(key: "clipboardSecret") }
        }
    }
    
    // Cached derived keys (stored as Data, not re-derived on every launch)
    public var cachedDerivedKeys: Data? {
        get { 
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: "cachedDerivedKeys",
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var dataTypeRef: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &dataTypeRef)
            if status == errSecSuccess { return dataTypeRef as? Data }
            return nil
        }
        set { 
            let key = "cachedDerivedKeys"
            if let val = newValue { 
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: key,
                    kSecValueData as String: val
                ]
                SecItemDelete(query as CFDictionary)
                SecItemAdd(query as CFDictionary, nil)
            } else { 
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: key
                ]
                SecItemDelete(query as CFDictionary)
            }
        }
    }
}

public enum KeychainError: Error {
    case invalidData
    case unhandledError(status: OSStatus)
}
