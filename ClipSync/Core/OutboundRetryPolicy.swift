import Foundation

enum OutboundRetryPolicy {
    static func delay(forAttempt attempt: Int) -> TimeInterval {
        let exponent = min(max(attempt - 1, 0), 8)
        return min(300, 2 * pow(2, Double(exponent)))
    }

    static func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if error is ClipboardRepositoryError || error is OutboundQueueError { return false }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let terminalCodes: Set<Int> = [
                NSURLErrorBadURL,
                NSURLErrorUnsupportedURL,
                NSURLErrorUserAuthenticationRequired,
                NSURLErrorServerCertificateHasBadDate,
                NSURLErrorServerCertificateUntrusted,
                NSURLErrorServerCertificateHasUnknownRoot,
                NSURLErrorServerCertificateNotYetValid,
                NSURLErrorClientCertificateRejected,
                NSURLErrorClientCertificateRequired
            ]
            return !terminalCodes.contains(nsError.code)
        }

        let message = String(describing: error).lowercased()
        let terminalMarkers = [
            "22023", "23505", "42501", "invalid channel", "invalid device",
            "credential rejected", "uuid collision", "does not match this clipboard item",
            "unknown clipboard insert result"
        ]
        return !terminalMarkers.contains(where: message.contains)
    }
}

enum OutboundQueueError: LocalizedError {
    case channelChanged
    case persistenceFailed

    var errorDescription: String? {
        switch self {
        case .channelChanged:
            return "This upload was queued for a different clipboard channel. Send it manually to rebind it."
        case .persistenceFailed:
            return "ClipSync could not durably save the outbound upload state."
        }
    }
}
