import Foundation

public nonisolated enum ClipboardItemKind: Equatable, Sendable {
    case text
    case image
    case unknown(String)

    public init(persistedValue: String) {
        switch persistedValue {
        case "text":
            self = .text
        case "image":
            self = .image
        default:
            self = .unknown(persistedValue)
        }
    }

    public var persistedValue: String {
        switch self {
        case .text:
            return "text"
        case .image:
            return "image"
        case .unknown(let value):
            return value
        }
    }
}

public nonisolated enum OutboundSyncState: Equatable, Sendable {
    case local
    case pending
    case uploading
    case retryWaiting
    case synced
    case terminalFailure
    case legacySyncing
    case legacyFailed
    case unknown(String)

    public init(persistedValue: String) {
        switch persistedValue {
        case "local":
            self = .local
        case "pending":
            self = .pending
        case "uploading":
            self = .uploading
        case "retryWaiting":
            self = .retryWaiting
        case "synced":
            self = .synced
        case "terminalFailure":
            self = .terminalFailure
        case "syncing":
            self = .legacySyncing
        case "failed":
            self = .legacyFailed
        default:
            self = .unknown(persistedValue)
        }
    }

    public var persistedValue: String {
        switch self {
        case .local:
            return "local"
        case .pending:
            return "pending"
        case .uploading:
            return "uploading"
        case .retryWaiting:
            return "retryWaiting"
        case .synced:
            return "synced"
        case .terminalFailure:
            return "terminalFailure"
        case .legacySyncing:
            return "syncing"
        case .legacyFailed:
            return "failed"
        case .unknown(let value):
            return value
        }
    }
}

public nonisolated enum OutboundSyncTransition: Equatable, Sendable {
    case cancel
    case queueManual
    case queueAutomatic
    case beginUpload
    case uploadSucceeded
    case scheduleRetry(message: String, retryAt: Date)
    case failTerminal(message: String)

    var name: String {
        switch self {
        case .cancel: return "cancel"
        case .queueManual: return "queueManual"
        case .queueAutomatic: return "queueAutomatic"
        case .beginUpload: return "beginUpload"
        case .uploadSucceeded: return "uploadSucceeded"
        case .scheduleRetry: return "scheduleRetry"
        case .failTerminal: return "failTerminal"
        }
    }
}

public nonisolated enum OutboundSyncTransitionError: LocalizedError, Equatable {
    case illegalTransition(from: OutboundSyncState, event: String)

    public var errorDescription: String? {
        switch self {
        case .illegalTransition(let from, let event):
            return "Illegal outbound sync transition from \(from.persistedValue) via \(event)."
        }
    }
}

public nonisolated enum OutboundQueueStateMachine {
    public static func recoveredState(from state: OutboundSyncState) -> OutboundSyncState? {
        switch state {
        case .legacySyncing, .uploading:
            return .pending
        case .legacyFailed:
            return .terminalFailure
        default:
            return nil
        }
    }

    public static func isEligible(
        state: OutboundSyncState,
        nextRetryAt: Date?,
        requestedAutomatically: Bool,
        autoSyncEnabled: Bool,
        now: Date
    ) -> Bool {
        guard !requestedAutomatically || autoSyncEnabled else { return false }
        switch state {
        case .pending:
            return true
        case .retryWaiting:
            return nextRetryAt == nil || nextRetryAt! <= now
        default:
            return false
        }
    }

    static func nextState(
        from current: OutboundSyncState,
        via transition: OutboundSyncTransition
    ) -> OutboundSyncState? {
        switch transition {
        case .cancel:
            return current == .synced ? nil : .local

        case .queueManual:
            switch current {
            case .local, .pending, .retryWaiting, .terminalFailure,
                 .legacySyncing, .legacyFailed, .unknown:
                return .pending
            case .uploading, .synced:
                return nil
            }

        case .queueAutomatic:
            switch current {
            case .local, .pending, .retryWaiting, .terminalFailure:
                return .pending
            default:
                return nil
            }

        case .beginUpload:
            switch current {
            case .pending, .retryWaiting:
                return .uploading
            default:
                return nil
            }

        case .uploadSucceeded:
            return current == .uploading ? .synced : nil

        case .scheduleRetry:
            switch current {
            case .pending, .retryWaiting, .uploading:
                return .retryWaiting
            default:
                return nil
            }

        case .failTerminal:
            switch current {
            case .pending, .retryWaiting, .uploading:
                return .terminalFailure
            default:
                return nil
            }
        }
    }
}
