import AppKit
import ImageIO

/// The parts of a row that are costly to work out, computed once per item instead of on every
/// redraw of the list.
struct ClipboardRowPresentation {
    var tooltip = ""
    var url: URL?
    var color: NSColor?
    var thumbnail: NSImage?

    private final class Box {
        let value: ClipboardRowPresentation
        init(_ value: ClipboardRowPresentation) { self.value = value }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 600
        return cache
    }()

    private static let tooltipLimit = 2_000
    /// Longer text cannot be a single usable link, so it is not parsed.
    private static let urlByteLimit = 4_096
    private static let colorLengthLimit = 64

    static func of(_ item: LocalClipboardItem) -> ClipboardRowPresentation {
        cached("local-\(item.id)-\(item.contentHash ?? "")-\(item.thumbnailData?.count ?? 0)") {
            make(
                kind: item.clipboardKind,
                preview: item.preview,
                rawData: { item.rawData },
                thumbnail: item.thumbnailData
            )
        }
    }

    static func of(_ item: SharedClipboardItem) -> ClipboardRowPresentation {
        // A shared image shows its full content until a thumbnail exists.
        let thumbnail = item.kind == .image ? item.thumbnailData ?? item.rawData : nil
        return cached("shared-\(item.id)-\(item.rawData?.count ?? 0)-\(thumbnail?.count ?? 0)") {
            make(kind: item.kind, preview: item.preview, rawData: { item.rawData }, thumbnail: thumbnail)
        }
    }

    private static func cached(
        _ key: String,
        make: () -> ClipboardRowPresentation
    ) -> ClipboardRowPresentation {
        if let box = cache.object(forKey: key as NSString) { return box.value }
        let value = make()
        cache.setObject(Box(value), forKey: key as NSString)
        return value
    }

    static func make(
        kind: ClipboardItemKind,
        preview: String,
        rawData: () -> Data?,
        thumbnail: Data?
    ) -> ClipboardRowPresentation {
        guard kind == .text else {
            return ClipboardRowPresentation(thumbnail: thumbnail.flatMap(NSImage.init(data:)))
        }
        let data = rawData()
        // Four bytes is the longest UTF-8 character, so this prefix always covers the tooltip.
        let text = data.map { String(decoding: $0.prefix(tooltipLimit * 4), as: UTF8.self) } ?? preview
        let isShort = (data?.count ?? preview.utf8.count) <= urlByteLimit
        return ClipboardRowPresentation(
            tooltip: text.count > tooltipLimit ? String(text.prefix(tooltipLimit)) + "…" : text,
            url: isShort ? webURL(in: text) : nil,
            color: preview.count <= colorLengthLimit ? color(in: preview) : nil
        )
    }

    private static func webURL(in text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else { return nil }
        return url
    }

    // MARK: Colours

    private static let rgbPattern = /rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*(?:,\s*([\d.]+))?\s*\)/
    private static let hslPattern = /hsla?\(\s*(\d+)\s*,\s*(\d+)%\s*,\s*(\d+)%\s*(?:,\s*([\d.]+))?\s*\)/

    private static func color(in preview: String) -> NSColor? {
        let text = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { return NSColor.fromHex(String(text.dropFirst())) }
        if let match = text.wholeMatch(of: rgbPattern) {
            return NSColor(
                red: CGFloat(Int(match.1) ?? 0) / 255,
                green: CGFloat(Int(match.2) ?? 0) / 255,
                blue: CGFloat(Int(match.3) ?? 0) / 255,
                alpha: CGFloat(Double(match.4 ?? "1.0") ?? 1)
            )
        }
        if let match = text.wholeMatch(of: hslPattern) {
            return hslColor(
                h: CGFloat(Int(match.1) ?? 0) / 360,
                s: CGFloat(Int(match.2) ?? 0) / 100,
                l: CGFloat(Int(match.3) ?? 0) / 100,
                a: CGFloat(Double(match.4 ?? "1.0") ?? 1)
            )
        }
        return nil
    }

    /// Proper HSL → RGB conversion (HSL lightness ≠ HSB brightness)
    private static func hslColor(h: CGFloat, s: CGFloat, l: CGFloat, a: CGFloat) -> NSColor {
        // If saturation is 0, it's a shade of grey
        guard s > 0 else { return NSColor(red: l, green: l, blue: l, alpha: a) }
        let q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
        let p = 2.0 * l - q
        func channel(_ offset: CGFloat) -> CGFloat {
            var t = h + offset
            if t < 0 { t += 1.0 }
            if t > 1 { t -= 1.0 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6.0 * t }
            if t < 1.0 / 2.0 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0 }
            return p
        }
        return NSColor(red: channel(1.0 / 3.0), green: channel(0), blue: channel(-1.0 / 3.0), alpha: a)
    }
}

enum ClipboardSearch {
    /// Matches the preview first and reads the full text only when the preview was cut short.
    static func matches(_ query: String, preview: String, rawData: () -> Data?) -> Bool {
        if preview.range(of: query, options: .caseInsensitive) != nil { return true }
        guard preview.count > 100, let data = rawData() else { return false }
        return String(decoding: data, as: UTF8.self).range(of: query, options: .caseInsensitive) != nil
    }
}
