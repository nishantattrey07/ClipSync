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
    @Published public var derivedKeys: DerivedKeys?
    @Published public var isConnected = false

    public static let shared = AppState()
    
    private init() {
        checkConfiguration()
    }
    
    public func checkConfiguration() {
        AppLogger.shared.info("checkConfiguration() called", category: .general)
        if KeychainHelper.shared.supabaseURL != nil,
           KeychainHelper.shared.publishableKey != nil,
           let secret = KeychainHelper.shared.clipboardSecret {
            
            AppLogger.shared.info("Keychain credentials found. Validating...", category: .general)
            self.state = .connecting
            
            Task {
                do {
                    try SupabaseManager.shared.initialize()
                    
                    // Validate connection before marking as connected
                    let validation = try await SupabaseManager.shared.validate()
                    guard validation.isFullyValid else {
                        throw NSError(domain: "ValidationFailed", code: 1, userInfo: [NSLocalizedDescriptionKey: "Supabase validation failed. Check DB setup."])
                    }
                    
                    let keys = try KeyDerivation.deriveKeys(from: secret)
                    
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

    public func configure(url: String, key: String, secret: String) async throws {
        self.state = .connecting
        
        // 1. Save to Keychain
        KeychainHelper.shared.supabaseURL = url
        KeychainHelper.shared.publishableKey = key
        KeychainHelper.shared.clipboardSecret = secret
        
        do {
            // 2. Initialize Supabase
            try SupabaseManager.shared.initialize()
            
            // 3. Validate
            let validation = try await SupabaseManager.shared.validate()
            guard validation.isFullyValid else {
                throw NSError(domain: "ValidationFailed", code: 1, userInfo: [NSLocalizedDescriptionKey: "Supabase validation failed. Please check your credentials and database setup."])
            }
            
            // 4. Derive keys
            let keys = try KeyDerivation.deriveKeys(from: secret)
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
        KeychainHelper.shared.supabaseURL = nil
        KeychainHelper.shared.publishableKey = nil
        KeychainHelper.shared.clipboardSecret = nil
        KeychainHelper.shared.cachedDerivedKeys = nil
        
        Preferences.shared.isConfigured = false
        self.derivedKeys = nil
        self.isConnected = false
        self.state = .unconfigured
    }
}
