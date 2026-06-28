import SwiftUI

public struct SetupView: View {
    @ObservedObject var appState: AppState
    
    @State private var projectURL = ""
    @State private var publishableKey = ""
    @State private var clipboardSecret = ""
    @State private var deviceName = Preferences.shared.deviceName
    @State private var isConnecting = false
    @State private var errorMessage: String? = nil
    
    public init(appState: AppState) {
        self.appState = appState
    }
    
    public var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard")
                .resizable()
                .scaledToFit()
                .frame(width: 60, height: 60)
                .foregroundColor(.blue)
            
            Text("Welcome to ClipSync")
                .font(.title2)
                .fontWeight(.bold)
            
            Text("Enter your Supabase credentials to connect.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            
            VStack(alignment: .leading, spacing: 12) {
                TextField("Supabase Project URL", text: $projectURL)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                
                SecureField("Anon/Publishable Key", text: $publishableKey)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                
                SecureField("E2E Encryption Secret", text: $clipboardSecret)
                    .textFieldStyle(RoundedBorderTextFieldStyle())

                TextField("This device's name", text: $deviceName)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
            }
            .padding(.top, 10)
            
            if let error = errorMessage {
                Text(error)
                    .foregroundColor(.red)
                    .font(.caption)
                    .multilineTextAlignment(.center)
            }
            
            Button(action: connect) {
                if isConnecting {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle())
                        .scaleEffect(0.8)
                } else {
                    Text("Connect & Validate")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                projectURL.isEmpty
                    || publishableKey.isEmpty
                    || clipboardSecret.isEmpty
                    || deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || isConnecting
            )
            .padding(.top, 10)
        }
        .padding(30)
        .frame(width: 350)
    }
    
    private func connect() {
        isConnecting = true
        errorMessage = nil
        
        Task {
            do {
                // Sanitize URL if they copied the full Data API URL
                var cleanURL = projectURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if let u = URL(string: cleanURL), let host = u.host {
                    let port = u.port.map { ":\($0)" } ?? ""
                    cleanURL = "\(u.scheme ?? "https")://\(host)\(port)"
                }
                
                try await appState.configure(
                    url: cleanURL,
                    key: publishableKey.trimmingCharacters(in: .whitespacesAndNewlines),
                    secret: clipboardSecret,
                    deviceName: deviceName
                )
                isConnecting = false
            } catch {
                errorMessage = error.localizedDescription
                isConnecting = false
            }
        }
    }
}
