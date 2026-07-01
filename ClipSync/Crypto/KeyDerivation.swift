import Foundation
import CryptoKit
import Argon2Swift

public struct DerivedKeys {
    public let channelId: String        // 64 hex chars
    public let encryptionKey: SymmetricKey  // 256-bit
    public let hmacKey: SymmetricKey        // 256-bit
}

public enum CryptoError: Error {
    case invalidString
    case encryptionFailed
    case decryptionFailed
}

enum KeyDerivationContractV1 {
    static let argonIterations = 3
    static let argonMemoryKiB = 65_536
    static let argonParallelism = 1
    static let outputByteCount = 32
    static let deterministicSaltByteCount = 16
    static let hkdfSalt = "clipsync-v1"
    static let channelInfo = "channel-id"
    static let encryptionInfo = "encryption"
    static let hmacInfo = "content-hmac"
}

public final class KeyDerivation {
    /// Derives all keys from a user passphrase.
    /// This is an expensive operation (~1-2s) — call once on setup, cache result.
    public static func deriveKeys(from secret: String) throws -> DerivedKeys {
        guard let secretData = secret.data(using: .utf8) else {
            throw CryptoError.invalidString
        }
        
        // SECURITY NOTE: The salt is intentionally derived deterministically from the secret.
        // This is a deliberate design tradeoff: ClipSync needs multiple devices with the same
        // passphrase to derive identical keys (channelId, encryptionKey, hmacKey) without
        // any out-of-band salt exchange. A random salt would require a separate key-exchange
        // protocol. The tradeoff is that users with identical passphrases will share a channel.
        // Mitigations: Argon2id with t=3, m=64MB makes brute-force expensive even without
        // a random salt. Users should choose strong, unique passphrases.
        
        // 1. Deterministic salt = SHA-256(secret)[0..15]
        let secretHash = SHA256.hash(data: secretData)
        let saltData = Data(secretHash.prefix(KeyDerivationContractV1.deterministicSaltByteCount))
        let salt = Salt(bytes: saltData)
        
        // 2. master_key = Argon2id(secret, salt, t=3, m=64MB, p=1, len=32)
        // Argon2Swift requires Data for password and salt parameters.
        let result = try Argon2Swift.hashPasswordBytes(
            password: secretData,
            salt: salt,
            iterations: KeyDerivationContractV1.argonIterations,
            memory: KeyDerivationContractV1.argonMemoryKiB,
            parallelism: KeyDerivationContractV1.argonParallelism,
            length: KeyDerivationContractV1.outputByteCount,
            type: .id
        )
        let masterKeyData = result.hashData()
        
        // Prepare info strings for HKDF
        guard let channelIdInfo = KeyDerivationContractV1.channelInfo.data(using: .utf8),
              let encInfo = KeyDerivationContractV1.encryptionInfo.data(using: .utf8),
              let hmacInfo = KeyDerivationContractV1.hmacInfo.data(using: .utf8),
              let hkdfSalt = KeyDerivationContractV1.hkdfSalt.data(using: .utf8) else {
            throw CryptoError.invalidString
        }
        
        let masterSymmetricKey = SymmetricKey(data: masterKeyData)
        
        // 3. channel_id = Hex(HKDF(master_key, salt="clipsync-v1", info="channel-id", 32))
        let channelIdKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterSymmetricKey,
            salt: hkdfSalt,
            info: channelIdInfo,
            outputByteCount: KeyDerivationContractV1.outputByteCount
        )
        let channelId = channelIdKey.withUnsafeBytes { Array($0) }.map { String(format: "%02x", $0) }.joined()
        
        // 4. enc_key = HKDF(master_key, salt="clipsync-v1", info="encryption", 32)
        let encryptionKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterSymmetricKey,
            salt: hkdfSalt,
            info: encInfo,
            outputByteCount: KeyDerivationContractV1.outputByteCount
        )
        
        // 5. hmac_key = HKDF(master_key, salt="clipsync-v1", info="content-hmac", 32)
        let hmacKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterSymmetricKey,
            salt: hkdfSalt,
            info: hmacInfo,
            outputByteCount: KeyDerivationContractV1.outputByteCount
        )
        
        return DerivedKeys(
            channelId: channelId,
            encryptionKey: encryptionKey,
            hmacKey: hmacKey
        )
    }
}
