import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ClipSync

@MainActor
final class ContentProcessorTests: XCTestCase {
    func testTextSnapshotProcessingDoesNotRequirePasteboardAccess() {
        let snapshot = ClipboardSnapshot(
            containsFileURLs: false,
            fileURLs: [],
            imageData: nil,
            imageFormat: nil,
            text: "hello",
            rtfData: nil
        )
        guard case .text(let value, _) = ContentProcessor.processSnapshot(snapshot) else {
            return XCTFail("Expected text clipboard content")
        }
        XCTAssertEqual(value, "hello")
    }

    func testImageIOCanonicalizationAndThumbnailRunOffMainThread() async throws {
        let source = NSImage(size: NSSize(width: 800, height: 600))
        source.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 800, height: 600).fill()
        source.unlockFocus()
        let tiff = try XCTUnwrap(source.tiffRepresentation)

        let result = await Task.detached(priority: .utility) {
            let canonical = ContentProcessor.canonicalizeImage(tiff, format: .other)
            let thumbnail = canonical.flatMap { ContentProcessor.generateThumbnail(from: $0.0) }
            return (pthread_main_np() != 0, canonical, thumbnail)
        }.value

        XCTAssertFalse(result.0)
        XCTAssertEqual(result.1?.1, "image/jpeg")
        XCTAssertNotNil(result.2)
        XCTAssertLessThan(result.2?.count ?? .max, result.1?.0.count ?? 0)
    }

    func testOversizedInMemoryImageIsRejectedBeforeDecode() {
        XCTAssertTrue(ContentProcessor.isSourceImageSizeAllowed(ContentProcessor.maxInMemoryImageSize))
        XCTAssertFalse(ContentProcessor.isSourceImageSizeAllowed(ContentProcessor.maxInMemoryImageSize + 1))
    }

    func testCapturePrefersPNGOverLargerTIFFRepresentation() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let png = try makePNG(width: 40, height: 30)
        pasteboard.declareTypes([.png, .tiff], owner: nil)
        pasteboard.setData(png, forType: .png)
        pasteboard.setData(Data(repeating: 1, count: png.count * 2), forType: .tiff)

        let snapshot = ContentProcessor.captureClipboard(pasteboard)

        XCTAssertEqual(snapshot.imageData, png)
        XCTAssertEqual(snapshot.imageFormat, .png)
    }

    func testCompressedImageWithUnsafeDecodedDimensionsIsRejectedBeforeDecode() throws {
        let tooWide = try makePNG(
            width: ContentProcessor.maxImageDimension + 1,
            height: 1
        )

        XCTAssertFalse(ContentProcessor.imageDimensionsAreAllowed(tooWide))
        XCTAssertNil(ContentProcessor.canonicalizeImage(tooWide, format: .png))
        XCTAssertNil(ContentProcessor.generateThumbnail(from: tooWide))
    }

    func testInboundImageRequiresDecodableBytesAndMatchingMIMEType() throws {
        let png = try makePNG(width: 40, height: 30)

        XCTAssertNotNil(ContentProcessor.validateInboundImage(png, mimeType: "image/png"))
        XCTAssertNil(ContentProcessor.validateInboundImage(png, mimeType: "image/jpeg"))
        XCTAssertNil(ContentProcessor.validateInboundImage(png, mimeType: nil))
        XCTAssertNil(
            ContentProcessor.validateInboundImage(
                Data("authenticated but not an image".utf8),
                mimeType: "image/png"
            )
        )
    }

    func testDecodedPixelBudgetAcceptsBoundaryAndRejectsLargerDecodedImages() {
        XCTAssertTrue(ContentProcessor.imageDimensionsAreAllowed(width: 8_000, height: 5_000))
        XCTAssertFalse(ContentProcessor.imageDimensionsAreAllowed(width: 8_000, height: 5_001))
        XCTAssertFalse(ContentProcessor.imageDimensionsAreAllowed(width: 0, height: 100))
    }

    func testMaximumPixelImageProcessingKeepsMainActorResponsive() async throws {
        let png = try makePNG(width: 8_000, height: 5_000)
        XCTAssertLessThan(png.count, ContentProcessor.maxInMemoryImageSize)
        XCTAssertTrue(ContentProcessor.imageDimensionsAreAllowed(png))
        let snapshot = ClipboardSnapshot(
            containsFileURLs: false,
            fileURLs: [],
            imageData: png,
            imageFormat: .png,
            text: nil,
            rtfData: nil
        )
        let heartbeat = expectation(description: "main actor heartbeat")
        let processingStartedAt = ProcessInfo.processInfo.systemUptime

        let processing = Task { await ContentProcessor.process(snapshot) }
        Task { @MainActor in heartbeat.fulfill() }
        await fulfillment(of: [heartbeat], timeout: 0.1)
        let result = await processing.value
        let processingDuration = ProcessInfo.processInfo.systemUptime - processingStartedAt

        guard case .image(let data, let mimeType, let thumbnail) = result else {
            return XCTFail("Expected accepted 40-megapixel image")
        }
        XCTAssertLessThan(processingDuration, 1.0, "40-megapixel processing exceeded its Release budget")
        XCTAssertEqual(data, png)
        XCTAssertEqual(mimeType, "image/png")
        XCTAssertNotNil(thumbnail)
    }

    func testMaximumPixelImageProcessingPerformance() throws {
        let png = try makePNG(width: 8_000, height: 5_000)
        let snapshot = ClipboardSnapshot(
            containsFileURLs: false,
            fileURLs: [],
            imageData: png,
            imageFormat: .png,
            text: nil,
            rtfData: nil
        )
        let options = XCTMeasureOptions()
        options.iterationCount = 1

        measure(
            metrics: [XCTClockMetric(), XCTMemoryMetric()],
            options: options
        ) {
            let completed = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                _ = ContentProcessor.processSnapshot(snapshot)
                completed.signal()
            }
            XCTAssertEqual(completed.wait(timeout: .now() + 10), .success)
        }
    }

    func testHoverPreviewRequiresAValidDecodedImage() throws {
        XCTAssertNil(ImageHoverPreview.decode(Data("not an image".utf8)))
        XCTAssertNil(ImageHoverPreview.decode(Data()))
        XCTAssertNil(ImageHoverPreview.decode(nil))

        let source = NSImage(size: NSSize(width: 40, height: 30))
        source.lockFocus()
        NSColor.systemGreen.setFill()
        NSRect(x: 0, y: 0, width: 40, height: 30).fill()
        source.unlockFocus()

        let preview = ImageHoverPreview.decode(try XCTUnwrap(source.tiffRepresentation))
        XCTAssertNotNil(preview)
        XCTAssertGreaterThan(preview?.image.size.width ?? 0, 0)
        XCTAssertGreaterThan(preview?.image.size.height ?? 0, 0)
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            output,
            UTType.png.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
