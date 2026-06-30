import AppKit
import Combine
import Darwin

public struct URLPreviewMetadata {
    public let title: String
    public let host: String
    public let icon: NSImage?
}

private struct URLPreviewCacheEntry {
    let metadata: URLPreviewMetadata
    let expiresAt: Date
    var lastAccessedAt: Date
}

private final class URLPreviewSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

@MainActor
public final class URLPreviewStore: ObservableObject {
    public static let shared = URLPreviewStore()

    @Published public private(set) var isEnabled: Bool

    private var cache: [String: URLPreviewCacheEntry] = [:]
    private var inFlight: [String: Task<URLPreviewMetadata, Never>] = [:]
    private let maxCacheEntries: Int
    private let maxConcurrentRequests: Int
    private let cacheTTL: TimeInterval

    init(
        isEnabled: Bool? = nil,
        maxCacheEntries: Int = 128,
        maxConcurrentRequests: Int = 8,
        cacheTTL: TimeInterval = 6 * 60 * 60
    ) {
        self.isEnabled = isEnabled ?? Preferences.shared.urlPreviewsEnabled
        self.maxCacheEntries = max(1, maxCacheEntries)
        self.maxConcurrentRequests = max(1, maxConcurrentRequests)
        self.cacheTTL = cacheTTL
    }

    public func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        Preferences.shared.urlPreviewsEnabled = enabled
        if !enabled {
            inFlight.values.forEach { $0.cancel() }
            inFlight.removeAll()
        }
    }

    public func metadata(for url: URL) async -> URLPreviewMetadata {
        let fallback = Self.fallbackMetadata(for: url)
        guard isEnabled, let requestURL = Self.previewRequestURL(for: url) else {
            return fallback
        }

        let key = Self.cacheKey(for: requestURL)
        let now = Date()
        if var cached = cache[key], cached.expiresAt > now {
            cached.lastAccessedAt = now
            cache[key] = cached
            return cached.metadata
        }
        cache[key] = nil

        if let task = inFlight[key] {
            return await task.value
        }
        guard inFlight.count < maxConcurrentRequests else { return fallback }

        let task = Task { await Self.fetchMetadata(for: requestURL) }
        inFlight[key] = task
        let metadata = await task.value
        inFlight[key] = nil
        guard !Task.isCancelled, isEnabled else { return fallback }
        insert(metadata, forKey: key, now: now)
        return metadata
    }

    public func cancel(for url: URL) {
        guard let requestURL = Self.previewRequestURL(for: url) else { return }
        let key = Self.cacheKey(for: requestURL)
        inFlight[key]?.cancel()
        inFlight[key] = nil
    }

    private func insert(_ metadata: URLPreviewMetadata, forKey key: String, now: Date) {
        cache[key] = URLPreviewCacheEntry(
            metadata: metadata,
            expiresAt: now.addingTimeInterval(cacheTTL),
            lastAccessedAt: now
        )
        while cache.count > maxCacheEntries,
              let oldestKey = cache.min(by: { $0.value.lastAccessedAt < $1.value.lastAccessedAt })?.key {
            cache[oldestKey] = nil
        }
    }

    private static func fetchMetadata(for initialURL: URL) async -> URLPreviewMetadata {
        let fallback = fallbackMetadata(for: initialURL)
        do {
            let title = try await fetchTitleFollowingSafeRedirects(from: initialURL)
            return URLPreviewMetadata(title: title ?? fallback.title, host: fallback.host, icon: nil)
        } catch {
            guard !Task.isCancelled else { return fallback }
            AppLogger.shared.debug(
                "URL metadata unavailable for \(fallback.host): \(error.localizedDescription)",
                category: .network
            )
            return fallback
        }
    }

    private static func fetchTitleFollowingSafeRedirects(from initialURL: URL) async throws -> String? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 8
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = 2
        let delegate = URLPreviewSessionDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var currentURL = initialURL
        for redirectCount in 0...4 {
            try Task.checkCancellation()
            guard await resolvesOnlyToPublicAddresses(currentURL) else {
                throw URLPreviewError.privateDestination
            }

            var request = URLRequest(url: currentURL)
            request.httpMethod = "GET"
            request.timeoutInterval = 6
            request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
            request.setValue("ClipSync-Preview/1", forHTTPHeaderField: "User-Agent")
            request.setValue("bytes=0-262143", forHTTPHeaderField: "Range")

            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw URLPreviewError.invalidResponse
            }
            if (300..<400).contains(http.statusCode) {
                guard redirectCount < 4,
                      let location = http.value(forHTTPHeaderField: "Location"),
                      let redirected = URL(string: location, relativeTo: currentURL)?.absoluteURL,
                      let safeRedirect = previewRequestURL(for: redirected) else {
                    throw URLPreviewError.unsafeRedirect
                }
                currentURL = safeRedirect
                continue
            }
            guard (200..<300).contains(http.statusCode) else {
                throw URLPreviewError.invalidResponse
            }
            let mimeType = http.mimeType?.lowercased() ?? ""
            guard mimeType == "text/html" || mimeType == "application/xhtml+xml" else {
                throw URLPreviewError.unsupportedContent
            }
            if http.expectedContentLength > 262_144 {
                throw URLPreviewError.responseTooLarge
            }

            var data = Data()
            data.reserveCapacity(32_768)
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < 262_144 else { throw URLPreviewError.responseTooLarge }
                data.append(byte)
            }
            return htmlTitle(from: data)
        }
        throw URLPreviewError.unsafeRedirect
    }

    private static func htmlTitle(from data: Data) -> String? {
        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
              let range = html.range(
                of: #"<title[^>]*>([\s\S]*?)</title>"#,
                options: [.regularExpression, .caseInsensitive]
              ) else { return nil }
        let element = String(html[range])
        guard let start = element.firstIndex(of: ">"),
              let end = element.range(of: "</", options: .caseInsensitive)?.lowerBound,
              start < end else { return nil }
        let title = element[element.index(after: start)..<end]
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : String(title.prefix(200))
    }

    static func previewRequestURL(for url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443,
              let host = components.host,
              isPublicPreviewHost(host),
              !isSensitive(url: url) else { return nil }
        components.scheme = "https"
        components.host = host.lowercased()
        components.query = nil
        components.fragment = nil
        return components.url
    }

    static func isSensitive(url: URL) -> Bool {
        let sensitiveTerms = [
            "access_token", "auth", "code", "invite", "key", "magic", "otp", "password",
            "reset", "secret", "session", "sig", "signature", "token", "verify"
        ]
        let path = url.path.lowercased()
        if sensitiveTerms.contains(where: { path.contains($0) }) { return true }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return true
        }
        return components.queryItems?.contains(where: { item in
            let name = item.name.lowercased()
            return sensitiveTerms.contains(where: { name.contains($0) })
        }) == true
    }

    nonisolated static func isPublicPreviewHost(_ host: String) -> Bool {
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !normalized.isEmpty,
              normalized != "localhost",
              !normalized.hasSuffix(".localhost"),
              !normalized.hasSuffix(".local"),
              !normalized.hasSuffix(".internal") else { return false }

        if let ipv4 = ipv4Bytes(normalized) { return isPublicIPv4(ipv4) }
        if let ipv6 = ipv6Bytes(normalized) { return isPublicIPv6(ipv6) }
        return !normalized.contains(":")
    }

    private static func resolvesOnlyToPublicAddresses(_ url: URL) async -> Bool {
        guard let host = url.host(percentEncoded: false) else { return false }
        return await Task.detached(priority: .utility) {
            let addresses = resolvedAddresses(for: host)
            return !addresses.isEmpty && addresses.allSatisfy(isPublicPreviewHost)
        }.value
    }

    nonisolated private static func resolvedAddresses(for host: String) -> [String] {
        var hints = addrinfo(
            ai_flags: AI_ADDRCONFIG,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(first) }

        var addresses: [String] = []
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(
                info.pointee.ai_addr,
                info.pointee.ai_addrlen,
                &buffer,
                socklen_t(buffer.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 {
                addresses.append(String(cString: buffer))
            }
            current = info.pointee.ai_next
        }
        return Array(Set(addresses))
    }

    nonisolated private static func ipv4Bytes(_ host: String) -> [UInt8]? {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
        return withUnsafeBytes(of: address.s_addr) { Array($0) }
    }

    nonisolated private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    nonisolated private static func isPublicIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        let a = bytes[0], b = bytes[1]
        if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
        if a == 100 && (64...127).contains(b) { return false }
        if a == 169 && b == 254 { return false }
        if a == 172 && (16...31).contains(b) { return false }
        if a == 192 && (b == 0 || b == 168) { return false }
        if a == 198 && (b == 18 || b == 19) { return false }
        return true
    }

    nonisolated private static func isPublicIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes.allSatisfy({ $0 == 0 }) { return false }
        if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes.last == 1 { return false }
        if bytes[0] & 0xfe == 0xfc { return false }
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return false }
        if bytes[0] == 0xff { return false }
        return true
    }

    private static func fallbackMetadata(for url: URL) -> URLPreviewMetadata {
        let host = url.host(percentEncoded: false) ?? url.absoluteString
        return URLPreviewMetadata(title: host, host: host, icon: nil)
    }

    private static func cacheKey(for url: URL) -> String {
        url.absoluteString
    }

    var cacheCountForTesting: Int { cache.count }

    func insertForTesting(_ metadata: URLPreviewMetadata, key: String, now: Date) {
        insert(metadata, forKey: key, now: now)
    }
}

private enum URLPreviewError: LocalizedError {
    case invalidResponse
    case privateDestination
    case responseTooLarge
    case unsafeRedirect
    case unsupportedContent

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "The preview server returned an invalid response."
        case .privateDestination: return "The preview resolved to a private network address."
        case .responseTooLarge: return "The preview response exceeded 256 KB."
        case .unsafeRedirect: return "The preview redirected to an unsafe destination."
        case .unsupportedContent: return "The preview response was not HTML."
        }
    }
}
