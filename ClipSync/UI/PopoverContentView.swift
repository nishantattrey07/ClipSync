import SwiftUI
import SwiftData

enum PopoverTab: String, CaseIterable, Identifiable {
    case local = "Local"
    case shared = "Shared"
    case bookmark = "Bookmarks"
    
    var id: String { self.rawValue }
}

public struct PopoverContentView: View {
    @ObservedObject var syncEngine: SyncEngine
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    @State private var selectedTab: PopoverTab = .local
    
    @Query(sort: \LocalClipboardItem.timestamp, order: .reverse)
    private var localItems: [LocalClipboardItem]
    
    public var body: some View {
        VStack(spacing: 0) {
            // Header Tabs
            HStack {
                Picker("", selection: $selectedTab) {
                    ForEach(PopoverTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                
                Spacer()
            }
            .padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))
            
            Divider()
            
            // Content
            ScrollView {
                LazyVStack(spacing: 4) {
                    if selectedTab == .local {
                        let deviceItems = localItems.filter { $0.isFromThisDevice }
                        if deviceItems.isEmpty {
                            EmptyTabView(
                                icon: "doc.on.clipboard",
                                title: "No clipboard history",
                                subtitle: "Items you copy will appear here."
                            )
                        } else {
                            ForEach(deviceItems) { item in
                                PopoverRowView(item: item, syncEngine: syncEngine)
                            }
                        }
                    } else if selectedTab == .shared {
                        sharedTabContent
                    } else if selectedTab == .bookmark {
                        let bookmarkedItems = localItems.filter { $0.isBookmarked }
                        if bookmarkedItems.isEmpty {
                            EmptyTabView(
                                icon: "star",
                                title: "No bookmarks",
                                subtitle: "Star items to keep them from being auto-deleted."
                            )
                        } else {
                            ForEach(bookmarkedItems) { item in
                                PopoverRowView(item: item, syncEngine: syncEngine)
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 8)
            }
        }
    }
    
    @ViewBuilder
    private var sharedTabContent: some View {
        switch appState.state {
        case .unconfigured:
            VStack(spacing: 16) {
                Spacer().frame(height: 40)
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 36))
                    .foregroundColor(.secondary)
                Text("Not Configured")
                    .font(.headline)
                Text("Connect your Supabase project to share clipboard across devices.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                Button("Open Settings") {
                    NSApp.sendAction(#selector(AppDelegate.openSettings), to: nil, from: nil)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        case .connecting:
            VStack(spacing: 16) {
                Spacer().frame(height: 60)
                ProgressView()
                    .controlSize(.large)
                Text("Connecting...")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        case .error(let msg):
            VStack(spacing: 12) {
                Spacer().frame(height: 30)
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundColor(.orange)
                Text("Connection Error")
                    .font(.headline)
                Text(msg)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                    .lineLimit(3)
                HStack(spacing: 12) {
                    Button("Retry") {
                        AppDependencies.shared.syncEngine.stop()
                        AppDependencies.shared.syncEngine.syncStatus = .idle
                        appState.checkConfiguration()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("Settings") {
                        NSApp.sendAction(#selector(AppDelegate.openSettings), to: nil, from: nil)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        case .configured:
            if !appState.isConnected {
                // Configured but lost connection
                VStack(spacing: 12) {
                    Spacer().frame(height: 40)
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 36))
                        .foregroundColor(.orange)
                    Text("Disconnected")
                        .font(.headline)
                    Text("Lost connection to server.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("Retry") {
                        AppDependencies.shared.syncEngine.stop()
                        AppDependencies.shared.syncEngine.syncStatus = .idle
                        appState.checkConfiguration()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            } else {
                let sharedItems = localItems.filter { !$0.isFromThisDevice }
                if sharedItems.isEmpty {
                    EmptyTabView(
                        icon: "tray",
                        title: "No shared items yet",
                        subtitle: "Items shared from other devices will appear here."
                    )
                } else {
                    ForEach(sharedItems) { item in
                        PopoverRowView(item: item, syncEngine: syncEngine)
                    }
                }
            }
        }
    }
}

// Local Item Row
struct PopoverRowView: View {
    let item: LocalClipboardItem
    @ObservedObject var syncEngine: SyncEngine
    @Environment(\.modelContext) private var modelContext
    @State private var isHoveringImage = false
    
    var fullText: String {
        if item.kind == "text", let data = item.rawData, let text = String(data: data, encoding: .utf8) {
            return text
        }
        return item.preview
    }
    
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Only show image if present, use thumbnail if available
            if item.kind == "image", let imageData = item.thumbnailData ?? item.rawData, let nsImage = NSImage(data: imageData) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 32, height: 32)
                    .cornerRadius(6)
                    .clipped()
                    .onHover { hovering in
                        isHoveringImage = hovering
                    }
                    .popover(isPresented: $isHoveringImage, arrowEdge: .leading) {
                        if let fullData = item.rawData, let fullImage = NSImage(data: fullData) {
                            Image(nsImage: fullImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 400, maxHeight: 400)
                                .padding()
                        } else {
                            Image(nsImage: nsImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 400, maxHeight: 400)
                                .padding()
                        }
                    }
            }
            
            VStack(alignment: .leading, spacing: 4) {
                Text(item.preview)
                    .font(.system(size: 13))
                    .lineLimit(2)
                    .foregroundColor(.primary)
                    .help(item.kind == "text" ? fullText : "")
                
                HStack {
                    Text(item.timestamp, style: .time)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    
                    Spacer()
                    
                    // Action buttons — wrapped to prevent parent .onTapGesture from firing
                    HStack(spacing: 4) {
                        // Bookmark Button
                        Button(action: {
                            item.isBookmarked.toggle()
                            try? modelContext.save()
                        }) {
                            Image(systemName: item.isBookmarked ? "star.fill" : "star")
                                .foregroundColor(item.isBookmarked ? .yellow : .secondary)
                        }
                        .buttonStyle(.plain)
                        
                        // Sync Button
                        if item.syncState == "synced" {
                            Image(systemName: "cloud.fill")
                                .foregroundColor(.green)
                                .font(.system(size: 11))
                        } else if item.syncState == "syncing" {
                            ProgressView()
                                .controlSize(.mini)
                        } else if item.syncState == "failed" {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "exclamationmark.icloud")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "icloud.and.arrow.up")
                                    .foregroundColor(.blue)
                            }
                            .buttonStyle(.plain)
                        }
                        
                        // Delete Button
                        Button(action: {
                            syncEngine.cancelSync(itemId: item.id)
                            let itemId = item.id
                            // Re-fetch safely before delete
                            if let freshItem = try? modelContext.fetch(FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == itemId })).first {
                                modelContext.delete(freshItem)
                                try? modelContext.save()
                            }
                        }) {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 4)
                    }
                    // Block parent .onTapGesture from firing when tapping buttons
                    .onTapGesture {}
                }
            }
        }
        .padding(8)
        .background(syncEngine.activeItemId == item.id ? Color.accentColor.opacity(0.2) : Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .cornerRadius(8)
        .contentShape(Rectangle())
        .onTapGesture {
            syncEngine.copyLocalToClipboard(item)
        }
    }
}

// Reusable empty state view for tabs
struct EmptyTabView: View {
    let icon: String
    let title: String
    let subtitle: String
    
    var body: some View {
        VStack(spacing: 12) {
            Spacer().frame(height: 60)
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundColor(.secondary.opacity(0.6))
            Text(title)
                .font(.subheadline)
                .fontWeight(.medium)
                .foregroundColor(.secondary)
            Text(subtitle)
                .font(.caption)
                .foregroundColor(.secondary.opacity(0.8))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
        }
    }
}
