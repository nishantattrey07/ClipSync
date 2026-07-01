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

struct ImageHoverPreview: Identifiable {
    let id = UUID()
    let image: NSImage

    static func decode(_ data: Data?) -> ImageHoverPreview? {
        guard let data,
              let image = NSImage(data: data),
              image.isValid,
              image.size.width > 0,
              image.size.height > 0,
              image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil else {
            return nil
        }
        return ImageHoverPreview(image: image)
    }
}

private struct ImageHoverPreviewView: View {
    let preview: ImageHoverPreview

    var body: some View {
        Image(nsImage: preview.image)
            .resizable()
            .scaledToFit()
            .frame(width: 320, height: 240)
            .padding(8)
    }
}

private struct LocalAvailabilityFingerprint: Hashable {
    let id: UUID
    let bookmarked: Bool
}

private struct ClipboardRowSurface: ViewModifier {
    let isActive: Bool
    let isHovered: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(backgroundColor)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(
                        isActive ? Color.accentColor.opacity(0.9) : .clear,
                        lineWidth: 1.5
                    )
            }
            .overlay(alignment: .bottom) {
                if !isActive {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor).opacity(0.45))
                        .frame(height: 0.5)
                        .padding(.horizontal, 2)
                }
            }
    }

    private var backgroundColor: Color {
        if isActive {
            return Color.accentColor.opacity(0.2)
        }
        if isHovered {
            return Color.primary.opacity(0.055)
        }
        return .clear
    }
}

private struct ClipboardRowActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

private extension View {
    func clipboardListRow() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    func clipboardListStyle() -> some View {
        listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
    }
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
            HStack(spacing: 0) {
                Picker("", selection: $selectedTab) {
                    ForEach(PopoverTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Clipboard section")
                .accessibilityHint("Choose Local, Shared, or Bookmarks")
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            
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
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 7)
            }
            
            Divider()

            tabContent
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
            item.preview.lowercased().contains(query)
        }
    }

    private func groupedByDay(_ items: [LocalClipboardItem]) -> [LocalDayGroup] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: items) { calendar.startOfDay(for: $0.timestamp) }
        return grouped.keys.sorted(by: >).map { LocalDayGroup(id: $0, items: grouped[$0] ?? []) }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .local:
            localList(
                items: filteredItems(localItems.filter { $0.isFromThisDevice }),
                emptyIcon: "doc.on.clipboard",
                emptyTitle: "No clipboard history",
                emptySubtitle: "Items you copy will appear here."
            )
        case .shared:
            sharedTabContent
        case .bookmark:
            localList(
                items: filteredItems(localItems.filter { $0.isBookmarked }),
                emptyIcon: "star",
                emptyTitle: "No bookmarks",
                emptySubtitle: "Star items to keep them from being auto-deleted."
            )
        }
    }

    @ViewBuilder
    private func localList(
        items: [LocalClipboardItem],
        emptyIcon: String,
        emptyTitle: String,
        emptySubtitle: String
    ) -> some View {
        if items.isEmpty {
            EmptyTabView(icon: emptyIcon, title: emptyTitle, subtitle: emptySubtitle)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(groupedByDay(items)) { group in
                    Section {
                        ForEach(group.items) { item in
                            PopoverRowView(item: item, syncEngine: syncEngine)
                                .clipboardListRow()
                        }
                    } header: {
                        dayHeader(group.id)
                    }
                }
            }
            .clipboardListStyle()
        }
    }

    private func dayHeader(_ date: Date) -> some View {
        Text(ClipboardDateFormatting.sectionTitle(date))
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)
            .padding(.top, 8)
            .padding(.bottom, 3)
            .textCase(nil)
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
    @State private var imagePreview: ImageHoverPreview?
    @State private var isHoveringRow = false
    @State private var showDeleteConfirmation = false
    
    private let cachedFullText: String
    private let cachedDetectedURL: URL?
    private let cachedDetectedColor: NSColor?
    
    // Static regex patterns — compiled once, not per-render per-row
    private static let rgbPattern = /rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*(?:,\s*([\d.]+))?\s*\)/
    private static let hslPattern = /hsla?\(\s*(\d+)\s*,\s*(\d+)%\s*,\s*(\d+)%\s*(?:,\s*([\d.]+))?\s*\)/

    init(item: LocalClipboardItem, syncEngine: SyncEngine) {
        self.item = item
        self._syncEngine = ObservedObject(wrappedValue: syncEngine)
        self.cachedFullText = Self.computeFullText(item: item)
        self.cachedDetectedURL = Self.computeDetectedURL(item: item)
        self.cachedDetectedColor = Self.computeDetectedColor(item: item)
    }
    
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
        if item.clipboardKind == .text, let data = item.rawData, let text = String(data: data, encoding: .utf8) {
            return text
        }
        return item.preview
    }
    
    private static func computeDetectedURL(item: LocalClipboardItem) -> URL? {
        guard item.clipboardKind == .text else { return nil }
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
        guard item.clipboardKind == .text else { return nil }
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
        HStack(alignment: .top, spacing: 10) {
            // Only show image if present, use thumbnail if available
            if item.clipboardKind == .image, let imageData = item.thumbnailData, let nsImage = NSImage(data: imageData) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .cornerRadius(6)
                    .clipped()
                    .onHover { hovering in
                        imagePreview = hovering
                            ? ImageHoverPreview.decode(item.rawData)
                                ?? ImageHoverPreview.decode(item.thumbnailData)
                            : nil
                    }
                    .popover(item: $imagePreview, arrowEdge: .leading) { preview in
                        ImageHoverPreviewView(preview: preview)
                    }
            } else if item.kind != "image", let color = cachedDetectedColor {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: color))
                    .frame(width: 36, height: 36)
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
                    .help(item.clipboardKind == .text ? cachedFullText : "")
                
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
                    HStack(spacing: 2) {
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
                        .buttonStyle(ClipboardRowActionButtonStyle())
                        .help(item.isBookmarked ? "Remove bookmark" : "Add bookmark")
                        .accessibilityLabel(item.isBookmarked ? "Remove bookmark" : "Add bookmark")
                        
                        // Sync Button
                        if item.outboundState == .synced {
                            Image(systemName: "cloud.fill")
                                .foregroundColor(.green)
                                .font(.system(size: 11))
                                .frame(width: 24, height: 24)
                                .accessibilityLabel("Synced to cloud")
                        } else if item.outboundState == .uploading {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 24, height: 24)
                                .help("Uploading")
                                .accessibilityLabel("Uploading to cloud")
                        } else if item.outboundState == .retryWaiting {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundColor(.orange)
                            }
                            .buttonStyle(ClipboardRowActionButtonStyle())
                            .help(item.syncError ?? "Waiting to retry")
                            .accessibilityLabel("Retry cloud upload")
                            .accessibilityHint(item.syncError ?? "The upload is waiting to retry")
                        } else if item.outboundState == .terminalFailure
                                    || item.outboundState == .legacyFailed {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "exclamationmark.icloud")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(ClipboardRowActionButtonStyle())
                            .help(item.syncError ?? "Upload failed. Click to retry.")
                            .accessibilityLabel("Retry failed cloud upload")
                            .accessibilityHint(item.syncError ?? "Upload failed")
                        } else if item.outboundState == .pending {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "icloud.and.arrow.up")
                                    .foregroundColor(.orange)
                            }
                            .buttonStyle(ClipboardRowActionButtonStyle())
                            .help("Queued for upload")
                            .accessibilityLabel("Upload queued item now")
                        } else {
                            Button(action: {
                                syncEngine.syncItemManually(itemId: item.id)
                            }) {
                                Image(systemName: "icloud.and.arrow.up")
                                    .foregroundColor(.blue)
                            }
                            .buttonStyle(ClipboardRowActionButtonStyle())
                            .help("Upload to cloud")
                            .accessibilityLabel("Upload to cloud")
                        }
                        
                        // Delete Button
                        Button(role: .destructive, action: {
                            showDeleteConfirmation = true
                        }) {
                            Image(systemName: "trash")
                                .foregroundColor(.secondary)
                                .font(.system(size: 11))
                        }
                        .buttonStyle(ClipboardRowActionButtonStyle())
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
            .modifier(
                ClipboardRowSurface(
                    isActive: syncEngine.activeItemId == item.id,
                    isHovered: isHoveringRow
                )
            )
            .onHover { isHoveringRow = $0 }
    }

    private var interactiveRow: some View {
        styledRow
        .contentShape(Rectangle())
        .focusable()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.clipboardKind == .image ? "Copied image" : item.preview)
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
            
            cloudContent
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

    @ViewBuilder
    private var cloudContent: some View {
        if store.isLoading && store.items.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text("Loading cloud items...")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = store.errorMessage, store.items.isEmpty {
            VStack(spacing: 12) {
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 16)
        } else if filteredCloudItems.isEmpty {
            EmptyTabView(
                icon: "icloud.slash",
                title: "No cloud items",
                subtitle: "Items synced to Supabase will appear here."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(groupedCloudItems) { group in
                    Section {
                        ForEach(group.items) { item in
                            CloudRowView(
                                item: item,
                                syncEngine: syncEngine,
                                localAvailability: localAvailability
                            )
                            .clipboardListRow()
                        }
                    } header: {
                        Text(ClipboardDateFormatting.sectionTitle(group.id))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(.top, 8)
                            .padding(.bottom, 3)
                            .textCase(nil)
                    }
                }

                if store.hasMore && !store.isLoading {
                    Button(action: { loadMore() }) {
                        Label("Load More", systemImage: "arrow.down.circle")
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .clipboardListRow()
                } else if store.isLoading {
                    HStack {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Loading...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .clipboardListRow()
                }
            }
            .clipboardListStyle()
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
    @State private var imagePreview: ImageHoverPreview?
    @State private var isHoveringRow = false
    @State private var previewLoadTask: Task<Void, Never>?
    @State private var isBookmarking = false

    private var detectedURL: URL? {
        guard item.kind == .text,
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
        HStack(alignment: .top, spacing: 10) {
            // Thumbnail for images
            if item.kind == .image, let imageData = item.thumbnailData ?? item.rawData, let nsImage = NSImage(data: imageData) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .cornerRadius(6)
                    .clipped()
                    .onHover { hovering in
                        previewLoadTask?.cancel()
                        previewLoadTask = nil
                        guard hovering else {
                            imagePreview = nil
                            return
                        }
                        if let preview = ImageHoverPreview.decode(item.rawData) {
                            imagePreview = preview
                            return
                        }
                        previewLoadTask = Task {
                            let data = try? await SharedItemsStore.shared
                                .ensureFullContent(id: item.id).rawData
                            guard !Task.isCancelled else { return }
                            imagePreview = ImageHoverPreview.decode(data)
                        }
                    }
                    .popover(item: $imagePreview, arrowEdge: .leading) { preview in
                        ImageHoverPreviewView(preview: preview)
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
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.green)
                            .frame(width: 20, height: 24)
                            .help("Available locally")
                            .accessibilityLabel("Available locally")
                    }
                    
                    HStack(spacing: 2) {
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
                        .buttonStyle(ClipboardRowActionButtonStyle())
                        .help("Save in Bookmarks")
                        .accessibilityLabel(
                            localState.bookmarked ? "Already bookmarked" : "Save in Bookmarks"
                        )
                    }
                    .onTapGesture {}
                }
            }
        }
        .modifier(
            ClipboardRowSurface(
                isActive: syncEngine.activeItemId == item.id,
                isHovered: isHoveringRow
            )
        )
        .onHover { isHoveringRow = $0 }
        .contentShape(Rectangle())
        .focusable()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.kind == .image ? "Shared image" : item.preview)
        .accessibilityHint("Press Return to copy this Shared item")
        .accessibilityAction(named: "Copy") {
            copyItem()
        }
        .onTapGesture {
            copyItem()
        }
        .onKeyPress(.return, action: copyItemFromKeyboard)
        .onDisappear {
            previewLoadTask?.cancel()
            previewLoadTask = nil
        }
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
            HStack(spacing: 6) {
                Group {
                    if let icon = metadata?.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(systemName: "globe")
                            .font(.system(size: 10))
                            .foregroundColor(.blue)
                    }
                }
                .frame(width: 14, height: 14)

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
        .padding(.vertical, 2)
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
