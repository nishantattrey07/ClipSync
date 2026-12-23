import AppKit
import Foundation
import Supabase
import XCTest
@testable import ClipSync

@MainActor
final class RealtimeManagerTests: XCTestCase {
    private var sessions: [FakeRealtimeSession] = []
    private var delays: [TimeInterval] = []
    private var now: TimeInterval = 1_000
    private var reconnects = 0
    private var nextResult: Result<Void, Error>? = .success(())

    private func makeManager() -> RealtimeManager {
        let manager = RealtimeManager(
            makeSession: { [unowned self] _ in
                let session = FakeRealtimeSession(result: nextResult)
                sessions.append(session)
                return session
            },
            sleep: { [weak self] delay in await self?.record(delay) },
            uptime: { [unowned self] in now }
        )
        manager.onReconnected = { [unowned self] in reconnects += 1 }
        return manager
    }

    private func record(_ delay: TimeInterval) { delays.append(delay) }

    private func waitUntil(
        _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Condition was not satisfied", file: file, line: line)
    }

    private var openSessions: Int { sessions.count { !$0.isClosed } }

    func testEveryDropUsesANewSessionAndRunsCatchUp() async throws {
        let manager = makeManager()
        try await manager.subscribe(channelId: "a")
        XCTAssertEqual(manager.connectionState, .live)

        for drop in 1...10 {
            now += 60
            sessions.last?.onEnded?()
            await waitUntil { reconnects == drop && manager.connectionState == .live }
        }

        XCTAssertEqual(sessions.count, 11)
        XCTAssertEqual(openSessions, 1)
        XCTAssertTrue(sessions.allSatisfy { $0.openCount == 1 })
        XCTAssertEqual(delays, Array(repeating: 1, count: 10))
    }

    func testAFlappingConnectionBacksOff() async throws {
        let manager = makeManager()
        try await manager.subscribe(channelId: "a")
        for drop in 1...5 {
            sessions.last?.onEnded?()
            await waitUntil { reconnects == drop }
        }
        XCTAssertEqual(delays, [1, 2, 4, 8, 16])
    }

    func testAFailedFirstConnectionKeepsTryingThenReportsSuccess() async {
        nextResult = .failure(CancellationError())
        let manager = makeManager()
        do {
            try await manager.subscribe(channelId: "a")
            XCTFail("The first attempt should fail")
        } catch {}
        nextResult = .success(())
        await waitUntil { manager.connectionState == .live }
        XCTAssertEqual(reconnects, 1)
        XCTAssertEqual(openSessions, 1)
    }

    func testAServerProblemIsShownButConnectingContinuesSlowly() async {
        nextResult = .failure(NSError(
            domain: "Realtime", code: 1, userInfo: [NSLocalizedDescriptionKey: "relation is missing"]
        ))
        let manager = makeManager()
        var states: [RealtimeConnectionState] = []
        manager.onConnectionStateChanged = { [unowned self] in
            states.append($0)
            if $0 == .actionRequired("relation is missing") { nextResult = .success(()) }
        }
        try? await manager.subscribe(channelId: "a")
        await waitUntil { manager.connectionState == .live }
        XCTAssertEqual(states, [.connecting, .actionRequired("relation is missing"), .live])
        XCTAssertEqual(delays, [60])
        XCTAssertEqual(reconnects, 1)
    }

    func testStoppingWhileOpeningDiscardsTheLateSession() async {
        nextResult = nil
        let manager = makeManager()
        let opening = Task { try await manager.subscribe(channelId: "a") }
        await waitUntil { sessions.first?.openCount == 1 }

        manager.unsubscribe()
        XCTAssertEqual(manager.connectionState, .idle)
        sessions[0].finish(.success(()))
        _ = await opening.result

        XCTAssertEqual(manager.connectionState, .idle)
        XCTAssertEqual(openSessions, 0)
        XCTAssertEqual(delays, [])
    }

    func testWakingTwiceWhileOpeningLeavesOneConnection() async throws {
        let manager = makeManager()
        try await manager.subscribe(channelId: "a")
        nextResult = nil
        manager.reconnectNow(reason: "test")
        await waitUntil { sessions.count == 2 }
        nextResult = .success(())
        manager.reconnectNow(reason: "test")
        sessions[1].finish(.failure(CancellationError()))

        await waitUntil { manager.connectionState == .live }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(sessions.count, 3)
        XCTAssertEqual(openSessions, 1)
        XCTAssertEqual(reconnects, 1)
        XCTAssertEqual(delays, [])
    }

    func testWakingDoesNothingWhenDisconnected() {
        let manager = makeManager()
        manager.reconnectNow(reason: "test")
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertEqual(manager.connectionState, .idle)
    }

    func testAnUnreadableEventRunsCatchUp() async throws {
        let manager = makeManager()
        try await manager.subscribe(channelId: "a")
        sessions[0].onUnreadableEvent?()
        XCTAssertEqual(reconnects, 1)
        XCTAssertEqual(manager.connectionState, .live)
    }

    // MARK: Error classification

    func testOnlyClearServerAnswersNeedAttention() {
        let definite: [Error] = [
            PostgrestError(code: "PGRST202", message: "Could not find the function"),
            PostgrestError(message: "Invalid API key"),
            StorageError(statusCode: "404", message: "Bucket not found"),
            DeviceNamePolicyError.empty
        ]
        let temporary: [Error] = [
            URLError(.notConnectedToInternet), URLError(.timedOut), CancellationError(),
            PostgrestError(code: "PGRST002", message: "Could not query the database for the schema cache"),
            StorageError(statusCode: "500", message: "Internal error"),
            httpError(503), httpError(403)
        ]
        for error in definite { XCTAssertTrue(SupabaseFailure.isDefinite(error), "\(error)") }
        for error in temporary { XCTAssertFalse(SupabaseFailure.isDefinite(error), "\(error)") }
    }

    func testOnlyANamedMissingObjectCountsAsMissing() {
        XCTAssertTrue(SupabaseFailure.isMissingObject(StorageError(statusCode: "404", message: "Object not found")))
        XCTAssertFalse(SupabaseFailure.isMissingObject(StorageError(statusCode: "404", message: "Bucket not found")))
        XCTAssertFalse(SupabaseFailure.isMissingObject(httpError(404)))
    }

    private func httpError(_ status: Int) -> HTTPError {
        HTTPError(data: Data(), response: HTTPURLResponse(
            url: URL(string: "http://127.0.0.1")!, statusCode: status, httpVersion: nil, headerFields: nil
        )!)
    }

    // MARK: Private clipboard content

    func testContentMarkedPrivateIsNotCaptured() async throws {
        let pasteboard = NSPasteboard(name: .init("clipsync-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: pasteboard)
        var captured: [String] = []
        monitor.onClipboardChanged = { if case .text(let text, _) = $0 { captured.append(text) } }
        monitor.startMonitoring(interval: 0.02)
        defer { monitor.stopMonitoring() }

        pasteboard.clearContents()
        pasteboard.setString("secret", forType: .string)
        pasteboard.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        try await Task.sleep(for: .milliseconds(150))
        pasteboard.clearContents()
        pasteboard.setString("ordinary", forType: .string)
        await waitUntil { !captured.isEmpty }
        XCTAssertEqual(captured, ["ordinary"])
    }
}

@MainActor
private final class FakeRealtimeSession: RealtimeSessionProtocol {
    var onItem: ((ClipboardItemRecord) -> Void)?
    var onDevice: ((ClipboardDeviceRecord) -> Void)?
    var onUnreadableEvent: (() -> Void)?
    var onEnded: (() -> Void)?
    private(set) var openCount = 0
    private(set) var isClosed = false
    private let result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?

    init(result: Result<Void, Error>?) { self.result = result }

    func open() async throws {
        openCount += 1
        if let result { return try result.get() }
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func finish(_ result: Result<Void, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }

    func close() { isClosed = true }
}
