import SwiftUI
import UniformTypeIdentifiers

enum RestoreScope: String, CaseIterable, Identifiable {
    case last50
    case last24h
    case last7d

    var id: Self { self }

    var label: String {
        switch self {
        case .last50: "Last 50 items"
        case .last24h: "Last 24 hours"
        case .last7d: "Last 7 days"
        }
    }
}

struct SettingsPage<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let content: Content

    init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.title2.weight(.semibold))
                    if let subtitle {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                content
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }
}

struct SettingsSection<Content: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder let content: Content

    init(
        _ title: String,
        detail: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.detail = detail
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

public struct GeneralSettingsView: View {
    @ObservedObject private var syncEngine: SyncEngine
    @ObservedObject private var urlPreviewStore = URLPreviewStore.shared
    @State private var autoSyncEnabled = Preferences.shared.autoSyncEnabled

    public init(syncEngine: SyncEngine) {
        self.syncEngine = syncEngine
    }

    public var body: some View {
        SettingsPage(
            "General",
            subtitle: "Choose how ClipSync captures and enriches clipboard items."
        ) {
            SettingsSection("Synchronization") {
                Toggle("Automatically upload copied items", isOn: $autoSyncEnabled)
                    .toggleStyle(.switch)
                    .onChange(of: autoSyncEnabled) { _, enabled in
                        Preferences.shared.autoSyncEnabled = enabled
                        syncEngine.autoSyncPreferenceChanged(enabled: enabled)
                    }
                Text("When disabled, items remain local until you upload them manually.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            SettingsSection(
                "Link Previews",
                detail: "Off by default. Enabling previews contacts public HTTPS websites after removing ordinary query strings."
            ) {
                Toggle(
                    "Fetch website titles for copied links",
                    isOn: Binding(
                        get: { urlPreviewStore.isEnabled },
                        set: { urlPreviewStore.setEnabled($0) }
                    )
                )
                .toggleStyle(.switch)
                Text("Sensitive and private-network links are not fetched.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

public struct DeviceSettingsView: View {
    @ObservedObject private var directory = DeviceDirectoryStore.shared
    @ObservedObject private var identityStore = DeviceIdentityStore.shared
    @State private var ownerName = Preferences.shared.deviceName
    @State private var isSaving = false
    @State private var result: String?

    public var body: some View {
        SettingsPage(
            "Devices",
            subtitle: "Published names travel with encrypted device profiles. Aliases stay on this Mac."
        ) {
            if let identity = identityStore.identity {
                SettingsSection("This Mac") {
                    LabeledContent("Published name") {
                        HStack(spacing: 8) {
                            TextField("Device name", text: $ownerName)
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 240)
                                .onSubmit(saveOwnerName)
                            Button(isSaving ? "Saving…" : "Save", action: saveOwnerName)
                                .disabled(isSaving || !DeviceNamePolicy.isValid(ownerName))
                        }
                    }

                    if let validationMessage = ownerNameValidationMessage {
                        Text(validationMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    LabeledContent("Device ID") {
                        HStack(spacing: 8) {
                            Text(identity.deviceId.uuidString)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Button {
                                AppDependencies.shared.syncEngine.copySensitiveTextToClipboard(
                                    identity.deviceId.uuidString
                                )
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help("Copy device ID")
                            .accessibilityLabel("Copy device ID")
                        }
                    }

                    if let result {
                        Text(result)
                            .font(.caption)
                            .foregroundStyle(result == "Published" ? .green : .red)
                    }
                }
            } else {
                ContentUnavailableView(
                    "Device identity unavailable",
                    systemImage: "key.slash",
                    description: Text("Open Connection to recover Keychain access.")
                )
            }

            let otherDevices = directory.knownDeviceIds.filter {
                $0 != identityStore.deviceId
            }
            if !otherDevices.isEmpty {
                Divider()
                SettingsSection(
                    "Local Aliases",
                    detail: "Aliases override published names only on this Mac."
                ) {
                    ForEach(otherDevices, id: \.self) { deviceId in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(directory.publishedName(for: deviceId) ?? "Unknown device")
                                Spacer()
                                Text(String(deviceId.uuidString.prefix(8)))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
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
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .task { ownerName = Preferences.shared.deviceName }
    }

    private var cleanOwnerName: String {
        ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var ownerNameValidationMessage: String? {
        guard !ownerName.isEmpty else { return nil }
        do {
            _ = try DeviceNamePolicy.validate(ownerName)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func saveOwnerName() {
        guard DeviceNamePolicy.isValid(ownerName) else { return }
        isSaving = true
        result = nil
        Task {
            do {
                try await directory.setOwnerName(cleanOwnerName)
                result = "Published"
            } catch {
                result = error.localizedDescription
            }
            isSaving = false
        }
    }
}

public struct ConnectionSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var syncEngine: SyncEngine
    @ObservedObject private var identityStore = DeviceIdentityStore.shared
    @State private var showDisconnectConfirmation = false
    @State private var showNewIdentityConfirmation = false
    @State private var recoveryResult: String?

    public init(syncEngine: SyncEngine) {
        self.syncEngine = syncEngine
    }

    public var body: some View {
        SettingsPage(
            "Connection",
            subtitle: "Manage this Mac's Supabase connection and encryption channel."
        ) {
            if case .unconfigured = appState.state {
                SetupView(appState: appState)
            } else {
                connectionStatus

                if identityStore.errorMessage != nil {
                    Divider()
                    identityRecovery
                }

                Divider()
                accountDetails

                Divider()
                SettingsSection(
                    "Disconnect",
                    detail: "Local clipboard history and this Mac's permanent device identity are preserved."
                ) {
                    Button("Disconnect from Supabase", role: .destructive) {
                        showDisconnectConfirmation = true
                    }
                }
            }
        }
        .confirmationDialog(
            "Disconnect this Mac from Supabase?",
            isPresented: $showDisconnectConfirmation,
            titleVisibility: .visible
        ) {
            Button("Disconnect", role: .destructive, action: disconnect)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your local history and device identity will remain on this Mac.")
        }
        .confirmationDialog(
            "Create a completely new device identity?",
            isPresented: $showNewIdentityConfirmation,
            titleVisibility: .visible
        ) {
            Button("Create New Identity", role: .destructive, action: replaceIdentity)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The unreadable Keychain value will be archived and this Mac will register as a new cloud device.")
        }
    }

    private var presentation: ConnectionPresentation {
        .resolve(
            configuration: appState.state,
            realtime: syncEngine.realtimeState,
            sync: syncEngine.syncStatus
        )
    }

    private var connectionStatus: some View {
        SettingsSection("Status") {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: presentation.icon)
                    .foregroundStyle(presentation.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(presentation.title).fontWeight(.medium)
                    Text(presentation.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if presentation.showsRetry || isDegraded {
                    Button("Retry", action: retryConnection)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(presentation.title). \(presentation.detail)")
        }
    }

    private var accountDetails: some View {
        let credentials = try? KeychainHelper.shared.readCredentials()
        return SettingsSection("Supabase Project") {
            LabeledContent("Project URL") {
                Text(credentials?.supabaseURL ?? "Unavailable")
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            LabeledContent("Publishable key", value: credentials?.publishableKey == nil ? "Unavailable" : "••••••••••••••••")
            LabeledContent("E2E secret", value: credentials?.clipboardSecret == nil ? "Unavailable" : "••••••••••••••••")

            if let warning = appState.channelSecretWarning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var identityRecovery: some View {
        SettingsSection(
            "Device Identity Recovery",
            detail: "Local clipboard capture and history remain available while cloud operations are paused."
        ) {
            if let error = identityStore.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            HStack {
                Button("Retry Keychain Access", action: retryKeychain)
                if identityStore.recoveryAction == .replaceCorruptIdentity {
                    Button("Create New Device Identity", role: .destructive) {
                        showNewIdentityConfirmation = true
                    }
                }
            }
            if let recoveryResult {
                Text(recoveryResult)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var isDegraded: Bool {
        if case .degraded = presentation { return true }
        return false
    }

    private func retryConnection() {
        syncEngine.prepareForRetry()
        appState.checkConfiguration()
    }

    private func retryKeychain() {
        do {
            try appState.retryDeviceIdentityAccess()
            recoveryResult = nil
        } catch {
            recoveryResult = error.localizedDescription
        }
    }

    private func replaceIdentity() {
        do {
            try appState.createNewDeviceIdentityAfterFailure()
            recoveryResult = nil
        } catch {
            recoveryResult = error.localizedDescription
        }
    }

    private func disconnect() {
        do {
            try appState.reset()
        } catch {
            recoveryResult = error.localizedDescription
        }
    }
}

public struct DataSettingsView: View {
    @ObservedObject private var appState = AppState.shared
    @ObservedObject private var syncEngine: SyncEngine
    @State private var textRetention = RetentionOption(
        rawValue: Preferences.shared.textRetentionPeriod
    ) ?? .never
    @State private var imageRetention = RetentionOption(
        rawValue: Preferences.shared.imageRetentionPeriod
    ) ?? .never
    @State private var restoreScope: RestoreScope = .last50
    @State private var isRestoring = false
    @State private var restoreResult: String?
    @State private var showClearConfirmation = false
    @State private var isTransferringBookmarks = false
    @State private var bookmarkResult: String?

    public init(syncEngine: SyncEngine) {
        self.syncEngine = syncEngine
    }

    public var body: some View {
        SettingsPage(
            "Data",
            subtitle: "Control local retention and recover encrypted items from Supabase."
        ) {
            SettingsSection("Retention") {
                LabeledContent("Delete text items") {
                    retentionPicker(selection: $textRetention)
                }
                LabeledContent("Delete image items") {
                    retentionPicker(selection: $imageRetention)
                }
                Label("Bookmarked items are always preserved.", systemImage: "star.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            SettingsSection(
                "Bookmarks",
                detail: "Export saves a folder. To get your bookmarks back, import the \(BookmarkFile.name) file in it. Importing never deletes or replaces anything. Exported files are not encrypted."
            ) {
                HStack {
                    Button(action: exportBookmarks) {
                        Label("Export Bookmarks…", systemImage: "square.and.arrow.up")
                    }
                    Button(action: importBookmarks) {
                        Label("Import Bookmarks…", systemImage: "square.and.arrow.down")
                    }
                    if isTransferringBookmarks { ProgressView().controlSize(.small) }
                }
                .disabled(isTransferringBookmarks)
                if let bookmarkResult {
                    Text(bookmarkResult)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Divider()

            SettingsSection(
                "Local History",
                detail: "Remove non-bookmarked clipboard items from this Mac."
            ) {
                Button("Clear Unbookmarked History", role: .destructive) {
                    showClearConfirmation = true
                }
            }

            if appState.state == .configured {
                Divider()
                SettingsSection(
                    "Cloud Recovery",
                    detail: "Download encrypted cloud items into local history. Existing UUIDs are skipped."
                ) {
                    LabeledContent("Restore") {
                        Picker("Restore scope", selection: $restoreScope) {
                            ForEach(RestoreScope.allCases) { scope in
                                Text(scope.label).tag(scope)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 170)
                    }
                    Button(action: performCloudRestore) {
                        if isRestoring {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Restore from Cloud", systemImage: "icloud.and.arrow.down")
                        }
                    }
                    .disabled(isRestoring)

                    if let restoreResult {
                        Text(restoreResult)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .alert("Clear Unbookmarked Clipboard History?", isPresented: $showClearConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive, action: clearHistory)
        } message: {
            Text("This permanently deletes all non-bookmarked local items and cannot be undone.")
        }
        .onChange(of: textRetention) { _, value in
            Preferences.shared.textRetentionPeriod = value.rawValue
        }
        .onChange(of: imageRetention) { _, value in
            Preferences.shared.imageRetentionPeriod = value.rawValue
        }
    }

    private func retentionPicker(selection: Binding<RetentionOption>) -> some View {
        Picker("", selection: selection) {
            ForEach(RetentionOption.allCases) { option in
                Text(option.label).tag(option)
            }
        }
        .labelsHidden()
        .frame(width: 150)
    }

    private func exportBookmarks() {
        guard let context = syncEngine.modelContext else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = "Choose where to save your bookmarks."
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        isTransferringBookmarks = true
        bookmarkResult = nil
        Task {
            do {
                let result = try await BookmarkExporter.export(
                    BookmarkExporter.bookmarks(in: context),
                    to: destination
                )
                bookmarkResult = "Exported \(result.count) bookmark\(result.count == 1 ? "" : "s") to \(result.folder.lastPathComponent)."
                if result.missingContentCount > 0 {
                    bookmarkResult? += " \(result.missingContentCount) had no saved content, so only their details were exported."
                }
                NSWorkspace.shared.activateFileViewerSelecting([result.folder])
            } catch {
                AppLogger.shared.error("Bookmark export failed", category: .database, error: error)
                bookmarkResult = "Export failed: \(error.localizedDescription)"
            }
            isTransferringBookmarks = false
        }
    }

    private func importBookmarks() {
        guard let context = syncEngine.modelContext else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.json]
        panel.prompt = "Import"
        panel.message = "Choose a \(BookmarkFile.name) file or an exported bookmarks folder."
        guard panel.runModal() == .OK, let source = panel.url else { return }

        isTransferringBookmarks = true
        bookmarkResult = nil
        Task {
            do {
                let loaded = try await BookmarkImporter.load(from: source)
                let result = try BookmarkImporter.add(loaded.items, to: context)
                bookmarkResult = "Added \(result.added) bookmark\(result.added == 1 ? "" : "s"). \(result.alreadyPresent) already on this Mac."
                if loaded.unreadable > 0 {
                    bookmarkResult? += " \(loaded.unreadable) could not be read and were skipped."
                }
            } catch {
                AppLogger.shared.error("Bookmark import failed", category: .database, error: error)
                bookmarkResult = "Import failed: \(error.localizedDescription)"
            }
            isTransferringBookmarks = false
        }
    }

    private func clearHistory() {
        guard let context = syncEngine.modelContext else { return }
        ClipboardHistoryStore.clearAllNonBookmarked(context: context)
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
                limit = 200
            case .last7d:
                since = Calendar.current.date(byAdding: .day, value: -7, to: Date())
                limit = 200
            }
            let count = await syncEngine.restoreFromCloud(limit: limit, since: since)
            restoreResult = "Restored \(count) item\(count == 1 ? "" : "s"). Items older than your retention setting are removed again unless you bookmark them."
            isRestoring = false
        }
    }
}
