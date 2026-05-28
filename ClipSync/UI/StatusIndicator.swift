import SwiftUI

public struct StatusIndicator: View {
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var appState: AppState
    
    private var isError: Bool {
        if !appState.isConnected { return true }
        if case .error = syncEngine.syncStatus { return true }
        return false
    }
    
    private var errorText: String {
        if !appState.isConnected {
            if case .error(let msg) = appState.state {
                return msg
            }
            return "Disconnected from server"
        }
        if case .error(let msg) = syncEngine.syncStatus {
            return msg
        }
        return "Unknown error"
    }
    
    public var body: some View {
        if isError {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text("Sync Error")
                        .font(.headline)
                        .foregroundColor(.red)
                    Spacer()
                    Button("Retry") {
                        // Stop current sync and reset error state
                        syncEngine.stop()
                        syncEngine.syncStatus = .idle
                        // Re-check configuration. AppDelegate's Combine subscription
                        // on appState.$state will automatically call startRemoteSync()
                        // once state transitions to .configured.
                        appState.checkConfiguration()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Text(errorText)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding()
            .background(Color.red.opacity(0.1))
            .cornerRadius(8)
            .padding(.horizontal)
            .padding(.vertical, 8)
        } else {
            HStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                
                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }
    
    private var statusColor: Color {
        switch syncEngine.syncStatus {
        case .idle: return .green
        case .sending, .receiving: return .blue
        case .error: return .red
        }
    }
    
    private var statusText: String {
        switch syncEngine.syncStatus {
        case .idle: return "Connected & Synced"
        case .sending: return "Sending clipboard..."
        case .receiving: return "Receiving item..."
        case .error(let msg): return "Error: \(msg)"
        }
    }
}
