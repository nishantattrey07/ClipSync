import SwiftUI
import SwiftData

enum PopoverTab: String, CaseIterable, Identifiable {
    case local = "Local"
    case shared = "Shared"
    case bookmark = "Bookmarks"
    
    var id: String { self.rawValue }
}

private struct LocalDayGroup: Identifiable {
    let id: Date
    let items: [LocalClipboardItem]
}

private struct SharedDayGroup: Identifiable {
    let id: Date
    let items: [SharedClipboardItem]
}

private struct LocalAvailabilityFingerprint: Hashable {
    let id: UUID
    let bookmarked: Bool
}

private enum ClipboardDateFormatting {
    static func sectionTitle(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    static func rowTime(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    static func fullUTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

public struct PopoverContentView: View {
    @ObservedObject var syncEngine: SyncEngine
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    @State private var selectedTab: PopoverTab = .local
    @State private var searchText: String = ""
    @StateObject private var localAvailability = SharedLocalAvailabilityIndex()
    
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
                .accessibilityLabel("Clipboard section")
                .accessibilityHint("Choose Local, Shared, or Bookmarks")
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
                        .accessibilityLabel("Search clipboard")
                    if !searchText.isEmpty {
                        Button(action: { searchText = "" }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear search")
                        .accessibilityLabel("Clear search")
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
                            ForEach(groupedByDay(deviceItems)) { group in
                                dayHeader(group.id)
                                ForEach(group.items) { item in
                                    PopoverRowView(item: item, syncEngine: syncEngine)
                                }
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
                            ForEach(groupedByDay(bookmarkedItems)) { group in
                                dayHeader(group.id)
                                ForEach(group.items) { item in
                                    PopoverRowView(item: item, syncEngine: syncEngine)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 8)
            }
        }
        .task(id: localAvailabilityFingerprint) {
            localAvailability.rebuild(from: localItems)
        }
    }

    private var localAvailabilityFingerprint: [LocalAvailabilityFingerprint] {
        localItems.map { LocalAvailabilityFingerprint(id: $0.id, bookmarked: $0.isBookmarked) }
    }
    
    private func filteredItems(_ items: [LocalClipboardItem]) -> [LocalClipboardItem] {
        guard !searchText.isEmpty else { return items }
        let query = searchText.lowercased()
        return items.filter { item in
            item.preview.lowercased().contains(query) ||
            (item.kind == "text" && item.rawData.flatMap({ String(data: $0, encoding: .utf8) })?.lowercased().contains(query) == true)
        }
    }

    private func groupedByDay(_ items: [LocalClipboardItem]) -> [LocalDayGroup] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: items) { calendar.startOfDay(for: $0.timestamp) }
        return grouped.keys.sorted(by: >).map { LocalDayGroup(id: $0, items: grouped[$0] ?? []) }
    }

    private func dayHeader(_ date: Date) -> some View {
        Text(ClipboardDateFormatting.sectionTitle(date))
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.top, 4)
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
            let presentation = ConnectionPresentation.resolve(
                configuration: appState.state,
                realtime: syncEngine.realtimeState,
                sync: syncEngine.syncStatus
            )
            VStack(spacing: 6) {
                if !presentation.isLive {
                    HStack(spacing: 8) {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundColor(.orange)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(presentation.title)
                                .font(.caption)
                                .fontWeight(.medium)
                            Text(presentation.detail)
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        if presentation.showsRetry {
                            Button("Retry") {
                                syncEngine.stop()
                                syncEngine.syncStatus = .idle
                                appState.checkConfiguration()
                            }
                            .controlSize(.mini)
                        }
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.1))
                    .cornerRadius(6)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("\(presentation.title). \(presentation.detail)")
                }
                CloudSharedTabView(
                    syncEngine: syncEngine,
                    searchText: $searchText,
                    localAvailability: localAvailability
                )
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
    @State private var showDeleteConfirmation = false
    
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
        let text = computeFullText(item: item).trimmingCharacters(in: .whitespacesAndNewlines)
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
        rowWithLifecycle
    }

    private var rowContent: some View {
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
                    Text(ClipboardDateFormatting.rowTime(item.timestamp))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .help(ClipboardDateFormatting.fullUTC(item.timestamp))
                        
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
                        .help(item.isBookmarked ? "Remove bookmark" : "Add bookmark")
                        .accessibilityLabel(item.isBookmarked ? "Remove bookmark" : "Add bookmark")
                        
                        // Sync Button
                        if item.syncState == "synced" {
                            Image(systemName: "cloud.fill")
                                .foregroundColor(.green)
                                .font(.system(size: 11))
                                .accessibilityLabel("Synced to cloud")
                        } else if item.syncState == SyncEngine.OutboundState.uploading.rawValue {
                            ProgressView()
                                .controlSize(.mini)
                                .help("Uploading")
                                .accessibilityLabel("Uploading to cloud")
                        } else if item.syncState == SyncEngine.OutboundState.retryWaiting.rawValue {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundColor(.orange)
                            }
                            .buttonStyle(.plain)
                            .help(item.syncError ?? "Waiting to retry")
                            .accessibilityLabel("Retry cloud upload")
                            .accessibilityHint(item.syncError ?? "The upload is waiting to retry")
                        } else if item.syncState == SyncEngine.OutboundState.terminalFailure.rawValue
                                    || item.syncState == "failed" {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "exclamationmark.icloud")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                            .help(item.syncError ?? "Upload failed. Click to retry.")
                            .accessibilityLabel("Retry failed cloud upload")
                            .accessibilityHint(item.syncError ?? "Upload failed")
                        } else if item.syncState == SyncEngine.OutboundState.pending.rawValue {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "icloud.and.arrow.up")
                                    .foregroundColor(.orange)
                            }
                            .buttonStyle(.plain)
                            .help("Queued for upload")
                            .accessibilityLabel("Upload queued item now")
                        } else {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "icloud.and.arrow.up")
                                    .foregroundColor(.blue)
                            }
                            .buttonStyle(.plain)
                            .help("Upload to cloud")
                            .accessibilityLabel("Upload to cloud")
                        }
                        
                        // Delete Button
                        Button(role: .destructive, action: {
                            showDeleteConfirmation = true
                        }) {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 4)
                        .help("Delete from local history")
                        .accessibilityLabel("Delete clipboard item")
                        .accessibilityHint("Requires confirmation")
                    }
                    // Block parent .onTapGesture from firing when tapping buttons
                    .onTapGesture {}
                }
            }
        }
    }

    private var styledRow: some View {
        rowContent
        .padding(8)
        .background(syncEngine.activeItemId == item.id ? Color.accentColor.opacity(0.2) : Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .cornerRadius(8)
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    syncEngine.activeItemId == item.id
                        ? Color.accentColor.opacity(0.75)
                        : Color(nsColor: .separatorColor).opacity(0.45),
                    lineWidth: syncEngine.activeItemId == item.id ? 1.5 : 1
                )
        }
    }

    private var interactiveRow: some View {
        styledRow
        .contentShape(Rectangle())
        .focusable()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.kind == "image" ? "Copied image" : item.preview)
        .accessibilityHint("Press Return to copy this item")
        .accessibilityAction(named: "Copy") {
            copyItem()
        }
        .onTapGesture {
            copyItem()
        }
        .onKeyPress(.return, action: copyItemFromKeyboard)
    }

    private var rowWithLifecycle: some View {
        interactiveRow
        .confirmationDialog(
            "Delete this clipboard item?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { deleteItem() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the local copy. Already-synced cloud history is unchanged.")
        }
        .task(id: item.id) {
            populateCachedValues()
        }
    }

    private func deleteItem() {
        syncEngine.cancelSync(itemId: item.id)
        let itemId = item.id
        guard let freshItem = try? modelContext.fetch(
            FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == itemId })
        ).first else { return }
        modelContext.delete(freshItem)
        do {
            try modelContext.save()
        } catch {
            AppLogger.shared.error("Failed to delete clipboard item", category: .database, error: error)
        }
    }

    private func copyItem() {
        syncEngine.copyLocalToClipboard(item)
    }

    private func copyItemFromKeyboard() -> KeyPress.Result {
        copyItem()
        return .handled
    }

    private func populateCachedValues() {
        cachedFullText = Self.computeFullText(item: item)
        cachedDetectedURL = Self.computeDetectedURL(item: item)
        cachedDetectedColor = Self.computeDetectedColor(item: item)
    }
}

// Cloud Shared Tab — fetches from Supabase with device filter + pagination
struct CloudSharedTabView: View {
    @ObservedObject var syncEngine: SyncEngine
    @Binding var searchText: String
    @ObservedObject var localAvailability: SharedLocalAvailabilityIndex
    @ObservedObject private var store = SharedItemsStore.shared
    @ObservedObject private var directory = DeviceDirectoryStore.shared
    @State private var selectedDeviceFilter: UUID?
    
    var body: some View {
        VStack(spacing: 0) {
            // Device filter
            if directory.knownDeviceIds.count > 1 {
                HStack(spacing: 6) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    Picker("", selection: $selectedDeviceFilter) {
                        Text("All Devices").tag(nil as UUID?)
                        ForEach(directory.knownDeviceIds, id: \.self) { deviceId in
                            Text(directory.displayName(for: deviceId)).tag(deviceId as UUID?)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity)
                    .controlSize(.small)
                    .accessibilityLabel("Filter Shared items by device")
                    
                    Button(action: { loadItems(refresh: true) }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                    .help("Refresh Shared items")
                    .accessibilityLabel("Refresh Shared items")
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 4)
            }
            
            if store.isLoading && store.items.isEmpty {
                VStack(spacing: 12) {
                    Spacer().frame(height: 60)
                    ProgressView()
                        .controlSize(.regular)
                    Text("Loading cloud items...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else if let error = store.errorMessage, store.items.isEmpty {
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
                ForEach(groupedCloudItems) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(ClipboardDateFormatting.sectionTitle(group.id))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                            .padding(.top, 4)
                            .padding(.bottom, 1)

                        ForEach(group.items) { item in
                            CloudRowView(
                                item: item,
                                syncEngine: syncEngine,
                                localAvailability: localAvailability
                            )
                        }
                    }
                    .padding(.bottom, 6)
                }
                
                if store.hasMore && !store.isLoading {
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
                } else if store.isLoading {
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
            if store.items.isEmpty {
                await store.loadInitial(deviceFilter: selectedDeviceFilter)
            }
        }
        .onChange(of: selectedDeviceFilter) { _, _ in
            loadItems(refresh: true)
        }
    }
    
    private var filteredCloudItems: [SharedClipboardItem] {
        guard !searchText.isEmpty else { return store.items }
        let query = searchText.lowercased()
        return store.items.filter { item in
            item.preview.lowercased().contains(query)
        }
    }

    private var groupedCloudItems: [SharedDayGroup] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: filteredCloudItems) {
            calendar.startOfDay(for: $0.timestamp)
        }
        return grouped.keys.sorted(by: >).map { SharedDayGroup(id: $0, items: grouped[$0] ?? []) }
    }
    
    private func loadItems(refresh: Bool) {
        Task {
            if refresh {
                await store.loadInitial(deviceFilter: selectedDeviceFilter)
            } else {
                await store.loadNextPage()
            }
        }
    }
    
    private func loadMore() {
        loadItems(refresh: false)
    }
}

// Cloud Item Row
struct CloudRowView: View {
    let item: SharedClipboardItem
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var localAvailability: SharedLocalAvailabilityIndex
    @ObservedObject private var directory = DeviceDirectoryStore.shared
    @State private var isHoveringImage = false
    @State private var fullImageData: Data?
    @State private var isBookmarking = false

    private var detectedURL: URL? {
        guard item.kind == "text",
              let rawData = item.rawData,
              let text = String(data: rawData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else {
            return nil
        }
        return url
    }
    
    var body: some View {
        let localState = localAvailability.state(for: item.id)
        HStack(alignment: .top, spacing: 12) {
            // Thumbnail for images
            if item.kind == "image", let imageData = item.thumbnailData ?? item.rawData, let nsImage = NSImage(data: imageData) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 32, height: 32)
                    .cornerRadius(6)
                    .clipped()
                    .onHover { hovering in
                        isHoveringImage = hovering
                        if hovering, fullImageData == nil {
                            Task {
                                fullImageData = try? await SharedItemsStore.shared
                                    .ensureFullContent(id: item.id).rawData
                            }
                        }
                    }
                    .popover(isPresented: $isHoveringImage, arrowEdge: .leading) {
                        if let fullData = fullImageData ?? item.rawData,
                           let fullImage = NSImage(data: fullData) {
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

                if let failure = item.failure {
                    sharedFailureView(failure)
                }

                if let detectedURL {
                    URLPreviewView(url: detectedURL)
                }
                
                HStack {
                    Text(ClipboardDateFormatting.rowTime(item.timestamp))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .help(ClipboardDateFormatting.fullUTC(item.timestamp))
                    
                    // Device label
                    Text(directory.displayName(for: item.deviceId))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.cyan)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.cyan.opacity(0.12))
                        .cornerRadius(3)
                    
                    Spacer()

                    if localState.available {
                        Text("Available locally")
                            .font(.system(size: 9))
                            .foregroundColor(.green)
                    }
                    
                    HStack(spacing: 4) {
                        Button(action: {
                            isBookmarking = true
                            Task {
                                if await syncEngine.bookmarkSharedItem(id: item.id) {
                                    localAvailability.markAvailable(id: item.id, bookmarked: true)
                                }
                                isBookmarking = false
                            }
                        }) {
                            if isBookmarking {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: localState.bookmarked ? "star.fill" : "star")
                                    .foregroundColor(localState.bookmarked ? .yellow : .secondary)
                            }
                        }
                        .disabled(isBookmarking || localState.bookmarked || item.failure != nil)
                        .buttonStyle(.plain)
                        .help("Save in Bookmarks")
                        .accessibilityLabel(
                            localState.bookmarked ? "Already bookmarked" : "Save in Bookmarks"
                        )
                    }
                    .onTapGesture {}
                }
            }
        }
        .padding(8)
        .background(
            syncEngine.activeItemId == item.id
                ? Color.accentColor.opacity(0.2)
                : Color(nsColor: .controlBackgroundColor).opacity(0.8)
        )
        .cornerRadius(8)
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    syncEngine.activeItemId == item.id
                        ? Color.accentColor.opacity(0.75)
                        : Color(nsColor: .separatorColor).opacity(0.55),
                    lineWidth: syncEngine.activeItemId == item.id ? 1.5 : 1
                )
        }
        .contentShape(Rectangle())
        .focusable()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.kind == "image" ? "Shared image" : item.preview)
        .accessibilityHint("Press Return to copy this Shared item")
        .accessibilityAction(named: "Copy") {
            copyItem()
        }
        .onTapGesture {
            copyItem()
        }
        .onKeyPress(.return, action: copyItemFromKeyboard)
    }

    private func copyItem() {
        guard item.failure == nil else { return }
        Task { await syncEngine.copySharedItemToClipboard(id: item.id) }
    }

    private func copyItemFromKeyboard() -> KeyPress.Result {
        guard item.failure == nil else { return .ignored }
        copyItem()
        return .handled
    }

    private func failureIcon(_ failure: SharedItemFailure) -> String {
        switch failure {
        case .retryable: return "arrow.clockwise.circle"
        case .corrupt: return "exclamationmark.triangle"
        case .incompatible: return "arrow.up.circle"
        case .acknowledged: return "checkmark.circle"
        }
    }

    @ViewBuilder
    private func sharedFailureView(_ failure: SharedItemFailure) -> some View {
        HStack(spacing: 6) {
            Image(systemName: failureIcon(failure))
                .foregroundColor(failureColor(failure))
            Text(failure.message)
                .font(.system(size: 9))
                .foregroundColor(failureColor(failure))
                .lineLimit(2)
            Spacer()
            switch failure {
            case .retryable:
                Button("Retry") {
                    syncEngine.retryInboundItem(id: item.id)
                }
                .buttonStyle(.borderless)
                .controlSize(.mini)
            case .corrupt, .incompatible:
                Button("Acknowledge") {
                    syncEngine.acknowledgeInboundFailure(id: item.id)
                }
                .buttonStyle(.borderless)
                .controlSize(.mini)
                .help("Skip this unreadable cloud item and continue catch-up")
            case .acknowledged:
                EmptyView()
            }
        }
        .onTapGesture {}
    }

    private func failureColor(_ failure: SharedItemFailure) -> Color {
        switch failure {
        case .retryable: return .orange
        case .corrupt, .incompatible: return .red
        case .acknowledged: return .secondary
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
    @ObservedObject private var previewStore = URLPreviewStore.shared
    @State private var metadata: URLPreviewMetadata?
    @State private var isLoading = true
    
    var body: some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            HStack(spacing: 8) {
                Group {
                    if let icon = metadata?.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(systemName: "globe")
                            .font(.system(size: 12))
                            .foregroundColor(.blue)
                    }
                }
                .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(metadata?.title ?? url.host(percentEncoded: false) ?? url.absoluteString)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    Text(metadata?.host ?? url.host(percentEncoded: false) ?? url.absoluteString)
                        .font(.system(size: 9))
                        .foregroundColor(.blue)
                        .lineLimit(1)
                }

                Spacer(minLength: 2)

                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(6)
        .background(Color.blue.opacity(0.06))
        .cornerRadius(6)
        .help("Open \(url.absoluteString)")
        .accessibilityLabel("Open link to \(url.host(percentEncoded: false) ?? url.absoluteString)")
        .accessibilityHint("Opens in your default browser")
        .task(id: "\(url.absoluteString):\(previewStore.isEnabled)") {
            isLoading = true
            metadata = await previewStore.metadata(for: url)
            isLoading = false
        }
        .onDisappear {
            previewStore.cancel(for: url)
        }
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
