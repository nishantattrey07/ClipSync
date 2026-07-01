import SwiftUI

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
