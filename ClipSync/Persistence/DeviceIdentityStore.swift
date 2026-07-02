import Foundation
import Combine
import Security

protocol DeviceIdentityPersistence {
    func loadDeviceIdentity() throws -> DeviceIdentity?
    func saveDeviceIdentity(_ identity: DeviceIdentity) throws
    func replaceDeviceIdentityAfterCorruption(_ identity: DeviceIdentity) throws
}

extension KeychainHelper: DeviceIdentityPersistence {}

public struct DeviceIdentity: Codable, Equatable {
    public let deviceId: UUID
    public let secret: String
}

public struct DeviceIdentityEnvelope: Codable, Equatable {
    public static let currentVersion = 1

    public let version: Int
    public let identity: DeviceIdentity

    public init(version: Int = currentVersion, identity: DeviceIdentity) {
        self.version = version
        self.identity = identity
    }
}

public enum DeviceIdentityRecoveryAction: Equatable {
    case retryKeychainAccess
    case replaceCorruptIdentity
}

@MainActor
public final class DeviceIdentityStore: ObservableObject {
    public static let shared = DeviceIdentityStore()

    @Published public private(set) var identity: DeviceIdentity?
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var recoveryAction: DeviceIdentityRecoveryAction?

    public var deviceId: UUID? { identity?.deviceId }

    private let persistence: any DeviceIdentityPersistence
    private let legacyDeviceId: () -> String?
    private let replacementFactory: () throws -> DeviceIdentity

    private init() {
        persistence = KeychainHelper.shared
        legacyDeviceId = { Preferences.shared.deviceId }
        replacementFactory = Self.makeReplacementIdentity
        if RuntimeEnvironment.isRunningTests {
            identity = DeviceIdentity(
                deviceId: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                secret: String(repeating: "A", count: 43)
            )
            return
        }

        loadIdentity()
    }

    init(
        persistence: any DeviceIdentityPersistence,
        legacyDeviceId: @escaping () -> String? = { nil },
        replacementFactory: (() throws -> DeviceIdentity)? = nil
    ) {
        self.persistence = persistence
        self.legacyDeviceId = legacyDeviceId
        self.replacementFactory = replacementFactory ?? Self.makeReplacementIdentity
        loadIdentity()
    }

    public func requireIdentity() throws -> DeviceIdentity {
        guard let identity else {
            throw DeviceIdentityError.unavailable(
                errorMessage ?? "The permanent device identity is unavailable."
            )
        }
        return identity
    }

    /// Explicit destructive recovery. The unreadable Keychain payload is archived
    /// by the persistence layer before this creates a completely new server device.
    public func createNewIdentityAfterFailure() throws {
        guard identity == nil else { return }
        guard recoveryAction == .replaceCorruptIdentity else {
            throw DeviceIdentityError.unavailable(
                "ClipSync cannot safely create a new identity until Keychain access works. Unlock the login Keychain or allow access, then retry."
            )
        }
        let replacement = try replacementFactory()
        let validatedReplacement = try Self.validate(replacement)
        try persistence.replaceDeviceIdentityAfterCorruption(validatedReplacement)
        identity = validatedReplacement
        errorMessage = nil
        recoveryAction = nil
    }

    /// Retries the original durable load after the user unlocks Keychain or grants access.
    /// Local clipboard capture remains independent while this operation is unavailable.
    public func retryKeychainAccess() throws {
        do {
            identity = try Self.loadOrCreate(
                keychain: persistence,
                legacyDeviceId: legacyDeviceId()
            )
            errorMessage = nil
            recoveryAction = nil
        } catch {
            recordFailure(error)
            throw error
        }
    }

    static func loadOrCreate(
        keychain: DeviceIdentityPersistence,
        legacyDeviceId: String?
    ) throws -> DeviceIdentity {
        if let stored = try keychain.loadDeviceIdentity() {
            return try validate(stored)
        }

        let migratedId = legacyDeviceId.flatMap(UUID.init(uuidString:)) ?? UUID()
        let created = DeviceIdentity(deviceId: migratedId, secret: try generateSecret())
        try keychain.saveDeviceIdentity(created)
        return created
    }

    nonisolated static func validate(_ identity: DeviceIdentity) throws -> DeviceIdentity {
        guard identity.secret.count == 43,
              identity.secret.allSatisfy({
                  $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
              }) else {
            throw DeviceIdentityError.corruptOrUnsupported
        }
        return identity
    }

    nonisolated static func identity(from envelope: DeviceIdentityEnvelope) throws -> DeviceIdentity {
        guard envelope.version == DeviceIdentityEnvelope.currentVersion else {
            throw DeviceIdentityError.unsupportedVersion(envelope.version)
        }
        return try validate(envelope.identity)
    }

    static func makeReplacementIdentity() throws -> DeviceIdentity {
        DeviceIdentity(deviceId: UUID(), secret: try generateSecret())
    }

    static func generateSecret() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw KeychainError.unhandledError(status: status)
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func recoveryAction(for error: Error) -> DeviceIdentityRecoveryAction {
        if error is DecodingError {
            return .replaceCorruptIdentity
        }
        if let keychainError = error as? KeychainError {
            switch keychainError {
            case .invalidData:
                return .replaceCorruptIdentity
            case .unhandledError:
                return .retryKeychainAccess
            }
        }
        if let identityError = error as? DeviceIdentityError {
            switch identityError {
            case .corruptOrUnsupported, .unsupportedVersion:
                return .replaceCorruptIdentity
            case .unavailable:
                return .retryKeychainAccess
            }
        }
        return .retryKeychainAccess
    }

    private func loadIdentity() {
        do {
            identity = try Self.loadOrCreate(
                keychain: persistence,
                legacyDeviceId: legacyDeviceId()
            )
            errorMessage = nil
            recoveryAction = nil
        } catch {
            recordFailure(error)
        }
    }

    private func recordFailure(_ error: Error) {
        identity = nil
        errorMessage = error.localizedDescription
        recoveryAction = Self.recoveryAction(for: error)
        AppLogger.shared.error(
            "Permanent device identity is unavailable; running local-only until recovery",
            category: .general,
            error: error
        )
    }
}

public enum DeviceIdentityError: LocalizedError, Equatable {
    case corruptOrUnsupported
    case unsupportedVersion(Int)
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .corruptOrUnsupported:
            return "The saved device identity is corrupt. ClipSync preserved it and paused cloud access; local clipboard history still works."
        case .unsupportedVersion(let version):
            return "Device identity version \(version) is not supported by this ClipSync build. The saved value was preserved and only cloud access is paused."
        case .unavailable(let message):
            return message
        }
    }
}
