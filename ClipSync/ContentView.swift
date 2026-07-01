import SwiftUI

enum SettingsDestination: String, CaseIterable, Identifiable {
    case general
    case devices
    case connection
    case data
    case help

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .devices: "Devices"
        case .connection: "Connection"
        case .data: "Data"
        case .help: "Help & Setup"
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .devices: "laptopcomputer.and.iphone"
        case .connection: "network"
        case .data: "externaldrive"
        case .help: "questionmark.circle"
        }
    }
}

struct ContentView: View {
    @ObservedObject private var appState = AppState.shared
    @ObservedObject var syncEngine: SyncEngine
    @State private var selection: SettingsDestination? = .general
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    private var connectionPresentation: ConnectionPresentation {
        .resolve(
            configuration: appState.state,
            realtime: syncEngine.realtimeState,
            sync: syncEngine.syncStatus
        )
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            VStack(spacing: 0) {
                List(SettingsDestination.allCases, selection: $selection) { destination in
                    Label(destination.title, systemImage: destination.icon)
                        .tag(destination)
                        .accessibilityHint("Open \(destination.title) settings")
                }
                .listStyle(.sidebar)

                Divider()

                Button {
                    selection = .connection
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(connectionColor)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(connectionPresentation.title)
                                .font(.caption)
                                .lineLimit(1)
                            Text(connectionFooterDetail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(12)
                .accessibilityLabel(
                    "Connection status: \(connectionPresentation.title). \(connectionPresentation.detail)"
                )
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 250)
        } detail: {
            detailView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .toolbar(removing: .sidebarToggle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: toggleSidebar) {
                    Image(systemName: "sidebar.leading")
                }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .help(sidebarIsVisible ? "Hide Sidebar" : "Show Sidebar")
                .accessibilityLabel(sidebarIsVisible ? "Hide Sidebar" : "Show Sidebar")
                .accessibilityValue(sidebarIsVisible ? "Visible" : "Hidden")
            }
        }
        .frame(minWidth: 760, minHeight: 560)
        .onAppear(perform: selectInitialDestination)
        .onChange(of: appState.state) { _, newState in
            switch newState {
            case .unconfigured, .error:
                selection = .connection
            case .configured, .connecting:
                break
            }
        }
    }

    @ViewBuilder
    private var detailView: some View {
        switch selection ?? .general {
        case .general:
            GeneralSettingsView(syncEngine: syncEngine)
        case .devices:
            DeviceSettingsView()
        case .connection:
            ConnectionSettingsView(syncEngine: syncEngine)
                .environmentObject(appState)
        case .data:
            DataSettingsView(syncEngine: syncEngine)
        case .help:
            InstructionsView()
        }
    }

    private var connectionColor: Color {
        switch connectionPresentation {
        case .live: .green
        case .connecting, .validating: .blue
        case .reconnecting, .degraded: .orange
        case .notConfigured: .secondary
        case .actionRequired, .configurationError: .red
        }
    }

    private var connectionFooterDetail: String {
        switch connectionPresentation {
        case .live: "Realtime active"
        case .degraded: "Open for details"
        case .reconnecting(let attempt): "Attempt \(attempt)"
        case .notConfigured: "Setup required"
        case .validating: "Validating"
        case .connecting: "Starting Realtime"
        case .actionRequired, .configurationError: "Action required"
        }
    }

    private func selectInitialDestination() {
        switch appState.state {
        case .unconfigured, .error:
            selection = .connection
        case .configured, .connecting:
            selection = .general
        }
    }

    private var sidebarIsVisible: Bool {
        columnVisibility != .detailOnly
    }

    private func toggleSidebar() {
        columnVisibility = sidebarIsVisible ? .detailOnly : .all
    }
}

#Preview {
    ContentView(syncEngine: SyncEngine())
}
