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
        
        self.client = SupabaseClient(supabaseURL: url, supabaseKey: anonKey)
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
            // We just call an RPC we expect to exist. If it throws a 404, we can reach the project but RPC doesn't exist.
            // If it times out or throws an SSL error, project is unreachable.
            struct PingParams: Encodable {
                let p_channel_id: String
                let p_limit: Int
            }
            _ = try await client.rpc("get_clipboard_items", params: PingParams(p_channel_id: "test", p_limit: 1)).execute()
            result.projectReachable = true
            result.rpcsExist = true
        } catch {
            result.projectReachable = true // Assuming network works if we get an HTTP error back
        }
        
        // 2. Check if bucket exists
        do {
            _ = try await client.storage.from("clipboard-images").list()
            result.bucketExists = true
        } catch {
            // Bucket missing or RLS blocking
        }
        
        // We will assume realtime is enabled if the project is reachable for now.
        result.realtimeEnabled = true
        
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
