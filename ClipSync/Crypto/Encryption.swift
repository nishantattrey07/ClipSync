import Foundation
import CryptoKit

public final class Encryption {
    /// Encrypt data. Returns: nonce (12) ‖ ciphertext ‖ tag (16)
    public nonisolated static func encrypt(_ data: Data, using key: SymmetricKey) throws -> Data {
        let sealedBox = try AES.GCM.seal(data, using: key)
        guard let combined = sealedBox.combined else {
            throw CryptoError.encryptionFailed
        }
        return combined
    }

    /// Decrypt data. Input: nonce (12) ‖ ciphertext ‖ tag (16)
    public nonisolated static func decrypt(_ combined: Data, using key: SymmetricKey) throws -> Data {
        let sealedBox = try AES.GCM.SealedBox(combined: combined)
        let decryptedData = try AES.GCM.open(sealedBox, using: key)
        return decryptedData
    }

    /// Compute content hash for dedup. Deterministic for same content.
    public nonisolated static func contentHash(_ data: Data, using hmacKey: SymmetricKey) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: hmacKey)
        return Data(mac).map { String(format: "%02x", $0) }.joined()
    }
}
