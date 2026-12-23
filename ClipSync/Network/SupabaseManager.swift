import Foundation
import Supabase

public final class SupabaseManager {
    public static let shared = SupabaseManager()
    
    private var storedClient: SupabaseClient?
    
    // Access is already serialized by @MainActor (SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor).
    // A previous DispatchQueue.sync wrapper here caused a main-thread deadlock.
    public var client: SupabaseClient? { storedClient }
    
    private init() {}
    
    public func initialize() throws {
        let credentials = try KeychainHelper.shared.readCredentials()
        guard let urlString = credentials.supabaseURL,
              let url = URL(string: urlString),
              let anonKey = credentials.publishableKey else {
            throw SupabaseError.missingCredentials
        }
        let options = SupabaseClientOptions(
            auth: SupabaseClientOptions.AuthOptions(
                // ClipSync is accountless, so there is never a session to keep. The SDK's
                // default storage would query the Keychain on every Realtime heartbeat.
                storage: InMemoryAuthStorage(),
                emitLocalSessionAsInitialSession: true
            )
        )
        let client = SupabaseClient(
            supabaseURL: url,
            supabaseKey: anonKey,
            options: options
        )
        self.storedClient = client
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
                let p_before_timestamp: String?
                let p_before_id: UUID?
                let p_device_id: UUID?
            }
            let testChannelId = String(repeating: "0", count: 64)
            _ = try await client.rpc(
                "get_clipboard_items_paginated",
                params: PingParams(
                    p_channel_id: testChannelId,
                    p_limit: 1,
                    p_before_timestamp: nil,
                    p_before_id: nil,
                    p_device_id: nil
                )
            ).execute()
            struct CatchUpPingParams: Encodable {
                let p_channel_id: String
                let p_limit: Int
                let p_after_timestamp: String?
                let p_after_id: UUID?
            }
            _ = try await client.rpc(
                "get_clipboard_items_after",
                params: CatchUpPingParams(
                    p_channel_id: testChannelId,
                    p_limit: 1,
                    p_after_timestamp: nil,
                    p_after_id: nil
                )
            ).execute()
            struct DeviceParams: Encodable { let p_channel_id: String }
            _ = try await client.rpc(
                "get_clipboard_devices",
                params: DeviceParams(p_channel_id: testChannelId)
            ).execute()
            result.projectReachable = true
            result.rpcsExist = true
        } catch {
            AppLogger.shared.error("Supabase validation RPC check failed", category: .network, error: error)
            if error is URLError {
                result.projectReachable = false
            } else {
                result.projectReachable = true // We got an HTTP response, so it's reachable
                result.rpcsExist = !Self.isMissingFunctionError(error)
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
            AppLogger.shared.error("Supabase validation storage check failed", category: .network, error: error)
            result.bucketExists = false
        }
        
        // 3. Check if realtime is working by making a test subscription
        do {
            let testChannel = client.realtimeV2.channel("public:clipboard_items:test_ping")
            try await testChannel.subscribeWithError()
            result.realtimeEnabled = true
            await testChannel.unsubscribe()
        } catch {
            AppLogger.shared.error("Supabase validation realtime check failed", category: .network, error: error)
            result.realtimeEnabled = false
        }
        
        AppLogger.shared.info("Supabase validation result: \(result.failureDescription)", category: .network)
        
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
        
        public var failureDescription: String {
            var failures: [String] = []
            if !projectReachable { failures.append("project unreachable") }
            if !rpcsExist { failures.append("RPC missing/inaccessible") }
            if !bucketExists { failures.append("storage bucket missing/inaccessible") }
            if !realtimeEnabled { failures.append("realtime unavailable") }
            return failures.isEmpty ? "all checks passed" : failures.joined(separator: ", ")
        }
    }

    private static func isMissingFunctionError(_ error: Error) -> Bool {
        let description = String(describing: error).lowercased()
        return description.contains("pgrst202")
            || description.contains("could not find the function")
            || description.contains("function public.get_clipboard")
            || description.contains("schema cache")
    }
}

private final class InMemoryAuthStorage: AuthLocalStorage, @unchecked Sendable {
    nonisolated private let lock = NSLock()
    nonisolated(unsafe) private var values: [String: Data] = [:]

    nonisolated init() {}

    nonisolated func store(key: String, value: Data) throws {
        lock.withLock { values[key] = value }
    }

    nonisolated func retrieve(key: String) throws -> Data? {
        lock.withLock { values[key] }
    }

    nonisolated func remove(key: String) throws {
        lock.withLock { values[key] = nil }
    }
}

public enum SupabaseError: Error {
    case missingCredentials
    case notInitialized
}
