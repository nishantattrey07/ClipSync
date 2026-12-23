import SwiftUI
import SwiftData

struct PopoverRowView: View {
    let item: LocalClipboardItem
    @ObservedObject var syncEngine: SyncEngine
    @Environment(\.modelContext) private var modelContext
    @State private var imagePreview: ImageHoverPreview?
    @State private var isHoveringRow = false
    @State private var showDeleteConfirmation = false
    @State private var showUnbookmarkConfirmation = false
    @State private var deletionErrorMessage: String?
    
    private let presentation: ClipboardRowPresentation
    @State private var previewLoadTask: Task<Void, Never>?

    init(item: LocalClipboardItem, syncEngine: SyncEngine) {
        self.item = item
        self._syncEngine = ObservedObject(wrappedValue: syncEngine)
        self.presentation = ClipboardRowPresentation.of(item)
    }

    var body: some View {
        rowWithLifecycle
    }

    private var rowContent: some View {
        HStack(alignment: .top, spacing: 10) {
            // Only show image if present, use thumbnail if available
            if item.clipboardKind == .image, let nsImage = presentation.thumbnail {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .cornerRadius(6)
                    .clipped()
                    .onHover { hovering in
                        previewLoadTask?.cancel()
                        guard hovering else {
                            imagePreview = nil
                            return
                        }
                        previewLoadTask = Task {
                            let full = await ImageHoverPreview.load(item.rawData)
                            guard !Task.isCancelled else { return }
                            imagePreview = full ?? ImageHoverPreview.decode(item.thumbnailData)
                        }
                    }
                    .popover(item: $imagePreview, arrowEdge: .leading) { preview in
                        ImageHoverPreviewView(preview: preview)
                    }
            } else if item.kind != "image", let color = presentation.color {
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
                    .font(.callout)
                    .lineLimit(2)
                    .foregroundColor(.primary)
                    .help(presentation.tooltip)
                
                // URL Preview
                if let url = presentation.url {
                    URLPreviewView(url: url)
                }
                
                HStack {
                    Text(ClipboardDateFormatting.rowTime(item.timestamp))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .help(ClipboardDateFormatting.fullUTC(item.timestamp))
                        
                    if item.rtfData != nil {
                        Text("RTF")
                            .font(.caption2.weight(.medium))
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
                            if item.isBookmarked,
                               ClipboardHistoryStore.wouldBeRemovedWithoutBookmark(item, context: modelContext) {
                                showUnbookmarkConfirmation = true
                            } else {
                                setBookmarked(!item.isBookmarked)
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
        .confirmationDialog(
            "Remove this bookmark?",
            isPresented: $showUnbookmarkConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove Bookmark", role: .destructive) { setBookmarked(false) }
            Button("Keep Bookmark", role: .cancel) {}
        } message: {
            Text("This item is older than your history keeps, so ClipSync will delete it once it is no longer bookmarked.")
        }
        .alert(
            "Couldn’t Delete Item",
            isPresented: Binding(
                get: { deletionErrorMessage != nil },
                set: { if !$0 { deletionErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { deletionErrorMessage = nil }
        } message: {
            Text(deletionErrorMessage ?? "ClipSync could not delete this item.")
        }
        .onDisappear {
            previewLoadTask?.cancel()
            previewLoadTask = nil
        }
    }

    private func setBookmarked(_ bookmarked: Bool) {
        item.isBookmarked = bookmarked
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            AppLogger.shared.error("Failed to update bookmark", category: .database, error: error)
        }
    }

    private func deleteItem() {
        let itemId = item.id
        do {
            if try !syncEngine.deleteLocalItem(id: itemId) {
                deletionErrorMessage = "This item is no longer present in local history."
            }
        } catch {
            AppLogger.shared.error("Failed to delete clipboard item", category: .database, error: error)
            deletionErrorMessage = "ClipSync couldn’t update local history: \(error.localizedDescription)"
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
