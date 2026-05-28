import Foundation
import Supabase

public final class SupabaseManager {
    public static let shared = SupabaseManager()
    
    public private(set) var client: SupabaseClient?
    
    private init() {}
    
    public func initialize() throws {
        guard let urlString = KeychainHelper.shared.supabaseURL,
              let url = URL(string: urlString),
              let anonKey = KeychainHelper.shared.publishableKey else {
            throw SupabaseError.missingCredentials
        }
        let options = SupabaseClientOptions(
            auth: SupabaseClientOptions.AuthOptions(
                emitLocalSessionAsInitialSession: true
            )
        )
        self.client = SupabaseClient(
            supabaseURL: url,
            supabaseKey: anonKey,
            options: options
        )
    }
    
    public func validate() async throws -> ValidationResult {
        guard let client = self.client else {
            throw SupabaseError.notInitialized
        }
        
        var result = ValidationResult(
            projectReachable: false,
            rpcsExist: false,
            bucketExists: false,
            realtimeEnabled: false
        )
        
        // 1. Check if we can reach the project by fetching time or just an empty RPC
        do {
            struct PingParams: Encodable {
                let p_channel_id: String
                let p_limit: Int
            }
            _ = try await client.rpc("get_clipboard_items", params: PingParams(p_channel_id: "test", p_limit: 1)).execute()
            result.projectReachable = true
            result.rpcsExist = true
        } catch {
            if let urlError = error as? URLError {
                result.projectReachable = false
            } else {
                result.projectReachable = true // We got an HTTP response, so it's reachable
                // RPC failed, so we leave rpcsExist = false
            }
        }
        
        guard result.projectReachable else {
            return result
        }
        
        // 2. Check if bucket exists
        do {
            _ = try await client.storage.from("clipboard-images").list()
            result.bucketExists = true
        } catch {
            result.bucketExists = false
        }
        
        // 3. Check if realtime is working by making a test subscription
        do {
            let testChannel = client.realtimeV2.channel("public:clipboard_items:test_ping")
            try await testChannel.subscribeWithError()
            result.realtimeEnabled = true
            await testChannel.unsubscribe()
        } catch {
            result.realtimeEnabled = false
        }
        
        return result
    }
    
    public struct ValidationResult {
        public var projectReachable: Bool
        public var rpcsExist: Bool
        public var bucketExists: Bool
        public var realtimeEnabled: Bool
        
        public var isFullyValid: Bool {
            return projectReachable && rpcsExist && bucketExists && realtimeEnabled
        }
    }
}

public enum SupabaseError: Error {
    case missingCredentials
    case notInitialized
}
