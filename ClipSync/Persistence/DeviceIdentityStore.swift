import Foundation
import Security

protocol DeviceIdentityPersistence {
    func loadDeviceIdentity() throws -> DeviceIdentity?
    func saveDeviceIdentity(_ identity: DeviceIdentity) throws
}

extension KeychainHelper: DeviceIdentityPersistence {}

public struct DeviceIdentity: Codable, Equatable {
    public let deviceId: UUID
    public let secret: String
}

public final class DeviceIdentityStore {
    public static let shared = DeviceIdentityStore()

    public let identity: DeviceIdentity

    public var deviceId: UUID { identity.deviceId }
    public var secret: String { identity.secret }

    private init() {
        if RuntimeEnvironment.isRunningTests {
            identity = DeviceIdentity(
                deviceId: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                secret: String(repeating: "A", count: 43)
            )
            return
        }

        do {
            identity = try Self.loadOrCreate(
                keychain: KeychainHelper.shared,
                legacyDeviceId: Preferences.shared.deviceId
            )
        } catch {
            fatalError("Unable to establish a permanent device identity: \(error.localizedDescription)")
        }
    }

    static func loadOrCreate(
        keychain: DeviceIdentityPersistence,
        legacyDeviceId: String?
    ) throws -> DeviceIdentity {
        if let stored = try keychain.loadDeviceIdentity() {
            return stored
        }

        let migratedId = legacyDeviceId.flatMap(UUID.init(uuidString:)) ?? UUID()
        let created = DeviceIdentity(deviceId: migratedId, secret: try generateSecret())
        try keychain.saveDeviceIdentity(created)
        return created
    }

    private static func generateSecret() throws -> String {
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
}
