import SwiftUI

public struct SetupView: View {
    @ObservedObject var appState: AppState
    
    @State private var projectURL = ""
    @State private var publishableKey = ""
    @State private var clipboardSecret = ""
    @State private var revealSecret = false
    @State private var deviceName = Preferences.shared.deviceName
    @State private var isConnecting = false
    @State private var errorMessage: String? = nil
    
    public init(appState: AppState) {
        self.appState = appState
    }
    
    public var body: some View {
        let secretAssessment = ChannelSecretPolicy.assess(clipboardSecret)

        VStack(spacing: 20) {
            Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard")
                .resizable()
                .scaledToFit()
                .frame(width: 60, height: 60)
                .foregroundColor(.blue)
                .accessibilityHidden(true)
            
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
                
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Group {
                            if revealSecret {
                                TextField("E2E Encryption Secret", text: $clipboardSecret)
                            } else {
                                SecureField("E2E Encryption Secret", text: $clipboardSecret)
                            }
                        }
                        .textFieldStyle(RoundedBorderTextFieldStyle())

                        Button(action: { revealSecret.toggle() }) {
                            Image(systemName: revealSecret ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(revealSecret ? "Hide secret" : "Show secret")
                        .accessibilityLabel(revealSecret ? "Hide E2E secret" : "Show E2E secret")

                        Button(action: copySecret) {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .disabled(clipboardSecret.isEmpty)
                        .help("Copy secret")
                        .accessibilityLabel("Copy E2E secret")
                        .accessibilityHint("Copies the secret so it can be entered on another device")
                    }

                    HStack {
                        Text(secretAssessment.message)
                            .font(.caption)
                            .foregroundColor(secretAssessmentColor(secretAssessment))
                        Spacer()
                        Button("Generate") {
                            generateSecret()
                        }
                        .buttonStyle(.link)
                    }
                }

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
                    || !secretAssessment.isAccepted
                    || deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || isConnecting
            )
            .padding(.top, 10)
        }
        .padding(30)
        .frame(width: 350)
        .task {
            if clipboardSecret.isEmpty {
                generateSecret()
            }
        }
    }
    
    private func connect() {
        guard ChannelSecretPolicy.assess(clipboardSecret).isAccepted else {
            errorMessage = ChannelSecretPolicy.assess(clipboardSecret).message
            return
        }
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

    private func generateSecret() {
        do {
            clipboardSecret = try ChannelSecretPolicy.generate()
            errorMessage = nil
        } catch {
            errorMessage = "Could not generate a secure secret: \(error.localizedDescription)"
        }
    }

    private func copySecret() {
        AppDependencies.shared.syncEngine.copySensitiveTextToClipboard(clipboardSecret)
    }

    private func secretAssessmentColor(_ assessment: ChannelSecretAssessment) -> Color {
        switch assessment {
        case .generated: .green
        case .custom: .orange
        case .empty: .secondary
        case .tooShort, .weak: .red
        }
    }
}
