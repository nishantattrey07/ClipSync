import Foundation
import Combine

@MainActor
public final class AppState: ObservableObject {
    public enum State: Equatable {
        case unconfigured
        case configured
        case connecting
        case error(String)
    }

    @Published public var state: State = .unconfigured
    private var configurationTask: Task<Void, Never>?
    @Published public var derivedKeys: DerivedKeys?
    @Published public var isConnected = false

    public static let shared = AppState()
    
    private init() {
        guard !RuntimeEnvironment.isRunningTests else { return }
        checkConfiguration()
    }
    
    public func checkConfiguration() {
        AppLogger.shared.info("checkConfiguration() called", category: .general)
        if KeychainHelper.shared.supabaseURL != nil,
           KeychainHelper.shared.publishableKey != nil,
           let secret = KeychainHelper.shared.clipboardSecret {
            
            AppLogger.shared.info("Keychain credentials found. Validating...", category: .general)
            self.state = .connecting
            
            configurationTask?.cancel()
            configurationTask = Task {
                do {
                    try SupabaseManager.shared.initialize()
                    guard !Task.isCancelled else { return }
                    
                    // Validate connection before marking as connected
                    let validation = try await SupabaseManager.shared.validate()
                    guard !Task.isCancelled else { return }
                    guard validation.isFullyValid else {
                        throw NSError(
                            domain: "ValidationFailed",
                            code: 1,
                            userInfo: [
                                NSLocalizedDescriptionKey: "Supabase validation failed: \(validation.failureDescription)."
                            ]
                        )
                    }
                    
                    let keys = try KeyDerivation.deriveKeys(from: secret)
                    DeviceDirectoryStore.shared.configure(keys: keys)
                    try await DeviceDirectoryStore.shared.registerCurrentDevice(
                        ownerName: Preferences.shared.deviceName
                    )
                    try await DeviceDirectoryStore.shared.refresh()

                    self.derivedKeys = keys
                    self.state = .configured
                    self.isConnected = true
                    AppLogger.shared.info("Successfully configured and connected.", category: .general)
                } catch {
                    AppLogger.shared.error("Error during initialization", category: .general, error: error)
                    self.state = .error("Failed to connect: \(error.localizedDescription)")
                    self.isConnected = false
                }
            }
        } else {
            AppLogger.shared.info("Keychain credentials missing.", category: .general)
            self.state = .unconfigured
            self.isConnected = false
        }
    }

    public func configure(url: String, key: String, secret: String, deviceName: String) async throws {
        self.state = .connecting
        
        // 1. Save to Keychain in a single read/write cycle
        KeychainHelper.shared.batchUpdate { credentials in
            credentials.supabaseURL = url
            credentials.publishableKey = key
            credentials.clipboardSecret = secret
        }
        
        do {
            // 2. Initialize Supabase
            try SupabaseManager.shared.initialize()
            
            // 3. Validate
            let validation = try await SupabaseManager.shared.validate()
            guard validation.isFullyValid else {
                throw NSError(
                    domain: "ValidationFailed",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Supabase validation failed: \(validation.failureDescription)."
                    ]
                )
            }
            
            // 4. Derive keys
            let keys = try KeyDerivation.deriveKeys(from: secret)
            let cleanName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanName.isEmpty else { throw DeviceDirectoryError.emptyName }
            DeviceDirectoryStore.shared.configure(keys: keys)
            try await DeviceDirectoryStore.shared.registerCurrentDevice(ownerName: cleanName)
            try await DeviceDirectoryStore.shared.refresh()
            self.derivedKeys = keys
            
            self.state = .configured
            self.isConnected = true
            Preferences.shared.isConfigured = true
            
        } catch {
            self.state = .error(error.localizedDescription)
            throw error
        }
    }

    public func reset() {
        configurationTask?.cancel()
        configurationTask = nil
        KeychainHelper.shared.batchUpdate { credentials in
            credentials.supabaseURL = nil
            credentials.publishableKey = nil
            credentials.clipboardSecret = nil
            credentials.cachedDerivedKeys = nil
        }
        
        Preferences.shared.isConfigured = false
        DeviceDirectoryStore.shared.resetConnection()
        self.derivedKeys = nil
        self.isConnected = false
        self.state = .unconfigured
    }
}
