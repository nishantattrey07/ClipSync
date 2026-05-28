import SwiftUI

public struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    
    public var body: some View {
        let url = KeychainHelper.shared.supabaseURL ?? "Not configured"
        let pubKey = KeychainHelper.shared.publishableKey != nil ? "••••••••••••••••" : "Not configured"
        let secKey = KeychainHelper.shared.clipboardSecret != nil ? "••••••••••••••••" : "Not configured"
        
        VStack(spacing: 20) {
            Image(systemName: "gear")
                .font(.system(size: 48))
                .foregroundColor(.accentColor)
                .padding(.top)
            
            Text("ClipSync Settings")
                .font(.largeTitle)
                .fontWeight(.bold)
            
            VStack(alignment: .leading, spacing: 10) {
                Text("Account Details")
                    .font(.headline)
                
                Text("Supabase URL: \(url)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                
                Text("Publishable Key: \(pubKey)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                
                Text("E2E Secret: \(secKey)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .padding()
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(10)
            
            VStack(alignment: .leading, spacing: 10) {
                Text("Preferences")
                    .font(.headline)
                
                Toggle("Auto-sync copied items to cloud", isOn: Binding(
                    get: { Preferences.shared.autoSyncEnabled },
                    set: { Preferences.shared.autoSyncEnabled = $0 }
                ))
            }
            .padding()
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(10)
            
            Spacer()
            
            Button(role: .destructive) {
                appState.reset()
            } label: {
                Text("Disconnect & Reset")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .padding(.bottom)
        }
        .padding()
        .frame(width: 400, height: 400)
    }
}
