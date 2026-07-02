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

        VStack(alignment: .leading, spacing: 20) {
            SettingsSection(
                "Connect to Supabase",
                detail: "Use a dedicated project and the same E2E secret on every device in this clipboard."
            ) {
                LabeledContent("Project URL") {
                    TextField("https://project.supabase.co", text: $projectURL)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 320)
                }

                LabeledContent("Publishable key") {
                    SecureField("Anon or publishable key", text: $publishableKey)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 320)
                }

                LabeledContent("E2E secret") {
                    HStack(spacing: 6) {
                        Group {
                            if revealSecret {
                                TextField("E2E encryption secret", text: $clipboardSecret)
                            } else {
                                SecureField("E2E encryption secret", text: $clipboardSecret)
                            }
                        }
                        .textFieldStyle(.roundedBorder)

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

                        Button("Generate", action: generateSecret)
                    }
                    .frame(minWidth: 320)
                }

                Text(secretAssessment.message)
                    .font(.caption)
                    .foregroundColor(secretAssessmentColor(secretAssessment))

                LabeledContent("Device name") {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("This Mac's published name", text: $deviceName)
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 320)
                        if let message = deviceNameValidationMessage {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }

            if let error = errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.caption)
                    .textSelection(.enabled)
            }

            Button(action: connect) {
                if isConnecting {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Connect & Validate")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                projectURL.isEmpty
                    || publishableKey.isEmpty
                    || !secretAssessment.isAccepted
                    || !DeviceNamePolicy.isValid(deviceName)
                    || isConnecting
            )
        }
        .task {
            if clipboardSecret.isEmpty {
                generateSecret()
            }
        }
    }
    
    private func connect() {
        do {
            _ = try DeviceNamePolicy.validate(deviceName)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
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

    private var deviceNameValidationMessage: String? {
        guard !deviceName.isEmpty else { return nil }
        do {
            _ = try DeviceNamePolicy.validate(deviceName)
            return nil
        } catch {
            return error.localizedDescription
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
