import SwiftUI

public struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var syncEngine = AppDependencies.shared.syncEngine
    
    public var body: some View {
        let url = KeychainHelper.shared.supabaseURL ?? "Not configured"
        let pubKey = KeychainHelper.shared.publishableKey != nil ? "••••••••••••••••" : "Not configured"
        let secKey = KeychainHelper.shared.clipboardSecret != nil ? "••••••••••••••••" : "Not configured"
        
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "gear")
                    .font(.system(size: 40))
                    .foregroundColor(.accentColor)
                    .padding(.top, 12)
                
                Text("ClipSync Settings")
                    .font(.title2)
                    .fontWeight(.bold)
                
                // Connection Status Card
                connectionStatusCard
                
                // Account Details Card
                VStack(alignment: .leading, spacing: 8) {
                    Text("Account Details")
                        .font(.headline)
                    
                    HStack {
                        Text("Supabase URL:")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(url)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    
                    HStack {
                        Text("Publishable Key:")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(pubKey)
                            .font(.subheadline)
                            .foregroundColor(.primary)
                    }
                    
                    HStack {
                        Text("E2E Secret:")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(secKey)
                            .font(.subheadline)
                            .foregroundColor(.primary)
                    }
                }
                .padding()
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(10)
                
                // Preferences Card
                VStack(alignment: .leading, spacing: 8) {
                    Text("Preferences")
                        .font(.headline)
                    
                    Toggle("Auto-sync copied items to cloud", isOn: Binding(
                        get: { Preferences.shared.autoSyncEnabled },
                        set: { Preferences.shared.autoSyncEnabled = $0 }
                    ))
                    .toggleStyle(.switch)
                    
                    Text("When enabled, all copied items will be automatically uploaded.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(10)
                
                Spacer().frame(height: 8)
                
                // Disconnect Button
                Button(role: .destructive) {
                    appState.reset()
                } label: {
                    Text("Disconnect & Reset")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
            }
            .padding()
        }
    }
    
    @ViewBuilder
    private var connectionStatusCard: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(connectionColor)
                .frame(width: 10, height: 10)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(connectionTitle)
                    .font(.subheadline)
                    .fontWeight(.medium)
                if let detail = connectionDetail {
                    Text(detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            
            Spacer()
            
            if connectionShowsRetry {
                Button("Retry") {
                    syncEngine.stop()
                    syncEngine.syncStatus = .idle
                    appState.checkConfiguration()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding()
        .background(connectionColor.opacity(0.08))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(connectionColor.opacity(0.3), lineWidth: 1)
        )
    }
    
    private var connectionColor: Color {
        switch appState.state {
        case .configured:
            if case .error = syncEngine.syncStatus { return .orange }
            return .green
        case .connecting: return .blue
        case .error: return .red
        case .unconfigured: return .secondary
        }
    }
    
    private var connectionTitle: String {
        switch appState.state {
        case .configured:
            if case .error(let msg) = syncEngine.syncStatus { return "Sync Error: \(msg)" }
            return "Connected & Ready"
        case .connecting: return "Connecting..."
        case .error(let msg): return "Error: \(msg)"
        case .unconfigured: return "Not Configured"
        }
    }
    
    private var connectionDetail: String? {
        switch appState.state {
        case .configured:
            if case .error = syncEngine.syncStatus { return "The connection is active but a sync operation failed." }
            return "Supabase connection is active."
        case .connecting: return "Establishing connection..."
        case .error: return "Check your credentials and network connection."
        case .unconfigured: return "Go to Home to set up your Supabase connection."
        }
    }
    
    private var connectionShowsRetry: Bool {
        if case .error = appState.state { return true }
        if case .error = syncEngine.syncStatus { return true }
        return false
    }
}
