import Foundation

public enum DeviceNamePolicy {
    public static let maximumCodePointCount = 80

    public nonisolated static func validate(_ value: String) throws -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw DeviceNamePolicyError.empty
        }
        guard normalized.unicodeScalars.count <= maximumCodePointCount else {
            throw DeviceNamePolicyError.tooLong(maximum: maximumCodePointCount)
        }
        guard !normalized.unicodeScalars.contains(where: isDisallowed) else {
            throw DeviceNamePolicyError.containsControlCharacter
        }
        return normalized
    }

    public nonisolated static func isValid(_ value: String) -> Bool {
        (try? validate(value)) != nil
    }

    private nonisolated static func isDisallowed(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return value <= 0x1F
            || (0x7F...0x9F).contains(value)
            || value == 0x2028
            || value == 0x2029
    }
}

public enum DeviceNamePolicyError: LocalizedError, Equatable {
    case empty
    case tooLong(maximum: Int)
    case containsControlCharacter

    public var errorDescription: String? {
        switch self {
        case .empty:
            return "Device name cannot be empty."
        case .tooLong(let maximum):
            return "Device name cannot exceed \(maximum) Unicode code points."
        case .containsControlCharacter:
            return "Device name cannot contain line breaks or control characters."
        }
    }
}
