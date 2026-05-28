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
        print("[AppState] checkConfiguration() called")
        if let url = KeychainHelper.shared.supabaseURL,
           let key = KeychainHelper.shared.publishableKey,
           let secret = KeychainHelper.shared.clipboardSecret {
            
            print("[AppState] Keychain credentials found. Validating...")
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
                    
                    await MainActor.run {
                        self.derivedKeys = keys
                        self.state = .configured
                        self.isConnected = true
                        print("[AppState] Successfully configured and connected.")
                    }
                } catch {
                    print("[AppState] Error during initialization: \(error.localizedDescription)")
                    await MainActor.run {
                        self.state = .error("Failed to connect: \(error.localizedDescription)")
                        self.isConnected = false
                    }
                }
            }
        } else {
            print("[AppState] Keychain credentials missing.")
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
