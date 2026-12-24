import Foundation
import Supabase

/// A project address and key, with the client that uses them.
struct SupabaseConnection {
    let url: URL
    let key: String
    let client: SupabaseClient

    init(urlString: String, key: String) throws {
        guard let url = URL(string: urlString),
              let host = url.host, !host.isEmpty,
              url.scheme == "https" || url.scheme == "http",
              !key.isEmpty else {
            throw SupabaseError.invalidCredentials
        }
        self.url = url
        self.key = key
        client = SupabaseClient(
            supabaseURL: url,
            supabaseKey: key,
            options: SupabaseClientOptions(
                auth: SupabaseClientOptions.AuthOptions(
                    // ClipSync is accountless, so there is never a session to keep. The SDK's
                    // default storage would query the Keychain on every Realtime heartbeat.
                    storage: InMemoryAuthStorage(),
                    emitLocalSessionAsInitialSession: true
                )
            )
        )
    }
}

public final class SupabaseManager {
    public static let shared = SupabaseManager()

    // Access is already serialized by @MainActor (SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor).
    // A previous DispatchQueue.sync wrapper here caused a main-thread deadlock.
    private(set) var connection: SupabaseConnection?

    public var client: SupabaseClient? { connection?.client }

    private init() {}

    /// Uses the saved credentials, keeping the current client when they have not changed.
    @discardableResult
    func initialize() throws -> SupabaseConnection {
        let credentials = try KeychainHelper.shared.readCredentials()
        guard let url = credentials.supabaseURL, let key = credentials.publishableKey else {
            throw SupabaseError.missingCredentials
        }
        if let connection, connection.url.absoluteString == url, connection.key == key {
            return connection
        }
        let connection = try SupabaseConnection(urlString: url, key: key)
        self.connection = connection
        return connection
    }

    func activate(_ connection: SupabaseConnection) {
        self.connection = connection
    }

    func deactivate() {
        connection = nil
    }

    /// Checks everything ClipSync needs without changing any saved or shared state.
    @MainActor
    func validate(_ connection: SupabaseConnection) async -> ValidationResult {
        var result = ValidationResult()
        let client = connection.client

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
            result.functions = .ok
        } catch {
            AppLogger.shared.error("Supabase validation RPC check failed", category: .network, error: error)
            result.functions = .failure(error)
            // The remaining checks would only repeat the same answer.
            return result
        }

        do {
            _ = try await client.storage.from("clipboard-images").list()
            result.storage = .ok
        } catch {
            AppLogger.shared.error("Supabase validation storage check failed", category: .network, error: error)
            result.storage = .failure(error)
        }

        let session = SupabaseRealtimeSession(connection: connection, channelId: nil)
        do {
            try await session.open()
            result.realtime = .ok
        } catch {
            AppLogger.shared.error("Supabase validation realtime check failed", category: .network, error: error)
            // The SDK reports every Realtime problem the same way, so it is never definite.
            result.realtime = .unknown(error.localizedDescription)
        }
        session.close()

        AppLogger.shared.info("Supabase validation result: \(result.failureDescription)", category: .network)
        return result
    }

    struct ValidationResult {
        enum Check: Equatable {
            case ok
            /// The server gave a clear answer that needs the user's attention.
            case failed(String)
            /// No clear answer, such as a network problem. Trying again may succeed.
            case unknown(String)

            static func failure(_ error: Error) -> Check {
                SupabaseFailure.isDefinite(error)
                    ? .failed(error.localizedDescription)
                    : .unknown(error.localizedDescription)
            }
        }

        var functions = Check.unknown("not checked")
        var storage = Check.unknown("not checked")
        var realtime = Check.unknown("not checked")

        private var checks: [(name: String, check: Check)] {
            [("database functions", functions), ("image storage", storage), ("Realtime", realtime)]
        }

        var isFullyValid: Bool { checks.allSatisfy { $0.check == .ok } }

        var definiteFailure: String? {
            let failures = checks.compactMap { entry -> String? in
                guard case .failed(let message) = entry.check else { return nil }
                return "\(entry.name): \(message)"
            }
            return failures.isEmpty ? nil : failures.joined(separator: ", ")
        }

        var failureDescription: String {
            let failures = checks.compactMap { entry -> String? in
                switch entry.check {
                case .ok: nil
                case .failed(let message), .unknown(let message): "\(entry.name): \(message)"
                }
            }
            return failures.isEmpty ? "all checks passed" : failures.joined(separator: ", ")
        }
    }
}

/// Separates answers that need the user from problems that may pass by themselves.
enum SupabaseFailure {
    static func isDefinite(_ error: Error) -> Bool {
        switch error {
        case let error as PostgrestError:
            // PGRST002 (schema cache still loading) is temporary and is deliberately absent.
            let codes: Set<String> = ["PGRST202", "PGRST301", "42501", "42883", "42P01", "22023", "23505"]
            return error.code.map(codes.contains) ?? false || isRejectedKey(error.message)
        case let error as StorageError:
            return error.statusCode == "401" || error.statusCode == "403"
                || isRejectedKey(error.message)
                || error.message.localizedCaseInsensitiveContains("bucket not found")
        case let error as HTTPError:
            return error.response.statusCode == 401
        case is DeviceNamePolicyError, is DeviceIdentityError, is ClipboardRepositoryError,
             is CryptoError, is KeychainError, is SupabaseError:
            return true
        default:
            return false
        }
    }

    /// A row whose image no longer exists. A missing bucket is a setup problem instead.
    static func isMissingObject(_ error: Error) -> Bool {
        guard let error = error as? StorageError, error.statusCode == "404" else { return false }
        return error.message.localizedCaseInsensitiveContains("object not found")
    }

    /// The kind of error without its message, which can contain request data.
    static func logDescription(_ error: Error) -> String {
        switch error {
        case let error as PostgrestError: "PostgrestError \(error.code ?? "without code")"
        case let error as StorageError: "StorageError \(error.statusCode ?? "without code")"
        case let error as HTTPError: "HTTPError \(error.response.statusCode)"
        case let error as URLError: "URLError \(error.code.rawValue)"
        default: String(describing: type(of: error))
        }
    }

    private static func isRejectedKey(_ message: String) -> Bool {
        ["invalid api key", "no api key", "invalid jwt"].contains {
            message.localizedCaseInsensitiveContains($0)
        }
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

public enum SupabaseError: LocalizedError {
    case missingCredentials
    case invalidCredentials
    case notInitialized

    public var errorDescription: String? {
        switch self {
        case .missingCredentials: return "The Supabase connection details are missing."
        case .invalidCredentials: return "Enter a full project URL, such as https://project.supabase.co, and its key."
        case .notInitialized: return "ClipSync is not connected to a Supabase project."
        }
    }
}
