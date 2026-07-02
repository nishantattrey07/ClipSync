import CryptoKit
import XCTest
@testable import ClipSync

final class EncryptionTests: XCTestCase {
    func testV1AESGCMCompatibilityVector() throws {
        let key = SymmetricKey(data: Data((0..<32).map(UInt8.init)))
        let nonce = try AES.GCM.Nonce(data: Data((0..<12).map(UInt8.init)))
        let plaintext = Data("ClipSync protocol V1".utf8)

        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
        let combined = try XCTUnwrap(sealed.combined)

        XCTAssertEqual(
            combined.hex,
            "000102030405060708090a0b046ebf6b969cac78ad31e5e4c5861b02eff6d105807cd403f98eb8c10a522da0ac2d80e5"
        )
        XCTAssertEqual(
            combined.base64EncodedString(),
            "AAECAwQFBgcICQoLBG6/a5acrHitMeXkxYYbAu/20QWAfNQD+Y64wQpSLaCsLYDl"
        )
        XCTAssertEqual(try Encryption.decrypt(combined, using: key), plaintext)
    }

    func testV1HMACCompatibilityVector() {
        let key = SymmetricKey(data: Data((0..<32).map(UInt8.init)))
        let plaintext = Data("ClipSync protocol V1".utf8)

        XCTAssertEqual(
            Encryption.contentHash(plaintext, using: key),
            "b30631474d5f4d2599f1f80992cebc0e5acef6c789cf10c382a1dac8e5d88d97"
        )
    }

    func testRoundTripSupportsEmptyAndUnicodePayloads() throws {
        let key = SymmetricKey(size: .bits256)
        for plaintext in [Data(), Data("ClipSync 🔐\nहिन्दी".utf8)] {
            let encrypted = try Encryption.encrypt(plaintext, using: key)
            XCTAssertEqual(try Encryption.decrypt(encrypted, using: key), plaintext)
        }
    }

    func testWrongKeyTamperingAndTruncationAreRejected() throws {
        let key = SymmetricKey(size: .bits256)
        let encrypted = try Encryption.encrypt(Data("authenticated".utf8), using: key)

        XCTAssertThrowsError(
            try Encryption.decrypt(encrypted, using: SymmetricKey(size: .bits256))
        )

        var tampered = encrypted
        tampered[tampered.index(before: tampered.endIndex)] ^= 0x01
        XCTAssertThrowsError(try Encryption.decrypt(tampered, using: key))
        XCTAssertThrowsError(try Encryption.decrypt(Data(encrypted.prefix(27)), using: key))
    }

    func testFreshEncryptionsUseDifferentNonces() throws {
        let key = SymmetricKey(size: .bits256)
        let plaintext = Data("same plaintext".utf8)

        let first = try Encryption.encrypt(plaintext, using: key)
        let second = try Encryption.encrypt(plaintext, using: key)

        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(first.prefix(12), second.prefix(12))
    }
}

private extension Data {
    var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
