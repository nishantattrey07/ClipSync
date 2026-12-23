import Foundation
import Supabase

/// One use of a Realtime connection. A session is opened once and thrown away after any drop.
///
/// The SDK caches channels by topic and keeps their old change filters, so reusing a client after
/// a drop makes every reconnect join with more filters than the last.
@MainActor
protocol RealtimeSessionProtocol: AnyObject {
    var onItem: ((ClipboardItemRecord) -> Void)? { get set }
    var onDevice: ((ClipboardDeviceRecord) -> Void)? { get set }
    /// An event arrived that could not be read; ordered catch-up will fetch the item instead.
    var onUnreadableEvent: (() -> Void)? { get set }
    /// Called at most once, and never after `close()`.
    var onEnded: (() -> Void)? { get set }

    func open() async throws
    func close()
}

enum RealtimeSessionError: LocalizedError {
    case endedWhileOpening
    case timedOut

    var errorDescription: String? {
        switch self {
        case .endedWhileOpening: "The Realtime connection closed while it was opening."
        case .timedOut: "The Realtime connection took too long to open."
        }
    }
}

@MainActor
final class SupabaseRealtimeSession: RealtimeSessionProtocol {
    var onItem: ((ClipboardItemRecord) -> Void)?
    var onDevice: ((ClipboardDeviceRecord) -> Void)?
    var onUnreadableEvent: (() -> Void)?
    var onEnded: (() -> Void)?

    private let client: RealtimeClientV2
    private let channel: RealtimeChannelV2
    private var subscriptions: [RealtimeSubscription] = []
    private var subscribeTask: Task<Void, Never>?
    private var openContinuation: CheckedContinuation<Void, Error>?
    /// Longer than the SDK's own 10-second limit.
    private static let openTimeLimit: TimeInterval = 20
    private var isOpen = false
    private var hasDropped = false
    private var isClosed = false

    /// - Parameter channelId: The clipboard channel to follow, or `nil` to only test the service.
    init(connection: SupabaseConnection, channelId: String?) {
        let key = connection.key
        client = RealtimeClientV2(
            url: connection.url.appendingPathComponent("realtime/v1"),
            options: RealtimeClientOptions(
                headers: ["apikey": key, "Authorization": "Bearer \(key)"],
                // The SDK must never reconnect by itself: that competes with ClipSync, and can
                // deadlock like `disconnect()` below.
                reconnectDelay: 86_400,
                // ClipSync owns reconnecting, so one attempt per session is enough.
                maxRetryAttempts: 1,
                accessToken: { key },
                handleAppLifecycle: false
            )
        )
        channel = client.channel(
            channelId.map { "clipsync:channel_id=eq.\($0)" } ?? "clipsync:connection-test"
        )
        if let channelId { observeChanges(channelId: channelId) }
    }

    func open() async throws {
        precondition(subscribeTask == nil && !isClosed, "A Realtime session can be opened only once")
        // The SDK call may never return, so closing and a time limit can both end the wait.
        try await withCheckedThrowingContinuation { continuation in
            openContinuation = continuation
            subscribeTask = Task { [weak self, channel] in
                do {
                    try await channel.subscribeWithError()
                    self?.finishOpening(.success(()))
                } catch {
                    self?.finishOpening(.failure(error))
                }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.openTimeLimit))
                self?.finishOpening(.failure(RealtimeSessionError.timedOut))
            }
        }
        guard !isClosed else { throw CancellationError() }

        isOpen = true
        subscriptions.append(client.onStatusChange { [weak self] status in
            guard status != .connected else { return }
            Task { @MainActor [weak self] in self?.end() }
        })
        subscriptions.append(channel.onStatusChange { [weak self] status in
            guard status == .unsubscribed else { return }
            Task { @MainActor [weak self] in self?.end() }
        })
        // A drop between joining and observing would otherwise go unnoticed.
        guard client.status == .connected, channel.status == .subscribed else {
            hasDropped = true
            throw RealtimeSessionError.endedWhileOpening
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        Self.tearDown(
            client: client,
            channel: channel,
            subscribeTask: subscribeTask,
            subscriptions: subscriptions,
            hasDropped: hasDropped
        )
        subscriptions.removeAll()
        finishOpening(.failure(CancellationError()))
    }

    /// Releases the SDK objects in the background, only once they are quiet.
    ///
    /// The SDK and Swift's `AsyncStream` can deadlock when a waiting task is cancelled just as an
    /// event reaches it: each side holds the lock the other needs. `disconnect()` cancels such a
    /// task, and on the main thread that freezes the whole app. So nothing here is cancelled while
    /// it is busy, and the disconnect runs on a thread of its own that nothing waits for. Events
    /// that still arrive are ignored because the session is closed.
    nonisolated private static func tearDown(
        client: RealtimeClientV2,
        channel: RealtimeChannelV2,
        subscribeTask: Task<Void, Never>?,
        subscriptions: [RealtimeSubscription],
        hasDropped: Bool
    ) {
        Task.detached {
            await subscribeTask?.value
            if !hasDropped { await channel.unsubscribe() }
            // Time for the last reply or the socket's own close event.
            try? await Task.sleep(for: .seconds(1))
            Thread.detachNewThread {
                subscriptions.forEach { $0.cancel() }
                client.disconnect()
                Task.detached { await client.removeChannel(channel) }
            }
        }
    }

    private func finishOpening(_ result: Result<Void, Error>) {
        openContinuation?.resume(with: result)
        openContinuation = nil
    }

    private func end() {
        guard isOpen, !isClosed, !hasDropped else { return }
        hasDropped = true
        onEnded?()
    }

    private func observeChanges(channelId: String) {
        let filter = "channel_id=eq.\(channelId)"
        subscriptions = [
            channel.onPostgresChange(
                InsertAction.self, schema: "public", table: "clipboard_items", filter: filter
            ) { [weak self] action in
                let record = try? action.decodeRecord(as: ClipboardItemRecord.self, decoder: JSONDecoder())
                Task { @MainActor [weak self] in
                    guard let self, !isClosed else { return }
                    if let record { onItem?(record) } else { onUnreadableEvent?() }
                }
            },
            channel.onPostgresChange(
                InsertAction.self, schema: "public", table: "clipboard_devices", filter: filter
            ) { [weak self] action in
                let record = try? action.decodeRecord(as: ClipboardDeviceRecord.self, decoder: JSONDecoder())
                Task { @MainActor [weak self] in self?.deliver(record) }
            },
            channel.onPostgresChange(
                UpdateAction.self, schema: "public", table: "clipboard_devices", filter: filter
            ) { [weak self] action in
                let record = try? action.decodeRecord(as: ClipboardDeviceRecord.self, decoder: JSONDecoder())
                Task { @MainActor [weak self] in self?.deliver(record) }
            }
        ]
    }

    private func deliver(_ device: ClipboardDeviceRecord?) {
        guard !isClosed else { return }
        if let device { onDevice?(device) } else { onUnreadableEvent?() }
    }
}
