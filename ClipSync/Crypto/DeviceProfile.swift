import Foundation

public struct DeviceProfile: Codable, Equatable {
    public static let currentVersion: Int16 = 1
    public static let currentProtocolVersion = 1

    public let ownerName: String
    public let platform: String
    public let appVersion: String
    public let protocolVersion: Int

    public static func current(ownerName: String) -> DeviceProfile {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        return DeviceProfile(
            ownerName: ownerName,
            platform: "macOS",
            appVersion: version,
            protocolVersion: currentProtocolVersion
        )
    }

    public func encrypted(using keys: DerivedKeys) throws -> String {
        let data = try JSONEncoder().encode(normalized())
        return try Encryption.encrypt(data, using: keys.encryptionKey).base64EncodedString()
    }

    public static func decrypt(_ ciphertext: String, using keys: DerivedKeys) throws -> DeviceProfile {
        guard let data = Data(base64Encoded: ciphertext) else {
            throw CryptoError.invalidString
        }
        let plaintext = try Encryption.decrypt(data, using: keys.encryptionKey)
        let profile = try JSONDecoder().decode(DeviceProfile.self, from: plaintext)
        return try profile.normalized()
    }

    private func normalized() throws -> DeviceProfile {
        DeviceProfile(
            ownerName: try DeviceNamePolicy.validate(ownerName),
            platform: platform,
            appVersion: appVersion,
            protocolVersion: protocolVersion
        )
    }
}
