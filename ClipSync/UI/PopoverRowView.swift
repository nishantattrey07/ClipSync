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
                    .font(.callout)
                    .lineLimit(2)
                    .foregroundColor(.primary)
                    .help(item.clipboardKind == .text ? cachedFullText : "")
                
                // URL Preview
                if let url = cachedDetectedURL {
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
