import CryptoKit
import XCTest
@testable import ClipSync

final class ChannelSecretPolicyTests: XCTestCase {
    func testGeneratedSecretHasExpectedEntropyEncoding() throws {
        let first = try ChannelSecretPolicy.generate()
        let second = try ChannelSecretPolicy.generate()

        XCTAssertEqual(first.count, ChannelSecretPolicy.generatedCharacterCount)
        XCTAssertTrue(ChannelSecretPolicy.isGeneratedSecret(first))
        XCTAssertEqual(ChannelSecretPolicy.assess(first), .generated)
        XCTAssertNotEqual(first, second)
    }

    func testCustomSecretValidationAndWarning() {
        XCTAssertEqual(ChannelSecretPolicy.assess(""), .empty)
        XCTAssertEqual(
            ChannelSecretPolicy.assess("too-short"),
            .tooShort(minimum: ChannelSecretPolicy.customMinimumLength)
        )

        let custom = String(repeating: "custom-passphrase-", count: 2)
        let assessment = ChannelSecretPolicy.assess(custom)
        XCTAssertEqual(assessment, .custom)
        XCTAssertTrue(assessment.isAccepted)
        XCTAssertTrue(assessment.isWarning)
        XCTAssertTrue(assessment.message.contains("Generated secrets"))
    }

    func testPredictableAndWhitespaceSecretsAreRejected() {
        XCTAssertFalse(ChannelSecretPolicy.assess(String(repeating: "a", count: 24)).isAccepted)
        XCTAssertFalse(ChannelSecretPolicy.assess("12345678901234567890").isAccepted)
        XCTAssertFalse(ChannelSecretPolicy.assess("  four unrelated words are safer  ").isAccepted)
        XCTAssertTrue(ChannelSecretPolicy.assess("four unrelated words are safer").isAccepted)
    }

    func testAcceptedSecretDerivesCompatibleKeys() throws {
        let secret = "compatible-personal-secret-2026"
        let first = try KeyDerivation.deriveKeys(from: secret)
        let second = try KeyDerivation.deriveKeys(from: secret)

        XCTAssertEqual(first.channelId, second.channelId)
        XCTAssertEqual(keyData(first.encryptionKey), keyData(second.encryptionKey))
        XCTAssertEqual(keyData(first.hmacKey), keyData(second.hmacKey))
    }

    func testExistingShortStoredSecretStillDerivesKeys() throws {
        let keys = try KeyDerivation.deriveKeys(from: "legacy")
        XCTAssertEqual(keys.channelId.count, 64)
    }

    func testV1KeyDerivationCompatibilityVector() throws {
        let keys = try KeyDerivation.deriveKeys(from: "clipsync-compatibility-vector-v1")
        XCTAssertEqual(
            keys.channelId,
            "c595945283c8bbddd32648265a8e35769328fcad77587509fb67c61ee20f511a"
        )
        XCTAssertEqual(
            hex(keyData(keys.encryptionKey)),
            "85b8b1eafb86f7e1f3be30765c3ae5ac113b38b9d9d3711afa7de8f7b9e7c435"
        )
        XCTAssertEqual(
            hex(keyData(keys.hmacKey)),
            "20ca5090bef9a97372413f9e1d0cb22020aee7714a3c4f4ff62e1ab2694d7f6a"
        )
    }

    private func keyData(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { bytes in
            Data(bytes)
        }
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
