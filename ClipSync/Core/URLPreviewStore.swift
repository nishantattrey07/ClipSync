import AppKit
import Combine
import Darwin
import Network
import Security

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

nonisolated struct URLPreviewHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
}

nonisolated protocol URLPreviewResolving: Sendable {
    func addresses(for host: String) async throws -> [String]
}

nonisolated protocol URLPreviewTransporting: Sendable {
    func fetch(_ url: URL, pinnedAddress: String) async throws -> URLPreviewHTTPResponse
}

nonisolated struct SystemURLPreviewResolver: URLPreviewResolving {
    func addresses(for host: String) async throws -> [String] {
        let addresses = await Task.detached(priority: .utility) {
            URLPreviewStore.resolvedAddresses(for: host)
        }.value
        guard !addresses.isEmpty else { throw URLPreviewError.dnsResolutionFailed }
        return addresses
    }
}

nonisolated final class PinnedURLPreviewTransport: URLPreviewTransporting, @unchecked Sendable {
    private let bodyLimit = 262_144
    private let responseLimit = 278_528
    private let timeout: TimeInterval = 8

    func fetch(_ url: URL, pinnedAddress: String) async throws -> URLPreviewHTTPResponse {
        guard let hostname = url.host(percentEncoded: false) else {
            throw URLPreviewError.invalidResponse
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, hostname)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let connection = NWConnection(
            host: NWEndpoint.Host(pinnedAddress),
            port: .https,
            using: parameters
        )
        let context = PinnedRequestContext(connection: connection)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                context.install(continuation)
                connection.stateUpdateHandler = { [weak self, weak context] state in
                    guard let self, let context else { return }
                    switch state {
                    case .ready:
                        self.sendRequest(url, hostname: hostname, connection: connection, context: context)
                    case .failed(let error):
                        context.finish(.failure(error))
                    case .cancelled:
                        context.finish(.failure(CancellationError()))
                    default:
                        break
                    }
                }
                connection.start(queue: .global(qos: .utility))
                Task {
                    try? await Task.sleep(for: .seconds(self.timeout))
                    context.finish(.failure(URLError(.timedOut)))
                }
            }
        } onCancel: {
            context.finish(.failure(CancellationError()))
        }
    }

    private func sendRequest(
        _ url: URL,
        hostname: String,
        connection: NWConnection,
        context: PinnedRequestContext
    ) {
        let request = Self.requestText(for: url, hostname: hostname)
        connection.send(content: Data(request.utf8), completion: .contentProcessed { [weak self] error in
            if let error {
                context.finish(.failure(error))
            } else {
                self?.receive(connection: connection, context: context)
            }
        })
    }

    static func requestText(for url: URL, hostname: String) -> String {
        // The encoded form keeps spaces and line breaks out of the request.
        let encodedPath = url.path(percentEncoded: true)
        let path = encodedPath.isEmpty ? "/" : encodedPath
        return "GET \(path) HTTP/1.1\r\nHost: \(hostname)\r\nAccept: text/html,application/xhtml+xml\r\nUser-Agent: ClipSync-Preview/1\r\nRange: bytes=0-262143\r\nConnection: close\r\n\r\n"
    }

    private func receive(connection: NWConnection, context: PinnedRequestContext) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty, !context.append(data, limit: self.responseLimit) {
                // The title is near the top, so the start of a long page is enough.
                context.finish(Result {
                    try Self.parse(context.data, bodyLimit: self.bodyLimit, isTruncated: true)
                })
                return
            }
            if let error {
                context.finish(.failure(error))
            } else if complete {
                do {
                    // A complete page can still be longer than the part that is used.
                    context.finish(.success(try Self.parse(
                        context.data,
                        bodyLimit: self.bodyLimit,
                        isTruncated: context.data.count > self.bodyLimit
                    )))
                } catch {
                    context.finish(.failure(error))
                }
            } else {
                self.receive(connection: connection, context: context)
            }
        }
    }

    static func parse(
        _ data: Data,
        bodyLimit: Int = 262_144,
        isTruncated: Bool = false
    ) throws -> URLPreviewHTTPResponse {
        let separator = Data("\r\n\r\n".utf8)
        guard let boundary = data.range(of: separator),
              let headerText = String(data: data[..<boundary.lowerBound], encoding: .isoLatin1) else {
            throw URLPreviewError.invalidResponse
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first,
              let statusCode = Int(statusLine.split(separator: " ").dropFirst().first ?? "") else {
            throw URLPreviewError.invalidResponse
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon]).lowercased()] = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
        }
        var body = Data(data[boundary.upperBound...])
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            body = try decodeChunked(body, limit: bodyLimit, isTruncated: isTruncated)
        }
        if isTruncated {
            return URLPreviewHTTPResponse(
                statusCode: statusCode, headers: headers, body: Data(body.prefix(bodyLimit))
            )
        }
        if let length = headers["content-length"].flatMap(Int.init), length != body.count {
            throw URLPreviewError.invalidResponse
        }
        guard body.count <= bodyLimit else { throw URLPreviewError.responseTooLarge }
        return URLPreviewHTTPResponse(statusCode: statusCode, headers: headers, body: body)
    }

    private static func decodeChunked(_ data: Data, limit: Int, isTruncated: Bool) throws -> Data {
        var remaining = data
        var output = Data()
        let lineBreak = Data("\r\n".utf8)
        while true {
            guard let lineRange = remaining.range(of: lineBreak),
                  let line = String(data: remaining[..<lineRange.lowerBound], encoding: .ascii),
                  let size = line.split(separator: ";", maxSplits: 1).first
                    .flatMap({ Int($0, radix: 16) }), size >= 0 else {
                if isTruncated { return output }
                throw URLPreviewError.invalidResponse
            }
            remaining.removeSubrange(..<lineRange.upperBound)
            if size == 0 { return output }
            guard size <= remaining.count, size <= limit - output.count else {
                if isTruncated { return output + remaining.prefix(min(size, limit - output.count)) }
                throw URLPreviewError.responseTooLarge
            }
            output.append(remaining.prefix(size))
            remaining.removeFirst(size)
            guard remaining.starts(with: lineBreak) else {
                if isTruncated { return output }
                throw URLPreviewError.invalidResponse
            }
            remaining.removeFirst(lineBreak.count)
        }
    }
}

nonisolated private final class PinnedRequestContext: @unchecked Sendable {
    private let lock = NSLock()
    private let connection: NWConnection
    private var continuation: CheckedContinuation<URLPreviewHTTPResponse, Error>?
    private var completed = false
    /// Set when the request finished before anything was waiting for it.
    private var earlyResult: Result<URLPreviewHTTPResponse, Error>?
    private(set) var data = Data()

    init(connection: NWConnection) { self.connection = connection }

    func install(_ continuation: CheckedContinuation<URLPreviewHTTPResponse, Error>) {
        let result: Result<URLPreviewHTTPResponse, Error>? = lock.withLock {
            if earlyResult == nil { self.continuation = continuation }
            return earlyResult
        }
        if let result { continuation.resume(with: result) }
    }

    func append(_ bytes: Data, limit: Int) -> Bool {
        lock.withLock {
            guard !completed, data.count + bytes.count <= limit else { return false }
            data.append(bytes)
            return true
        }
    }

    func finish(_ result: Result<URLPreviewHTTPResponse, Error>) {
        let continuation: CheckedContinuation<URLPreviewHTTPResponse, Error>? = lock.withLock {
            guard !completed else { return nil }
            completed = true
            if self.continuation == nil { earlyResult = result }
            defer { self.continuation = nil }
            return self.continuation
        }
        connection.cancel()
        continuation?.resume(with: result)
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
    private let resolver: any URLPreviewResolving
    private let transport: any URLPreviewTransporting

    init(
        isEnabled: Bool? = nil,
        maxCacheEntries: Int = 128,
        maxConcurrentRequests: Int = 8,
        cacheTTL: TimeInterval = 6 * 60 * 60,
        resolver: any URLPreviewResolving = SystemURLPreviewResolver(),
        transport: any URLPreviewTransporting = PinnedURLPreviewTransport()
    ) {
        self.isEnabled = isEnabled ?? Preferences.shared.urlPreviewsEnabled
        self.maxCacheEntries = max(1, maxCacheEntries)
        self.maxConcurrentRequests = max(1, maxConcurrentRequests)
        self.cacheTTL = cacheTTL
        self.resolver = resolver
        self.transport = transport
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

        let resolver = self.resolver
        let transport = self.transport
        // Several rows can wait for one request, so a row that scrolls away does not cancel it.
        let task = Task { [weak self] in
            let metadata = await Self.fetchMetadata(
                for: requestURL,
                resolver: resolver,
                transport: transport
            )
            // A cancelled request was already removed, and a newer one may have its place.
            guard !Task.isCancelled, let self, isEnabled else { return fallback }
            inFlight[key] = nil
            insert(metadata, forKey: key, now: now)
            return metadata
        }
        inFlight[key] = task
        return await task.value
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

    private static func fetchMetadata(
        for initialURL: URL,
        resolver: any URLPreviewResolving,
        transport: any URLPreviewTransporting
    ) async -> URLPreviewMetadata {
        let fallback = fallbackMetadata(for: initialURL)
        do {
            let title = try await fetchTitleFollowingSafeRedirects(
                from: initialURL,
                resolver: resolver,
                transport: transport
            )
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

    private static func fetchTitleFollowingSafeRedirects(
        from initialURL: URL,
        resolver: any URLPreviewResolving,
        transport: any URLPreviewTransporting
    ) async throws -> String? {
        var currentURL = initialURL
        for redirectCount in 0...4 {
            try Task.checkCancellation()
            guard let host = currentURL.host(percentEncoded: false) else {
                throw URLPreviewError.privateDestination
            }
            let addresses = try await resolver.addresses(for: host)
            guard !addresses.isEmpty, addresses.allSatisfy(isPublicPreviewHost),
                  let pinnedAddress = addresses.sorted().first else {
                throw URLPreviewError.privateDestination
            }
            let response = try await transport.fetch(currentURL, pinnedAddress: pinnedAddress)
            if (300..<400).contains(response.statusCode) {
                guard redirectCount < 4,
                      let location = response.headers["location"],
                      let redirected = URL(string: location, relativeTo: currentURL)?.absoluteURL,
                      let safeRedirect = previewRequestURL(for: redirected) else {
                    throw URLPreviewError.unsafeRedirect
                }
                currentURL = safeRedirect
                continue
            }
            guard (200..<300).contains(response.statusCode) else {
                throw URLPreviewError.invalidResponse
            }
            let mimeType = response.headers["content-type"]?.split(separator: ";").first
                .map(String.init)?.lowercased() ?? ""
            guard mimeType == "text/html" || mimeType == "application/xhtml+xml" else {
                throw URLPreviewError.unsupportedContent
            }
            guard response.body.count <= 262_144 else { throw URLPreviewError.responseTooLarge }
            return htmlTitle(from: response.body)
        }
        throw URLPreviewError.unsafeRedirect
    }

    private static func htmlTitle(from data: Data) -> String? {
        // A page cut at the size limit can end inside a character of up to four bytes.
        let utf8 = (0...3).lazy.compactMap { String(data: data.dropLast($0), encoding: .utf8) }.first
        guard let html = utf8 ?? String(data: data, encoding: .isoLatin1),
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
        if containsSensitiveTerm(url.path) { return true }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return true
        }
        return components.queryItems?.contains { containsSensitiveTerm($0.name) } == true
    }

    /// Long terms count anywhere. Short ones only as whole words, so `/keyboards` is fine.
    private static func containsSensitiveTerm(_ text: String) -> Bool {
        let anywhere = [
            "password", "passwd", "passcode", "token", "secret", "signature", "session", "oauth",
            "authkey", "authcode", "apikey", "accesskey", "magiclink", "verification", "invitation",
            "credential", "authori", "authenticat", "verify"
        ]
        let words: Set<String> = [
            "auth", "code", "invite", "key", "magic", "otp", "reset", "sig"
        ]
        let lowercased = text.lowercased()
        if anywhere.contains(where: lowercased.contains) { return true }

        // Split `resetCode` and `reset_code` alike.
        let separated = text.replacing(/([a-z0-9])([A-Z])/) { "\($0.1) \($0.2)" }.lowercased()
        return separated.split { !$0.isLetter && !$0.isNumber }.contains { word in
            words.contains(String(word)) || (word.hasSuffix("s") && words.contains(String(word.dropLast())))
        }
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

    nonisolated static func resolvedAddresses(for host: String) -> [String] {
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

#if DEBUG
    var cacheCountForTesting: Int { cache.count }

    func insertForTesting(_ metadata: URLPreviewMetadata, key: String, now: Date) {
        insert(metadata, forKey: key, now: now)
    }
#endif
}

enum URLPreviewError: LocalizedError {
    case dnsResolutionFailed
    case invalidResponse
    case privateDestination
    case responseTooLarge
    case unsafeRedirect
    case unsupportedContent

    var errorDescription: String? {
        switch self {
        case .dnsResolutionFailed: return "The preview hostname could not be resolved."
        case .invalidResponse: return "The preview server returned an invalid response."
        case .privateDestination: return "The preview resolved to a private network address."
        case .responseTooLarge: return "The preview response exceeded 256 KB."
        case .unsafeRedirect: return "The preview redirected to an unsafe destination."
        case .unsupportedContent: return "The preview response was not HTML."
        }
    }
}
