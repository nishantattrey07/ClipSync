import SwiftUI

enum ConnectionPresentation: Equatable {
    case notConfigured
    case validating
    case connecting
    case live
    case reconnecting(attempt: Int)
    case degraded(String)
    case actionRequired(String)
    case configurationError(String)

    @MainActor
    static func resolve(
        configuration: AppState.State,
        realtime: RealtimeConnectionState,
        sync: SyncEngine.SyncStatus
    ) -> ConnectionPresentation {
        switch configuration {
        case .unconfigured:
            return .notConfigured
        case .connecting:
            return .validating
        case .error(let message):
            return .configurationError(message)
        case .configured:
            break
        }

        switch realtime {
        case .idle, .connecting:
            return .connecting
        case .reconnecting(let attempt):
            return .reconnecting(attempt: attempt)
        case .actionRequired(let message):
            return .actionRequired(message)
        case .live:
            if case .error(let message) = sync { return .degraded(message) }
            return .live
        }
    }

    var title: String {
        switch self {
        case .notConfigured: return "Not Configured"
        case .validating: return "Validating Configuration"
        case .connecting: return "Connecting to Realtime"
        case .live: return "Live"
        case .reconnecting: return "Reconnecting"
        case .degraded: return "Live with Sync Error"
        case .actionRequired: return "Connection Needs Attention"
        case .configurationError: return "Configuration Error"
        }
    }

    var detail: String {
        switch self {
        case .notConfigured:
            return "Set up a Supabase project to enable Shared sync."
        case .validating:
            return "Checking saved credentials and backend capabilities."
        case .connecting:
            return "Configuration is valid; the live subscription is starting."
        case .live:
            return "Realtime delivery is active."
        case .reconnecting(let attempt):
            return "Live delivery is temporarily unavailable. Reconnect attempt \(attempt) is scheduled."
        case .degraded(let message):
            return "Realtime is active, but one clipboard operation failed: \(message)"
        case .actionRequired(let message), .configurationError(let message):
            return message
        }
    }

    var showsRetry: Bool {
        switch self {
        case .actionRequired, .configurationError: return true
        default: return false
        }
    }

    var isLive: Bool {
        switch self {
        case .live, .degraded: return true
        default: return false
        }
    }
}

public struct StatusIndicator: View {
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var appState: AppState

    private var presentation: ConnectionPresentation {
        .resolve(
            configuration: appState.state,
            realtime: syncEngine.realtimeState,
            sync: syncEngine.syncStatus
        )
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: statusIcon)
                .foregroundColor(statusColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title)
                    .font(.system(size: 12, weight: .medium))
                Text(presentation.detail)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            if presentation.showsRetry {
                Button("Retry", action: retry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(statusColor.opacity(0.08))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(presentation.title). \(presentation.detail)")
    }

    private var statusColor: Color {
        switch presentation {
        case .live: return .green
        case .connecting, .validating: return .blue
        case .reconnecting, .degraded: return .orange
        case .notConfigured: return .secondary
        case .actionRequired, .configurationError: return .red
        }
    }

    private var statusIcon: String {
        switch presentation {
        case .live: return "checkmark.circle.fill"
        case .connecting, .validating: return "arrow.triangle.2.circlepath"
        case .reconnecting: return "wifi.exclamationmark"
        case .degraded: return "exclamationmark.triangle.fill"
        case .notConfigured: return "icloud.slash"
        case .actionRequired, .configurationError: return "xmark.octagon.fill"
        }
    }

    private func retry() {
        syncEngine.stop()
        syncEngine.syncStatus = .idle
        appState.checkConfiguration()
    }
}
