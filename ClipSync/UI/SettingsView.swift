import SwiftUI
import SwiftData

enum RestoreScope: String, CaseIterable {
    case last50 = "last50"
    case last24h = "last24h"
    case last7d = "last7d"
}

public struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var syncEngine: SyncEngine
    @ObservedObject private var directory = DeviceDirectoryStore.shared
    @ObservedObject private var identityStore = DeviceIdentityStore.shared
    @ObservedObject private var urlPreviewStore = URLPreviewStore.shared
    @State private var showClearConfirmation = false
    @State private var autoSyncEnabled: Bool = Preferences.shared.autoSyncEnabled
    @State private var textRetention: RetentionOption = RetentionOption(rawValue: Preferences.shared.textRetentionPeriod) ?? .never
    @State private var imageRetention: RetentionOption = RetentionOption(rawValue: Preferences.shared.imageRetentionPeriod) ?? .never
    @State private var restoreScope: RestoreScope = .last50
    @State private var isRestoring = false
    @State private var restoreResult: String?
    @State private var ownerName = Preferences.shared.deviceName
    @State private var isSavingOwnerName = false
    @State private var ownerNameResult: String?
    @State private var showNewIdentityConfirmation = false
    @State private var identityRecoveryResult: String?

    public init(syncEngine: SyncEngine) {
        self.syncEngine = syncEngine
    }
    
    public var body: some View {
        let credentials = try? KeychainHelper.shared.readCredentials()
        let unavailableValue = identityStore.errorMessage == nil ? "Not configured" : "Keychain unavailable"
        let url = credentials?.supabaseURL ?? unavailableValue
        let pubKey = credentials?.publishableKey != nil ? "••••••••••••••••" : unavailableValue
        let secKey = credentials?.clipboardSecret != nil ? "••••••••••••••••" : unavailableValue
        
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

                if let identityError = identityStore.errorMessage {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Device Identity Recovery")
                            .font(.headline)
                        Text(identityError)
                            .font(.caption)
                            .foregroundColor(.red)
                        Text("Local clipboard capture and history remain available while cloud operations are paused.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        Button("Retry Keychain Access") {
                            do {
                                try appState.retryDeviceIdentityAccess()
                                identityRecoveryResult = nil
                            } catch {
                                identityRecoveryResult = error.localizedDescription
                            }
                        }

                        if identityStore.recoveryAction == .replaceCorruptIdentity {
                            Text("The existing Keychain bytes are preserved. If retrying does not help, creating a replacement makes this Mac a new cloud device and may require reconnecting to Supabase.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Button("Create New Device Identity", role: .destructive) {
                                showNewIdentityConfirmation = true
                            }
                        } else {
                            Text("Unlock the login Keychain or allow ClipSync access in the macOS prompt, then retry. A new identity cannot be stored safely until Keychain access works.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        if let identityRecoveryResult {
                            Text(identityRecoveryResult)
                                .font(.caption)
                                .foregroundColor(.red)
                        }
                    }
                    .padding()
                    .background(Color.red.opacity(0.08))
                    .cornerRadius(8)
                }
                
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

                    if let warning = appState.channelSecretWarning {
                        Text(warning)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }
                .padding()
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(10)

                if case .configured = appState.state {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Devices")
                            .font(.headline)

                        Text("This Device")
                            .font(.subheadline)
                            .fontWeight(.medium)

                        HStack {
                            TextField("Published device name", text: $ownerName)
                                .textFieldStyle(.roundedBorder)
                            Button(isSavingOwnerName ? "Saving..." : "Save") {
                                saveOwnerName()
                            }
                            .disabled(
                                isSavingOwnerName
                                    || ownerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                        }

                        Text(identityStore.deviceId?.uuidString ?? "Identity unavailable")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)

                        if let ownerNameResult {
                            Text(ownerNameResult)
                                .font(.caption)
                                .foregroundColor(ownerNameResult == "Published" ? .green : .red)
                        }

                        let otherDevices = directory.knownDeviceIds.filter {
                            $0 != DeviceIdentityStore.shared.deviceId
                        }
                        if !otherDevices.isEmpty {
                            Divider().padding(.vertical, 2)
                            Text("Local Aliases")
                                .font(.subheadline)
                                .fontWeight(.medium)

                            ForEach(otherDevices, id: \.self) { deviceId in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(directory.publishedName(for: deviceId) ?? "Unknown device")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Text(String(deviceId.uuidString.prefix(8)))
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundColor(.secondary)
                                    }
                                    TextField(
                                        "Optional local alias",
                                        text: Binding(
                                            get: { directory.aliases[deviceId] ?? "" },
                                            set: { directory.setAlias($0, for: deviceId) }
                                        )
                                    )
                                    .textFieldStyle(.roundedBorder)
                                }
                            }
                        }
                    }
                    .padding()
                    .background(Color.secondary.opacity(0.08))
                    .cornerRadius(10)
                }
                
                // Preferences Card
                VStack(alignment: .leading, spacing: 8) {
                    Text("Preferences")
                        .font(.headline)
                    
                    Toggle("Auto-sync copied items to cloud", isOn: $autoSyncEnabled)
                    .toggleStyle(.switch)
                    .onChange(of: autoSyncEnabled) { _, newValue in
                        Preferences.shared.autoSyncEnabled = newValue
                        syncEngine.autoSyncPreferenceChanged(enabled: newValue)
                    }
                    
                    Text("When enabled, all copied items will be automatically uploaded.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Toggle(
                        "Fetch website titles for copied links",
                        isOn: Binding(
                            get: { urlPreviewStore.isEnabled },
                            set: { urlPreviewStore.setEnabled($0) }
                        )
                    )
                    .toggleStyle(.switch)

                    Text("Off by default. When enabled, ClipSync contacts public HTTPS sites after removing ordinary query strings. Sensitive and private-network links are never fetched.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    
                    Divider().padding(.vertical, 4)
                    
                    Text("Auto-Cleanup")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    
                    HStack {
                        Text("Delete text items after:")
                            .font(.subheadline)
                        Spacer()
                        Picker("", selection: $textRetention) {
                            ForEach(RetentionOption.allCases) { option in
                                Text(option.label).tag(option)
                            }
                        }
                        .frame(width: 140)
                        .onChange(of: textRetention) { _, newValue in
                            Preferences.shared.textRetentionPeriod = newValue.rawValue
                        }
                    }
                    
                    HStack {
                        Text("Delete image items after:")
                            .font(.subheadline)
                        Spacer()
                        Picker("", selection: $imageRetention) {
                            ForEach(RetentionOption.allCases) { option in
                                Text(option.label).tag(option)
                            }
                        }
                        .frame(width: 140)
                        .onChange(of: imageRetention) { _, newValue in
                            Preferences.shared.imageRetentionPeriod = newValue.rawValue
                        }
                    }
                    
                    Text("Bookmarked items are never auto-deleted.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(10)
                
                // Data Management Card
                VStack(alignment: .leading, spacing: 8) {
                    Text("Data Management")
                        .font(.headline)
                    
                    Button(role: .destructive) {
                        showClearConfirmation = true
                    } label: {
                        HStack {
                            Image(systemName: "trash")
                            Text("Clear Unbookmarked History")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    
                    Text("Deletes all non-bookmarked items. Bookmarks are preserved.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(10)
                
                // Cloud Recovery Card
                if case .configured = appState.state {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Cloud Recovery")
                            .font(.headline)
                        
                        HStack {
                            Text("Restore scope:")
                                .font(.subheadline)
                            Spacer()
                            Picker("", selection: $restoreScope) {
                                Text("Last 50 items").tag(RestoreScope.last50)
                                Text("Last 24 hours").tag(RestoreScope.last24h)
                                Text("Last 7 days").tag(RestoreScope.last7d)
                            }
                            .frame(width: 160)
                        }
                        
                        Button(action: {
                            performCloudRestore()
                        }) {
                            HStack {
                                if isRestoring {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "icloud.and.arrow.down")
                                }
                                Text(isRestoring ? "Restoring..." : "Restore from Cloud")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(isRestoring)
                        
                        if let result = restoreResult {
                            Text(result)
                                .font(.caption)
                                .foregroundColor(.green)
                        }
                        
                        Text("Downloads cloud items into your local history. Duplicates are automatically skipped.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding()
                    .background(Color.secondary.opacity(0.08))
                    .cornerRadius(10)
                }
                
                Spacer().frame(height: 8)
                
                // Disconnect Button
                Button(role: .destructive) {
                    do {
                        try appState.reset()
                    } catch {
                        identityRecoveryResult = error.localizedDescription
                    }
                } label: {
                    Text("Disconnect from Server")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
            }
            .padding()
        }
        .confirmationDialog(
            "Create a completely new device identity?",
            isPresented: $showNewIdentityConfirmation,
            titleVisibility: .visible
        ) {
            Button("Create New Identity", role: .destructive) {
                do {
                    try appState.createNewDeviceIdentityAfterFailure()
                    identityRecoveryResult = nil
                } catch {
                    identityRecoveryResult = error.localizedDescription
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("ClipSync will preserve the unreadable Keychain value for recovery, generate a new UUID and secret, and register this Mac as a new device.")
        }
        .alert("Clear Unbookmarked Clipboard History?", isPresented: $showClearConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                if let context = syncEngine.modelContext {
                    ClipboardHistoryStore.clearAllNonBookmarked(context: context)
                }
            }
        } message: {
            Text("This will permanently delete all non-bookmarked clipboard items. This cannot be undone.")
        }
        .task {
            ownerName = Preferences.shared.deviceName
        }
    }

    private func saveOwnerName() {
        isSavingOwnerName = true
        ownerNameResult = nil
        Task {
            do {
                try await directory.setOwnerName(ownerName)
                ownerNameResult = "Published"
            } catch {
                ownerNameResult = error.localizedDescription
            }
            isSavingOwnerName = false
        }
    }
    
    private func performCloudRestore() {
        isRestoring = true
        restoreResult = nil
        
        Task {
            let since: Date?
            let limit: Int
            
            switch restoreScope {
            case .last50:
                since = nil
                limit = 50
            case .last24h:
                since = Calendar.current.date(byAdding: .hour, value: -24, to: Date())
                limit = 200 // Fetch more to cover the time range
            case .last7d:
                since = Calendar.current.date(byAdding: .day, value: -7, to: Date())
                limit = 200
            }
            
            let count = await AppDependencies.shared.syncEngine.restoreFromCloud(limit: limit, since: since)
            restoreResult = "✓ Restored \(count) items from cloud"
            isRestoring = false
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
                    retryConnection()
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
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(connectionTitle). \(connectionDetail ?? "")")
    }
    
    private var connectionColor: Color {
        switch connectionPresentation {
        case .live: return .green
        case .connecting, .validating: return .blue
        case .reconnecting, .degraded: return .orange
        case .notConfigured: return .secondary
        case .actionRequired, .configurationError: return .red
        }
    }
    
    private var connectionTitle: String {
        connectionPresentation.title
    }
    
    private var connectionDetail: String? {
        connectionPresentation.detail
    }
    
    private var connectionShowsRetry: Bool {
        connectionPresentation.showsRetry
    }

    private var connectionPresentation: ConnectionPresentation {
        .resolve(
            configuration: appState.state,
            realtime: syncEngine.realtimeState,
            sync: syncEngine.syncStatus
        )
    }

    private func retryConnection() {
        syncEngine.stop()
        syncEngine.syncStatus = .idle
        if identityStore.identity == nil {
            do {
                try appState.retryDeviceIdentityAccess()
                identityRecoveryResult = nil
            } catch {
                identityRecoveryResult = error.localizedDescription
            }
        } else {
            appState.checkConfiguration()
        }
    }
}
