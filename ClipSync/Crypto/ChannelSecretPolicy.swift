import Foundation
import Security

enum ChannelSecretAssessment: Equatable {
    case empty
    case tooShort(minimum: Int)
    case generated
    case custom

    var isAccepted: Bool {
        switch self {
        case .generated, .custom: true
        case .empty, .tooShort: false
        }
    }

    var message: String {
        switch self {
        case .empty:
            "Generate a secret or enter the secret from your other device."
        case .tooShort(let minimum):
            "Custom secrets must contain at least \(minimum) characters."
        case .generated:
            "Strong 256-bit generated secret. Keep it private and available to your other devices."
        case .custom:
            "Custom secret accepted. Generated secrets provide stronger protection against guessing."
        }
    }

    var isWarning: Bool {
        self == .custom
    }
}

enum ChannelSecretPolicy {
    static let customMinimumLength = 20
    static let generatedByteCount = 32
    static let generatedCharacterCount = 43

    static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: generatedByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw KeychainError.unhandledError(status: status)
        }
        return Data(bytes).base64URLEncodedString()
    }

    static func assess(_ secret: String) -> ChannelSecretAssessment {
        guard !secret.isEmpty else { return .empty }
        if isGeneratedSecret(secret) { return .generated }
        guard secret.count >= customMinimumLength else {
            return .tooShort(minimum: customMinimumLength)
        }
        return .custom
    }

    static func isGeneratedSecret(_ secret: String) -> Bool {
        guard secret.count == generatedCharacterCount,
              secret.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              let decoded = Data(base64URLEncoded: secret) else {
            return false
        }
        return decoded.count == generatedByteCount
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded value: String) {
        let base64 = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64 + padding)
    }
}
