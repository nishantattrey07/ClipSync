import Foundation
import Security

enum ClipSyncKeychainPolicy {
    static let service = "com.nishantattrey.ClipSync.credentials"
    static let isThisDeviceOnly = true
}

public final class KeychainHelper {
    public static let shared = KeychainHelper()

    private static let service = ClipSyncKeychainPolicy.service
    private static let credentialsKey = "appCredentials"
    private static let legacyDeviceIdentityKey = "deviceIdentity.v1"
    private static let corruptCredentialsArchiveKey = "appCredentials.recovery"
    private var cachedCredentials: AppCredentials?
    
    private init() {}
    
    private func save(key: String, value: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.invalidData
        }
        try saveData(key: key, data: data)
    }

#if CLIPSYNC_DEV
    // Development builds never touch the Keychain: values live only in this process.
    private var memory: [String: Data] = localServerCredentials()

    /// Made-up credentials for a fake server on this Mac. Any other address is refused.
    private static func localServerCredentials() -> [String: Data] {
        let environment = ProcessInfo.processInfo.environment
        guard let url = environment["CLIPSYNC_DEV_URL"],
              URL(string: url)?.host == "127.0.0.1",
              let secret = environment["CLIPSYNC_DEV_SECRET"] else { return [:] }
        let credentials = AppCredentials(
            supabaseURL: url,
            publishableKey: "local-test-key",
            clipboardSecret: secret
        )
        guard let data = try? JSONEncoder().encode(credentials) else { return [:] }
        return [credentialsKey: data]
    }

    private func saveData(key: String, data: Data) throws { memory[key] = data }

    private func loadData(key: String) throws -> Data? { memory[key] }

    private func delete(key: String) throws { memory[key] = nil }
#else
    private func saveData(key: String, data: Data) throws {
        let query = namespacedQuery(key: key)

        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: ClipSyncKeychainPolicy.isThisDeviceOnly
                ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                : kSecAttrAccessibleAfterFirstUnlock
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
        addQuery[kSecAttrAccessible as String] = ClipSyncKeychainPolicy.isThisDeviceOnly
            ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            : kSecAttrAccessibleAfterFirstUnlock

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.unhandledError(status: status)
        }
    }

    private func namespacedQuery(key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: key
        ]
    }
    
#endif

    private func load(key: String) throws -> String? {
        guard let data = try loadData(key: key) else { return nil }
        guard let value = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return value
    }

#if !CLIPSYNC_DEV
    private func loadData(key: String) throws -> Data? {
        if let namespaced = try copyData(query: namespacedQuery(key: key)) {
            return namespaced
        }

        // One-time migration from releases that stored only kSecAttrAccount.
        guard let legacy = try copyLegacyData(key: key) else { return nil }
        return try Self.migrateLegacyData(
            legacy.data,
            persistentReference: legacy.persistentReference,
            persistNamespaced: { try saveData(key: key, data: $0) },
            deleteLegacyReference: {
                try delete(query: [kSecValuePersistentRef as String: $0])
            }
        )
    }

#endif

    @discardableResult
    static func migrateLegacyData(
        _ data: Data,
        persistentReference: Data,
        persistNamespaced: (Data) throws -> Void,
        deleteLegacyReference: (Data) throws -> Void
    ) throws -> Data {
        try persistNamespaced(data)
        try deleteLegacyReference(persistentReference)
        return data
    }

#if !CLIPSYNC_DEV
    private func copyLegacyData(key: String) throws -> (data: Data, persistentReference: Data)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "",
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecReturnPersistentRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let values = result as? [String: Any],
              let data = values[kSecValueData as String] as? Data,
              let persistentReference = values[kSecValuePersistentRef as String] as? Data else {
            throw KeychainError.unhandledError(status: status)
        }
        return (data, persistentReference)
    }

    private func copyData(query baseQuery: [String: Any]) throws -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var dataTypeRef: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &dataTypeRef)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = dataTypeRef as? Data else {
            throw KeychainError.unhandledError(status: status)
        }
        return data
    }
    
    private func delete(key: String) throws {
        try delete(query: namespacedQuery(key: key))
    }

    private func delete(query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unhandledError(status: status)
        }
    }
    
#endif

    public struct AppCredentials: Codable, Equatable {
        public var supabaseURL: String?
        public var publishableKey: String?
        public var clipboardSecret: String?
        public var cachedDerivedKeys: Data?
        public var deviceIdentityEnvelope: DeviceIdentityEnvelope?
        // Decoded only to migrate builds that stored the identity without an envelope.
        public var deviceIdentity: DeviceIdentity?
    }

    public func readCredentials() throws -> AppCredentials {
        try loadCredentials()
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
        if let envelope = credentials.deviceIdentityEnvelope {
            return try DeviceIdentityStore.identity(from: envelope)
        }
        if let identity = credentials.deviceIdentity {
            let validated = try DeviceIdentityStore.validate(identity)
            credentials.deviceIdentityEnvelope = DeviceIdentityEnvelope(identity: validated)
            credentials.deviceIdentity = nil
            try saveCredentials(credentials)
            return validated
        }

        guard let encoded = try load(key: Self.legacyDeviceIdentityKey) else {
            return nil
        }
        guard let data = encoded.data(using: .utf8) else {
            throw DeviceIdentityError.corruptOrUnsupported
        }
        let decoded: DeviceIdentity
        do {
            decoded = try JSONDecoder().decode(DeviceIdentity.self, from: data)
        } catch {
            throw DeviceIdentityError.corruptOrUnsupported
        }
        let identity = try DeviceIdentityStore.validate(decoded)

        credentials.deviceIdentityEnvelope = DeviceIdentityEnvelope(identity: identity)
        credentials.deviceIdentity = nil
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
        credentials.deviceIdentityEnvelope = DeviceIdentityEnvelope(
            identity: try DeviceIdentityStore.validate(identity)
        )
        credentials.deviceIdentity = nil
        try saveCredentials(credentials)
    }

    func replaceDeviceIdentityAfterCorruption(_ identity: DeviceIdentity) throws {
        let validated = try DeviceIdentityStore.validate(identity)
        do {
            try saveDeviceIdentity(validated)
        } catch is DecodingError {
            try replaceCorruptCredentials(with: validated)
        } catch KeychainError.invalidData {
            try replaceCorruptCredentials(with: validated)
        }
    }

    private func replaceCorruptCredentials(with identity: DeviceIdentity) throws {
        if let rawCredentials = try loadData(key: Self.credentialsKey),
           try loadData(key: Self.corruptCredentialsArchiveKey) == nil {
            try saveData(key: Self.corruptCredentialsArchiveKey, data: rawCredentials)
        }
        cachedCredentials = nil
        try saveCredentials(
            AppCredentials(
                deviceIdentityEnvelope: DeviceIdentityEnvelope(identity: identity)
            )
        )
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
    public func batchUpdate(_ block: (inout AppCredentials) -> Void) throws {
        let current = try loadCredentials()
        _ = try Self.commitUpdate(current: current, persist: saveCredentials, block)
    }

    @discardableResult
    static func commitUpdate(
        current: AppCredentials,
        persist: (AppCredentials) throws -> Void,
        _ mutate: (inout AppCredentials) -> Void
    ) throws -> AppCredentials {
        var candidate = current
        mutate(&candidate)
        try persist(candidate)
        return candidate
    }
}

public enum KeychainError: LocalizedError {
    case invalidData
    case unhandledError(status: OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidData:
            return "The saved ClipSync Keychain data is malformed."
        case .unhandledError(let status):
            let systemMessage = SecCopyErrorMessageString(status, nil) as String?
            return "Keychain operation failed (\(status)): \(systemMessage ?? "Unknown macOS Keychain error")."
        }
    }
}
