import AppKit
import CoreGraphics
import Supabase
import UniformTypeIdentifiers
import XCTest
@testable import ClipSync

@MainActor
final class CaptureAndDisplayTests: XCTestCase {
    // MARK: Search

    func testSearchFindsTextBeyondThePreview() {
        let text = String(repeating: "x", count: 150) + " Needle"
        let preview = String(text.prefix(100)) + "..."
        XCTAssertTrue(ClipboardSearch.matches("needle", preview: preview) { Data(text.utf8) })
        XCTAssertFalse(ClipboardSearch.matches("absent", preview: preview) { Data(text.utf8) })
        XCTAssertFalse(ClipboardSearch.matches("needle", preview: "short") {
            XCTFail("A complete preview needs no full text")
            return nil
        })
    }

    // MARK: Text or image

    private func snapshot(text: String?, rtf: Bool, image: Data?) -> ClipboardSnapshot {
        ClipboardSnapshot(
            containsFileURLs: false, fileURLs: [], imageData: image, imageFormat: image.map { _ in .other },
            text: text, rtfData: rtf ? Data("{\\rtf1}".utf8) : nil
        )
    }

    private func kind(_ content: ClipboardContent) -> String {
        switch content {
        case .text: "text"
        case .image(_, let mimeType, _): mimeType
        case .tooLarge: "too large"
        case .unsupported: "unsupported"
        }
    }

    func testSpreadsheetCopiesAreTextAndImageCopiesStayImages() throws {
        let image = try makeImage(alpha: 1, type: .tiff)
        func result(_ text: String?, rtf: Bool) -> String {
            kind(ContentProcessor.processSnapshot(snapshot(text: text, rtf: rtf, image: image)))
        }
        XCTAssertEqual(result("A\tB\n1\t2", rtf: true), "text")
        XCTAssertEqual(result("one word", rtf: true), "text")
        XCTAssertEqual(result("https://example.com/cat.jpg", rtf: true), "image/jpeg")
        XCTAssertEqual(result("Total:5", rtf: true), "text")
        XCTAssertEqual(result("caption", rtf: false), "image/jpeg")
        XCTAssertEqual(result(" \u{FFFC}\n", rtf: true), "image/jpeg")
        XCTAssertEqual(result(nil, rtf: false), "image/jpeg")
    }

    func testOnlyOversizedContentIsReportedAsTooLarge() {
        let huge = Data(count: ContentProcessor.maxInMemoryImageSize + 1)
        XCTAssertEqual(
            kind(ContentProcessor.processSnapshot(snapshot(text: nil, rtf: false, image: huge))), "too large"
        )
        let broken = Data("not an image".utf8)
        XCTAssertEqual(
            kind(ContentProcessor.processSnapshot(snapshot(text: nil, rtf: false, image: broken))), "unsupported"
        )
        XCTAssertEqual(
            kind(ContentProcessor.processSnapshot(snapshot(text: nil, rtf: false, image: nil))), "unsupported"
        )
    }

    func testTransparentImagesKeepTheirTransparency() throws {
        let transparent = try XCTUnwrap(
            ContentProcessor.canonicalizeImage(try makeImage(alpha: 0.5, type: .tiff), format: .other)
        )
        XCTAssertEqual(transparent.1, "image/png")
        XCTAssertNotNil(ContentProcessor.validateInboundImage(transparent.0, mimeType: "image/png"))
        let opaque = ContentProcessor.canonicalizeImage(try makeImage(alpha: 1, type: .tiff), format: .other)
        XCTAssertEqual(opaque?.1, "image/jpeg", "An unused alpha channel is not transparency")
    }

    private func makeImage(alpha: CGFloat, type: UTType) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        if alpha < 1 {
            context.clear(CGRect(x: 0, y: 0, width: 5, height: 5))
            context.setFillColor(red: 0, green: 0, blue: 1, alpha: alpha)
            context.fill(CGRect(x: 0, y: 0, width: 5, height: 5))
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // MARK: Pasteboard timing

    func testMonitorCapturesQuickCopiesAndSlowWriters() async throws {
        let pasteboard = NSPasteboard(name: .init("clipsync-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: pasteboard)
        var captured: [String] = []
        monitor.onClipboardChanged = { if case .text(let text, _) = $0 { captured.append(text) } }
        monitor.startMonitoring(interval: 0.05)
        defer { monitor.stopMonitoring() }
        func wait(for count: Int) async {
            for _ in 0..<200 where captured.count < count { try? await Task.sleep(for: .milliseconds(10)) }
        }

        for index in 1...3 {
            pasteboard.clearContents()
            pasteboard.setString("copy \(index)", forType: .string)
            try await Task.sleep(for: .milliseconds(250))
        }
        await wait(for: 3)
        XCTAssertEqual(captured, ["copy 1", "copy 2", "copy 3"])

        // This app clears the pasteboard and writes only later.
        pasteboard.clearContents()
        try await Task.sleep(for: .milliseconds(220))
        pasteboard.setString("late", forType: .string)
        await wait(for: 4)
        XCTAssertEqual(captured.last, "late")

        monitor.writeToClipboard(.text("from ClipSync"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(captured.count, 4, "ClipSync's own writes are not captured")
    }

    func testCopiedSecretsAreMarkedPrivate() {
        let pasteboard = NSPasteboard(name: .init("clipsync-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        ClipboardMonitor(pasteboard: pasteboard).writeSecretToClipboard("made-up secret")
        XCTAssertEqual(pasteboard.string(forType: .string), "made-up secret")
        XCTAssertTrue(ContentProcessor.isConcealed(pasteboard.types ?? []))
    }

    // MARK: Offline

    func testReceivedItemsStayVisibleAfterStartingOffline() {
        func shows(_ state: AppState.State, cloud: Bool = false, failed: Bool = true, saved: Bool = true) -> Bool {
            PopoverContentView.showsSavedReceivedItems(
                state: state, hasCloudItems: cloud, cloudFailed: failed, hasSavedItems: saved
            )
        }
        XCTAssertTrue(shows(.configured))
        XCTAssertTrue(shows(.connecting, failed: false))
        XCTAssertTrue(shows(.error("offline")))
        XCTAssertFalse(shows(.configured, cloud: true), "The cloud list is used when it is loaded")
        XCTAssertFalse(shows(.configured, failed: false), "The list is still loading, or really empty")
        XCTAssertFalse(shows(.configured, saved: false))
        XCTAssertFalse(shows(.unconfigured))
    }

    // MARK: Setup

    func testFailedSetupChangesNothing() async throws {
        try XCTSkipUnless(
            Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true,
            "Only development builds keep credentials in memory; others would use the Keychain"
        )
        let appState = AppState.shared
        try KeychainHelper.shared.batchUpdate {
            $0.supabaseURL = "https://old.example"
            $0.publishableKey = "old key"
            $0.clipboardSecret = "old secret"
        }
        defer {
            try? KeychainHelper.shared.batchUpdate {
                $0.supabaseURL = nil
                $0.publishableKey = nil
                $0.clipboardSecret = nil
            }
        }
        let state = appState.state
        do {
            try await appState.configure(
                url: "http://127.0.0.1:1", key: "new key",
                secret: "correct-horse-battery-staple-Quartz-7319", deviceName: "Test"
            )
            XCTFail("Nothing listens on this port")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("validation"), error.localizedDescription)
        }
        let credentials = try KeychainHelper.shared.readCredentials()
        XCTAssertEqual(credentials.supabaseURL, "https://old.example")
        XCTAssertEqual(credentials.publishableKey, "old key")
        XCTAssertEqual(credentials.clipboardSecret, "old secret")
        XCTAssertEqual(appState.state, state)
        XCTAssertNil(SupabaseManager.shared.connection)
        XCTAssertNil(appState.derivedKeys)
    }

    // MARK: Colours and links

    func testSwatchesNeedARealHexColour() {
        for hex in ["fff", "A1B2C3", "11223344"] { XCTAssertNotNil(NSColor.fromHex(hex), hex) }
        for word in ["design", "ffff", "add-me", "12345", "", "ＦＦＦ", "face-d"] {
            XCTAssertNil(NSColor.fromHex(word), word)
        }
        let row = ClipboardRowPresentation.make(kind: .text, preview: "#design", rawData: { nil }, thumbnail: nil)
        XCTAssertNil(row.color)
    }

    func testRowPresentationLimitsWork() {
        let long = "https://example.com/" + String(repeating: "a", count: 10_000)
        let row = ClipboardRowPresentation.make(
            kind: .text, preview: String(long.prefix(100)), rawData: { Data(long.utf8) }, thumbnail: nil
        )
        XCTAssertNil(row.url)
        XCTAssertEqual(row.tooltip.count, 2_001)
        let link = ClipboardRowPresentation.make(
            kind: .text, preview: "x", rawData: { Data(" https://example.com/a \n".utf8) }, thumbnail: nil
        )
        XCTAssertEqual(link.url?.absoluteString, "https://example.com/a")
    }

    func testOrdinaryWordsInLinksAreNotSensitive() throws {
        for link in ["keyboards", "codebase/decode", "author/design", "monkey"] {
            let url = try XCTUnwrap(URL(string: "https://example.com/\(link)"))
            XCTAssertFalse(URLPreviewStore.isSensitive(url: url), link)
        }
        for link in ["reset/abc", "invites/abc", "a?resetCode=1", "a?api_key=1", "a?apikey=1", "my-password", "a?accessToken=1", "verifyemail/abc", "authorize/abc"] {
            let url = try XCTUnwrap(URL(string: "https://example.com/\(link)"))
            XCTAssertTrue(URLPreviewStore.isSensitive(url: url), link)
        }
    }

    func testLongPagesUseTheirFirstPart() throws {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"
        let long = Data((head + "Content-Length: 999999\r\n\r\n<title>Hi</title>é").utf8).dropLast()
        let response = try PinnedURLPreviewTransport.parse(Data(long), isTruncated: true)
        XCTAssertTrue(String(decoding: response.body, as: UTF8.self).contains("<title>Hi</title>"))
        XCTAssertThrowsError(try PinnedURLPreviewTransport.parse(Data(long)))

        let chunked = Data((head + "Transfer-Encoding: chunked\r\n\r\n5\r\nHello\r\nff\r\n Wor").utf8)
        XCTAssertEqual(
            try PinnedURLPreviewTransport.parse(chunked, isTruncated: true).body, Data("Hello Wor".utf8)
        )
    }

    func testRequestUsesTheEncodedPath() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/a%20b%0D%0AX/%C3%A9"))
        let text = PinnedURLPreviewTransport.requestText(for: url, hostname: "example.com")
        XCTAssertTrue(text.hasPrefix("GET /a%20b%0D%0AX/%C3%A9 HTTP/1.1\r\n"))
    }

    func testAPreviewCancelledBeforeItStartsStillFinishes() async {
        let finished = expectation(description: "finished")
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            _ = try? await PinnedURLPreviewTransport().fetch(
                URL(string: "https://127.0.0.1/")!, pinnedAddress: "127.0.0.1"
            )
            finished.fulfill()
        }
        task.cancel()
        await fulfillment(of: [finished], timeout: 3)
    }

    func testARowThatDisappearsDoesNotCancelASharedPreview() async throws {
        let transport = SlowTitleTransport()
        let store = URLPreviewStore(isEnabled: true, resolver: PublicResolver(), transport: transport)
        let url = try XCTUnwrap(URL(string: "https://example.com/page"))
        let first = Task { await store.metadata(for: url).title }
        try await Task.sleep(for: .milliseconds(20))
        let second = Task { await store.metadata(for: url).title }
        first.cancel()
        let title = await second.value
        XCTAssertEqual(title, "Title")
        let again = await store.metadata(for: url).title
        let requests = await transport.count
        XCTAssertEqual(again, "Title")
        XCTAssertEqual(requests, 1)
    }

    // MARK: Log

    func testLogFileRotatesWhileRunning() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("clipsync.log")
        let log = RotatingLogFile(url: url, maximumSize: 100)
        for index in 0..<25 { log.write(Data("line \(index)...\n".utf8)) }
        log.close()

        let current = try String(contentsOf: url, encoding: .utf8)
        let older = try String(contentsOf: url.appendingPathExtension("old"), encoding: .utf8)
        XCTAssertLessThanOrEqual(current.utf8.count, 112)
        XCTAssertLessThanOrEqual(older.utf8.count, 112)
        XCTAssertTrue((older + current).hasSuffix("line 24...\n"))
    }

    func testFailureLogNeverContainsTheServerMessage() {
        let error = PostgrestError(code: "22023", message: "private clipboard text")
        XCTAssertEqual(SupabaseFailure.logDescription(error), "PostgrestError 22023")
        XCTAssertEqual(SupabaseFailure.logDescription(URLError(.timedOut)), "URLError -1001")
    }
}

private struct PublicResolver: URLPreviewResolving {
    func addresses(for host: String) async throws -> [String] { ["93.184.216.34"] }
}

private actor SlowTitleTransport: URLPreviewTransporting {
    private(set) var count = 0

    func fetch(_ url: URL, pinnedAddress: String) async throws -> URLPreviewHTTPResponse {
        count += 1
        try await Task.sleep(for: .milliseconds(100))
        return URLPreviewHTTPResponse(
            statusCode: 200, headers: ["content-type": "text/html"], body: Data("<title>Title</title>".utf8)
        )
    }
}
