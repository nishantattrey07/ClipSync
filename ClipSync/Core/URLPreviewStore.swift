import AppKit
import LinkPresentation

public struct URLPreviewMetadata {
    public let title: String
    public let host: String
    public let icon: NSImage?
}

@MainActor
public final class URLPreviewStore {
    public static let shared = URLPreviewStore()

    private var cache: [String: URLPreviewMetadata] = [:]
    private var inFlight: [String: Task<URLPreviewMetadata, Never>] = [:]

    private init() {}

    public func metadata(for url: URL) async -> URLPreviewMetadata {
        let key = Self.cacheKey(for: url)
        if let cached = cache[key] {
            return cached
        }
        if let task = inFlight[key] {
            return await task.value
        }

        let task = Task { @MainActor in
            await Self.fetchMetadata(for: url)
        }
        inFlight[key] = task
        let metadata = await task.value
        cache[key] = metadata
        inFlight[key] = nil
        return metadata
    }

    private static func fetchMetadata(for url: URL) async -> URLPreviewMetadata {
        let fallbackHost = url.host(percentEncoded: false) ?? url.absoluteString
        guard isPublicPreviewHost(fallbackHost) else {
            return URLPreviewMetadata(title: fallbackHost, host: fallbackHost, icon: nil)
        }
        let provider = LPMetadataProvider()
        provider.timeout = 8

        do {
            let metadata = try await provider.startFetchingMetadata(for: url)
            let cleanTitle = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let icon = await loadIcon(from: metadata.iconProvider)
            return URLPreviewMetadata(
                title: cleanTitle.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackHost,
                host: metadata.originalURL?.host(percentEncoded: false) ?? fallbackHost,
                icon: icon
            )
        } catch {
            AppLogger.shared.debug(
                "URL metadata unavailable for \(fallbackHost): \(error.localizedDescription)",
                category: .network
            )
            return URLPreviewMetadata(title: fallbackHost, host: fallbackHost, icon: nil)
        }
    }

    private static func loadIcon(from provider: NSItemProvider?) async -> NSImage? {
        guard let provider, provider.canLoadObject(ofClass: NSImage.self) else { return nil }
        return await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: NSImage.self) { object, _ in
                continuation.resume(returning: object as? NSImage)
            }
        }
    }

    private static func cacheKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.fragment = nil
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        return components.url?.absoluteString ?? url.absoluteString
    }

    static func isPublicPreviewHost(_ host: String) -> Bool {
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if normalized == "localhost"
            || normalized.hasSuffix(".localhost")
            || normalized.hasSuffix(".local")
            || normalized.hasSuffix(".internal") {
            return false
        }

        if normalized == "::1"
            || normalized.hasPrefix("fe80:")
            || normalized.hasPrefix("fc")
            || normalized.hasPrefix("fd") {
            return false
        }

        let octets = normalized.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 {
            let first = octets[0]
            let second = octets[1]
            if first == 0 || first == 10 || first == 127 { return false }
            if first == 169 && second == 254 { return false }
            if first == 172 && (16...31).contains(second) { return false }
            if first == 192 && second == 168 { return false }
        }
        return true
    }
}
