//
//  ContentView.swift
//  ClipSync
//
//  Created by Nishant Attrey on 27/05/26.
//

import SwiftUI
import SwiftData

enum AppTab: String, CaseIterable {
    case home = "Home"
    case instructions = "Instructions"
    case settings = "Settings"
    
    var iconName: String {
        switch self {
        case .home: return "house.fill"
        case .instructions: return "info.circle.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct ContentView: View {
    @ObservedObject private var appState = AppState.shared
    @ObservedObject var syncEngine: SyncEngine
    @Environment(\.openWindow) private var openWindow
    
    @State private var selectedTab: AppTab = .home
    @State private var showClearConfirmation = false
    
    var body: some View {
        HStack(spacing: 0) {
            // Sidebar
            VStack(alignment: .leading, spacing: 16) {
                // Header
                HStack {
                    Image(systemName: "doc.on.clipboard.fill")
                        .foregroundColor(.accentColor)
                        .font(.title2)
                    Text("ClipSync")
                        .font(.headline)
                        .fontWeight(.bold)
                }
                .padding(.bottom, 8)
                
                // Tabs
                ForEach(AppTab.allCases, id: \.self) { tab in
                    Button(action: {
                        selectedTab = tab
                    }) {
                        HStack(spacing: 12) {
                            Image(systemName: tab.iconName)
                                .frame(width: 20)
                            Text(tab.rawValue)
                                .font(.system(size: 14, weight: .medium))
                            Spacer()
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 12)
                        .background(selectedTab == tab ? Color.accentColor.opacity(0.15) : Color.clear)
                        .foregroundColor(selectedTab == tab ? .accentColor : .primary)
                        .cornerRadius(8)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .contentShape(Rectangle())
                }
                
                Spacer()
                
                // Clear History button
                Button(action: {
                    showClearConfirmation = true
                }) {
                    HStack {
                        Image(systemName: "trash")
                        Text("Clear History")
                    }
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                
                // Quit button
                Button(action: {
                    NSApplication.shared.terminate(nil)
                }) {
                    HStack {
                        Image(systemName: "power")
                        Text("Quit")
                    }
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 8)
            }
            .padding()
            .frame(width: 220)
            .background(Color(nsColor: .windowBackgroundColor).darker(by: 0.05)) // Subtle darker sidebar
            .alert("Clear All Clipboard History?", isPresented: $showClearConfirmation) {
                Button("Cancel", role: .cancel) {}
                Button("Clear All", role: .destructive) {
                    clearAllNonBookmarked()
                }
            } message: {
                Text("This will permanently delete all non-bookmarked clipboard items. This cannot be undone.")
            }
            
            Divider()
            
            // Main Content Area
            VStack(spacing: 0) {
                switch selectedTab {
                case .home:
                    if appState.state == .unconfigured {
                        SetupView(appState: appState)
                    } else {
                        VStack(spacing: 0) {
                            StatusIndicator(syncEngine: syncEngine, appState: appState)
                                .frame(maxWidth: 800)
                            Divider()
                            PopoverContentView(syncEngine: syncEngine)
                                .frame(maxWidth: 800)
                        }
                        .padding(.top, 24) // Breathing room from the title bar
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                case .instructions:
                    InstructionsView()
                case .settings:
                    SettingsView()
                        .environmentObject(appState)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 700, minHeight: 500)
        .onAppear {
            if appState.state == .unconfigured {
                selectedTab = .instructions
            } else if case .error = appState.state {
                selectedTab = .settings
            } else if !appState.isConnected && appState.state != .connecting {
                selectedTab = .settings
            }
        }
    }
    
    private func clearAllNonBookmarked() {
        let context = AppDependencies.shared.modelContainer.mainContext
        let descriptor = SwiftData.FetchDescriptor<LocalClipboardItem>()
        if let items = try? context.fetch(descriptor) {
            for item in items where !item.isBookmarked {
                context.delete(item)
            }
            do {
                try context.save()
            } catch {
                AppLogger.shared.error("Failed to clear clipboard history", category: .database, error: error)
            }
        }
    }
}

extension Color {
    func darker(by percentage: Double = 0.1) -> Color {
        guard let nsColor = NSColor(self).usingColorSpace(.deviceRGB) else { return self }
        return Color(nsColor: NSColor(
            red: max(nsColor.redComponent - percentage, 0),
            green: max(nsColor.greenComponent - percentage, 0),
            blue: max(nsColor.blueComponent - percentage, 0),
            alpha: nsColor.alphaComponent
        ))
    }
}

#Preview {
    ContentView(syncEngine: SyncEngine())
}
