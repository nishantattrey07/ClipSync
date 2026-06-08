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
    @State private var searchText: String = ""
    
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
                .padding(.horizontal, 12)
                
                Spacer()
            }
            .padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))
            
            if selectedTab == .local || selectedTab == .bookmark || selectedTab == .shared {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("Search clipboard...", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                    if !searchText.isEmpty {
                        Button(action: { searchText = "" }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(8)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 8)
            }
            
            Divider()
            
            // Content
            ScrollView {
                LazyVStack(spacing: 4) {
                    if selectedTab == .local {
                        let deviceItems = filteredItems(localItems.filter { $0.isFromThisDevice })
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
                        let bookmarkedItems = filteredItems(localItems.filter { $0.isBookmarked })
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
    
    private func filteredItems(_ items: [LocalClipboardItem]) -> [LocalClipboardItem] {
        guard !searchText.isEmpty else { return items }
        let query = searchText.lowercased()
        return items.filter { item in
            item.preview.lowercased().contains(query) ||
            (item.kind == "text" && item.rawData.flatMap({ String(data: $0, encoding: .utf8) })?.lowercased().contains(query) == true)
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
                CloudSharedTabView(syncEngine: syncEngine, searchText: $searchText)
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
    
    // Cached computed values — populated once in .task instead of every render
    @State private var cachedFullText: String = ""
    @State private var cachedDetectedURL: URL? = nil
    @State private var cachedDetectedColor: NSColor? = nil
    
    // Static regex patterns — compiled once, not per-render per-row
    private static let rgbPattern = /rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*(?:,\s*([\d.]+))?\s*\)/
    private static let hslPattern = /hsla?\(\s*(\d+)\s*,\s*(\d+)%\s*,\s*(\d+)%\s*(?:,\s*([\d.]+))?\s*\)/
    
    /// Proper HSL → RGB conversion (HSL lightness ≠ HSB brightness)
    private static func hslToNSColor(h: CGFloat, s: CGFloat, l: CGFloat, a: CGFloat) -> NSColor {
        // If saturation is 0, it's a shade of grey
        guard s > 0 else {
            return NSColor(red: l, green: l, blue: l, alpha: a)
        }
        
        let q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
        let p = 2.0 * l - q
        
        func hueToRGB(_ p: CGFloat, _ q: CGFloat, _ t: CGFloat) -> CGFloat {
            var t = t
            if t < 0 { t += 1.0 }
            if t > 1 { t -= 1.0 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6.0 * t }
            if t < 1.0 / 2.0 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0 }
            return p
        }
        
        let r = hueToRGB(p, q, h + 1.0 / 3.0)
        let g = hueToRGB(p, q, h)
        let b = hueToRGB(p, q, h - 1.0 / 3.0)
        
        return NSColor(red: r, green: g, blue: b, alpha: a)
    }
    
    private static func computeFullText(item: LocalClipboardItem) -> String {
        if item.kind == "text", let data = item.rawData, let text = String(data: data, encoding: .utf8) {
            return text
        }
        return item.preview
    }
    
    private static func computeDetectedURL(item: LocalClipboardItem) -> URL? {
        guard item.kind == "text" else { return nil }
        let text = item.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text),
              let scheme = url.scheme,
              ["http", "https"].contains(scheme.lowercased()),
              url.host != nil else {
            return nil
        }
        return url
    }
    
    private static func computeDetectedColor(item: LocalClipboardItem) -> NSColor? {
        guard item.kind == "text" else { return nil }
        let text = item.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if text.hasPrefix("#") {
            let hex = String(text.dropFirst())
            if let color = NSColor.fromHex(hex) {
                return color
            }
        }
        
        if let match = text.wholeMatch(of: rgbPattern) {
            let r = CGFloat(Int(match.1) ?? 0) / 255.0
            let g = CGFloat(Int(match.2) ?? 0) / 255.0
            let b = CGFloat(Int(match.3) ?? 0) / 255.0
            let a = CGFloat(Double(match.4 ?? "1.0") ?? 1.0)
            return NSColor(red: r, green: g, blue: b, alpha: a)
        }
        
        if let match = text.wholeMatch(of: hslPattern) {
            let h = CGFloat(Int(match.1) ?? 0) / 360.0
            let s = CGFloat(Int(match.2) ?? 0) / 100.0
            let l = CGFloat(Int(match.3) ?? 0) / 100.0
            let a = CGFloat(Double(match.4 ?? "1.0") ?? 1.0)
            return hslToNSColor(h: h, s: s, l: l, a: a)
        }
        
        return nil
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
            } else if item.kind != "image", let color = cachedDetectedColor {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: color))
                    .frame(width: 32, height: 32)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.primary.opacity(0.2), lineWidth: 1)
                    )
            }
            
            VStack(alignment: .leading, spacing: 4) {
                Text(item.preview)
                    .font(.system(size: 13))
                    .lineLimit(2)
                    .foregroundColor(.primary)
                    .help(item.kind == "text" ? cachedFullText : "")
                
                // URL Preview
                if let url = cachedDetectedURL {
                    URLPreviewView(url: url)
                }
                
                HStack {
                    Text(item.timestamp, style: .time)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        
                    if item.rtfData != nil {
                        Text("RTF")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.15))
                            .cornerRadius(3)
                    }
                    
                    Spacer()
                    
                    // Action buttons — wrapped to prevent parent .onTapGesture from firing
                    HStack(spacing: 4) {
                        // Bookmark Button
                        Button(action: {
                            item.isBookmarked.toggle()
                            do {
                                try modelContext.save()
                            } catch {
                                AppLogger.shared.error("Failed to update bookmark", category: .database, error: error)
                            }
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
                                do {
                                    try modelContext.save()
                                } catch {
                                    AppLogger.shared.error("Failed to delete clipboard item", category: .database, error: error)
                                }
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
        .task(id: item.id) {
            // Compute expensive values once per item, not on every render
            cachedFullText = Self.computeFullText(item: item)
            cachedDetectedURL = Self.computeDetectedURL(item: item)
            cachedDetectedColor = Self.computeDetectedColor(item: item)
        }
    }
}

// Cloud Shared Tab — fetches from Supabase with device filter + pagination
struct CloudSharedTabView: View {
    @ObservedObject var syncEngine: SyncEngine
    @Binding var searchText: String
    
    @State private var cloudItems: [SyncEngine.CloudItem] = []
    @State private var isLoading = false
    @State private var hasMoreItems = true
    @State private var errorMessage: String?
    @State private var selectedDeviceFilter: String = "all"
    @State private var knownDevices: [(id: String, name: String)] = []
    
    var body: some View {
        VStack(spacing: 0) {
            // Device filter
            if !knownDevices.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    Picker("", selection: $selectedDeviceFilter) {
                        Text("All Devices").tag("all")
                        ForEach(knownDevices, id: \.id) { device in
                            Text(device.name).tag(device.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity)
                    .controlSize(.small)
                    
                    Button(action: { loadItems(refresh: true) }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 4)
            }
            
            if isLoading && cloudItems.isEmpty {
                VStack(spacing: 12) {
                    Spacer().frame(height: 60)
                    ProgressView()
                        .controlSize(.regular)
                    Text("Loading cloud items...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else if let error = errorMessage, cloudItems.isEmpty {
                VStack(spacing: 12) {
                    Spacer().frame(height: 40)
                    Image(systemName: "exclamationmark.icloud")
                        .font(.system(size: 32))
                        .foregroundColor(.orange)
                    Text("Failed to load")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                    Button("Retry") { loadItems(refresh: true) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            } else if filteredCloudItems.isEmpty {
                EmptyTabView(
                    icon: "icloud.slash",
                    title: "No cloud items",
                    subtitle: "Items synced to Supabase will appear here."
                )
            } else {
                ForEach(filteredCloudItems) { item in
                    CloudRowView(item: item, syncEngine: syncEngine)
                }
                
                if hasMoreItems && !isLoading {
                    Button(action: { loadMore() }) {
                        HStack {
                            Image(systemName: "arrow.down.circle")
                            Text("Load More")
                        }
                        .font(.system(size: 12))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 4)
                } else if isLoading {
                    HStack {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Loading...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .task {
            loadItems(refresh: true)
        }
        .onChange(of: selectedDeviceFilter) { _, _ in
            loadItems(refresh: true)
        }
    }
    
    private var filteredCloudItems: [SyncEngine.CloudItem] {
        guard !searchText.isEmpty else { return cloudItems }
        let query = searchText.lowercased()
        return cloudItems.filter { item in
            item.preview.lowercased().contains(query)
        }
    }
    
    private func loadItems(refresh: Bool) {
        isLoading = true
        errorMessage = nil
        if refresh {
            cloudItems = []
            hasMoreItems = true
        }
        
        Task {
            do {
                let deviceFilter = selectedDeviceFilter == "all" ? nil : selectedDeviceFilter
                let items = try await syncEngine.fetchCloudItemsForUI(
                    limit: 50,
                    beforeTimestamp: nil,
                    deviceFilter: deviceFilter
                )
                cloudItems = items
                hasMoreItems = items.count >= 50
                
                // Build device list from fetched items
                var deviceMap: [String: String] = [:]
                for item in items {
                    if deviceMap[item.deviceId] == nil {
                        deviceMap[item.deviceId] = item.deviceName ?? String(item.deviceId.prefix(8))
                    }
                }
                knownDevices = deviceMap.map { (id: $0.key, name: $0.value) }
                    .sorted { $0.name < $1.name }
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }
    
    private func loadMore() {
        guard let lastItem = cloudItems.last else { return }
        isLoading = true
        
        Task {
            do {
                let deviceFilter = selectedDeviceFilter == "all" ? nil : selectedDeviceFilter
                let moreItems = try await syncEngine.fetchCloudItemsForUI(
                    limit: 50,
                    beforeTimestamp: lastItem.timestamp,
                    deviceFilter: deviceFilter
                )
                cloudItems.append(contentsOf: moreItems)
                hasMoreItems = moreItems.count >= 50
                
                // Update device list
                for item in moreItems {
                    if !knownDevices.contains(where: { $0.id == item.deviceId }) {
                        knownDevices.append((id: item.deviceId, name: item.deviceName ?? String(item.deviceId.prefix(8))))
                    }
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }
}

// Cloud Item Row
struct CloudRowView: View {
    let item: SyncEngine.CloudItem
    @ObservedObject var syncEngine: SyncEngine
    @State private var isHoveringImage = false
    
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Thumbnail for images
            if item.kind == "image", let imageData = item.thumbnailData ?? item.rawData, let nsImage = NSImage(data: imageData) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 32, height: 32)
                    .cornerRadius(6)
                    .clipped()
                    .onHover { hovering in isHoveringImage = hovering }
                    .popover(isPresented: $isHoveringImage, arrowEdge: .leading) {
                        if let fullData = item.rawData, let fullImage = NSImage(data: fullData) {
                            Image(nsImage: fullImage)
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
                
                HStack {
                    Text(item.timestamp, style: .time)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    
                    // Device label
                    Text(item.deviceName ?? String(item.deviceId.prefix(8)))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.cyan)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.cyan.opacity(0.12))
                        .cornerRadius(3)
                    
                    Spacer()
                    
                    HStack(spacing: 4) {
                        // Download to local
                        Button(action: {
                            syncEngine.downloadCloudItemToLocal(item)
                        }) {
                            Image(systemName: "arrow.down.to.line")
                                .foregroundColor(.blue)
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .help("Save to local history")
                    }
                    .onTapGesture {}
                }
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .cornerRadius(8)
        .contentShape(Rectangle())
        .onTapGesture {
            syncEngine.copyCloudItemToClipboard(item)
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

struct URLPreviewView: View {
    let url: URL
    
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "globe")
                .font(.system(size: 12))
                .foregroundColor(.blue)
                .frame(width: 16, height: 16)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(url.host ?? url.absoluteString)
                    .font(.system(size: 10))
                    .foregroundColor(.blue)
                    .lineLimit(1)
            }
        }
        .padding(6)
        .background(Color.blue.opacity(0.06))
        .cornerRadius(6)
    }
}

extension NSColor {
    static func fromHex(_ hex: String) -> NSColor? {
        let cleanHex = hex.trimmingCharacters(in: .alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleanHex).scanHexInt64(&int)
        let r, g, b, a: CGFloat
        switch cleanHex.count {
        case 3: // RGB
            (r, g, b, a) = (CGFloat((int >> 8) * 17) / 255, CGFloat((int >> 4 & 0xF) * 17) / 255, CGFloat((int & 0xF) * 17) / 255, 1)
        case 6: // RRGGBB
            (r, g, b, a) = (CGFloat(int >> 16) / 255, CGFloat(int >> 8 & 0xFF) / 255, CGFloat(int & 0xFF) / 255, 1)
        case 8: // RRGGBBAA
            (r, g, b, a) = (CGFloat(int >> 24) / 255, CGFloat(int >> 16 & 0xFF) / 255, CGFloat(int >> 8 & 0xFF) / 255, CGFloat(int & 0xFF) / 255)
        default:
            return nil
        }
        return NSColor(red: r, green: g, blue: b, alpha: a)
    }
}
