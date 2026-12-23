import SwiftUI
import SwiftData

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
                HStack(spacing: 8) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 11))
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
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                    .help("Refresh Shared items")
                    .accessibilityLabel("Refresh Shared items")
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 8)
            }
            
            if store.errorMessage != nil, !store.items.isEmpty {
                Label("Couldn’t refresh. Showing items loaded earlier.", systemImage: "exclamationmark.icloud")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
            }

            cloudContent
        }
        .onAppear { selectedDeviceFilter = store.deviceFilter }
        .task {
            if store.items.isEmpty {
                await store.loadInitial(deviceFilter: selectedDeviceFilter)
            }
        }
        .onChange(of: selectedDeviceFilter) { _, filter in
            guard filter != store.deviceFilter else { return }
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
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.secondary)
                            .padding(.top, 8)
                            .padding(.bottom, 3)
                            .textCase(nil)
                    }
                }

                if store.hasMore && !store.isLoading {
                    Button(action: { loadMore() }) {
                        Label("Load More", systemImage: "arrow.down.circle")
                            .font(.caption)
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
                    .font(.callout)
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
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .help(ClipboardDateFormatting.fullUTC(item.timestamp))
                    
                    // Device label
                    Text(directory.displayName(for: item.deviceId))
                        .font(.caption2.weight(.medium))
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
                .font(.caption2)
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
