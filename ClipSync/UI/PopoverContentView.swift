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

struct SharedDayGroup: Identifiable {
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

    /// Decodes a reduced copy in the background, so a large image cannot stall the list.
    static func load(_ data: Data?) async -> ImageHoverPreview? {
        guard let data else { return nil }
        let image = await Task.detached(priority: .userInitiated) {
            ContentProcessor.downsampledImage(from: data, maximumPixelSize: 960)
        }.value
        guard let image else { return nil }
        return ImageHoverPreview(
            image: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        )
    }
}

struct ImageHoverPreviewView: View {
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

struct ClipboardRowSurface: ViewModifier {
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

struct ClipboardRowActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

extension View {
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

enum ClipboardDateFormatting {
    private static let utcFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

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
        utcFormatter.string(from: date)
    }
}

public struct PopoverContentView: View {
    @ObservedObject var syncEngine: SyncEngine
    @EnvironmentObject var appState: AppState
    @ObservedObject private var sharedStore = SharedItemsStore.shared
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
                        .font(.callout)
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
        return items.filter { item in
            ClipboardSearch.matches(searchText, preview: item.preview) {
                item.clipboardKind == .text ? item.rawData : nil
            }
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
            .font(.caption2.weight(.semibold))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)
            .padding(.top, 8)
            .padding(.bottom, 3)
            .textCase(nil)
    }
    
    /// Items already loaded stay visible while reconnecting or after an error.
    private var showsSharedList: Bool {
        switch appState.state {
        case .configured: true
        case .unconfigured: false
        case .connecting, .error: !sharedStore.items.isEmpty
        }
    }

    @ViewBuilder
    private var sharedTabContent: some View {
        let saved = localItems.filter { !$0.isFromThisDevice }
        if Self.showsSavedReceivedItems(
            state: appState.state,
            hasCloudItems: !sharedStore.items.isEmpty,
            cloudFailed: sharedStore.errorMessage != nil,
            hasSavedItems: !saved.isEmpty
        ) {
            savedReceivedList(saved)
        } else if showsSharedList {
            sharedList
        } else {
            sharedPlaceholder
        }
    }

    /// After starting offline there is no cloud list yet, but received items are saved on this Mac.
    static func showsSavedReceivedItems(
        state: AppState.State,
        hasCloudItems: Bool,
        cloudFailed: Bool,
        hasSavedItems: Bool
    ) -> Bool {
        guard hasSavedItems, !hasCloudItems else { return false }
        switch state {
        case .configured: return cloudFailed
        case .connecting, .error: return true
        case .unconfigured: return false
        }
    }

    private func savedReceivedList(_ items: [LocalClipboardItem]) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark")
                    .foregroundColor(.orange)
                    .accessibilityHidden(true)
                Text("The cloud list is not available. Showing received items saved on this Mac.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("Retry", action: retryConnection)
                    .controlSize(.mini)
            }
            .padding(8)
            .background(Color.orange.opacity(0.1))
            .cornerRadius(6)
            localList(
                items: filteredItems(items),
                emptyIcon: "magnifyingglass",
                emptyTitle: "No matches",
                emptySubtitle: "No saved item matches your search."
            )
        }
    }

    private func retryConnection() {
        syncEngine.prepareForRetry()
        appState.checkConfiguration()
    }

    @ViewBuilder
    private var sharedPlaceholder: some View {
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
                    Button("Retry", action: retryConnection)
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
            EmptyView()
        }
    }

    private var sharedList: some View {
        let presentation = ConnectionPresentation.resolve(
            configuration: appState.state,
            realtime: syncEngine.realtimeState,
            sync: syncEngine.syncStatus
        )
        return VStack(spacing: 6) {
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
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    if presentation.showsRetry {
                        Button("Retry", action: retryConnection)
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

// Local Item Row
