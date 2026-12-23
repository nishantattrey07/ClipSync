import AppKit
import Combine
import Foundation
import Network

public enum RealtimeConnectionState: Equatable {
    case idle
    case connecting
    case live
    case reconnecting(attempt: Int)
    case actionRequired(String)
}

struct RealtimeReconnectPlan: Equatable {
    let attempt: Int
    let delay: TimeInterval
}

struct RealtimeLifecycleMachine {
    private(set) var state: RealtimeConnectionState = .idle
    private(set) var wantsConnection = false
    private(set) var reconnectAttempt = 0

    mutating func start() -> RealtimeConnectionState {
        wantsConnection = true
        reconnectAttempt = 0
        state = .connecting
        return state
    }

    mutating func connected() -> RealtimeConnectionState {
        reconnectAttempt = 0
        state = .live
        return state
    }

    /// Continues an earlier backoff after a connection that dropped again almost at once.
    mutating func resumeBackoff(after attempt: Int) {
        reconnectAttempt = max(reconnectAttempt, attempt)
    }

    mutating func beginReconnect() -> RealtimeReconnectPlan? {
        guard wantsConnection else { return nil }
        reconnectAttempt += 1
        state = .reconnecting(attempt: reconnectAttempt)
        return RealtimeReconnectPlan(
            attempt: reconnectAttempt,
            delay: min(30, max(1, TimeInterval(1 << min(reconnectAttempt - 1, 5))))
        )
    }

    mutating func requireAction(_ message: String) -> RealtimeConnectionState {
        reconnectAttempt += 1
        state = .actionRequired(message)
        return state
    }

    mutating func stop() -> RealtimeConnectionState {
        wantsConnection = false
        reconnectAttempt = 0
        state = .idle
        return state
    }
}

/// Keeps one live connection to the current channel and replaces it whenever it drops.
///
/// Sessions carry only the network connection. Ending one never touches local history,
/// bookmarks, queued uploads, the inbound journal or the sync cursor.
@MainActor
public final class RealtimeManager: ObservableObject {
    /// A connection that lasted this long counts as healthy and resets the backoff.
    private static let stableConnectionSeconds: TimeInterval = 30
    private static let actionRequiredRetrySeconds: TimeInterval = 60

    @Published public private(set) var connectionState: RealtimeConnectionState = .idle

    public var onItemReceived: ((ClipboardItemRecord) -> Void)?
    public var onDeviceProfileChanged: ((ClipboardDeviceRecord) -> Void)?
    /// The connection is live again and missed items must be fetched.
    public var onReconnected: (() -> Void)?
    public var onConnectionStateChanged: ((RealtimeConnectionState) -> Void)?

    private let makeSession: (String) throws -> any RealtimeSessionProtocol
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let uptime: () -> TimeInterval

    private var session: (any RealtimeSessionProtocol)?
    private var channelId: String?
    private var lifecycle = RealtimeLifecycleMachine()
    private var reconnectTask: Task<Void, Never>?
    /// Changes whenever a session is replaced or stopped, so late results can be ignored.
    private var generation = 0
    private var connectedAt: TimeInterval = 0
    private var attemptBeforeConnecting = 0
    private var systemObserver: RealtimeSystemObserver?

    public convenience init() {
        self.init(
            makeSession: { channelId in
                guard let connection = SupabaseManager.shared.connection else {
                    throw SupabaseError.notInitialized
                }
                return SupabaseRealtimeSession(connection: connection, channelId: channelId)
            }
        )
        guard !RuntimeEnvironment.isRunningTests else { return }
        systemObserver = RealtimeSystemObserver { [weak self] reason in
            self?.reconnectNow(reason: reason)
        }
    }

    init(
        makeSession: @escaping (String) throws -> any RealtimeSessionProtocol,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.makeSession = makeSession
        self.sleep = sleep
        self.uptime = uptime
    }

    /// Opens the first connection. If this throws, reconnecting continues in the background and
    /// `onReconnected` reports success.
    public func subscribe(channelId: String) async throws {
        self.channelId = channelId
        cancelReconnect()
        endSession()
        setConnectionState(lifecycle.start())
        try await openSession(channelId: channelId, isReconnect: false)
    }

    /// Everything the caller depends on changes before this returns; the socket closes later.
    public func unsubscribe() {
        cancelReconnect()
        endSession()
        channelId = nil
        setConnectionState(lifecycle.stop())
    }

    /// Replaces the connection at once, for example after sleep, when the old socket is dead even
    /// if it still looks open.
    func reconnectNow(reason: String) {
        guard lifecycle.wantsConnection, let channelId else { return }
        AppLogger.shared.info("Reconnecting Realtime: \(reason)", category: .network)
        cancelReconnect()
        // Ending the session first makes any attempt still opening count as replaced.
        endSession()
        setConnectionState(lifecycle.start())
        reconnectTask = Task { [weak self] in
            try? await self?.openSession(channelId: channelId, isReconnect: true)
        }
    }

    private func openSession(channelId: String, isReconnect: Bool) async throws {
        try Task.checkCancellation()
        endSession()
        let current = generation
        do {
            let session = try makeSession(channelId)
            self.session = session
            session.onItem = { [weak self] in self?.onItemReceived?($0) }
            session.onDevice = { [weak self] in self?.onDeviceProfileChanged?($0) }
            session.onUnreadableEvent = { [weak self] in
                AppLogger.shared.warning("Unreadable Realtime event; running catch-up", category: .network)
                self?.onReconnected?()
            }
            session.onEnded = { [weak self] in self?.sessionEnded(generation: current) }

            try await session.open()
            guard current == generation else { throw CancellationError() }
        } catch {
            // Stopped or replaced while opening: whoever did that is in charge now.
            guard current == generation else { throw CancellationError() }
            endSession()
            AppLogger.shared.error("Realtime connection failed", category: .network, error: error)
            connectionFailed(error)
            throw error
        }

        attemptBeforeConnecting = lifecycle.reconnectAttempt
        connectedAt = uptime()
        setConnectionState(lifecycle.connected())
        if isReconnect {
            AppLogger.shared.info("Realtime reconnected", category: .network)
            onReconnected?()
        }
    }

    private func sessionEnded(generation: Int) {
        guard generation == self.generation else { return }
        endSession()
        if uptime() - connectedAt < Self.stableConnectionSeconds {
            lifecycle.resumeBackoff(after: attemptBeforeConnecting)
        }
        scheduleReconnect()
    }

    private func endSession() {
        generation += 1
        session?.close()
        session = nil
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func scheduleReconnect() {
        guard let channelId, let plan = lifecycle.beginReconnect() else { return }
        setConnectionState(lifecycle.state)
        AppLogger.shared.warning(
            "Realtime disconnected, reconnecting in \(Int(plan.delay))s (attempt \(plan.attempt))",
            category: .network
        )
        reconnect(to: channelId, after: plan.delay)
    }

    private func reconnect(to channelId: String, after delay: TimeInterval) {
        cancelReconnect()
        reconnectTask = Task { [weak self, sleep] in
            try? await sleep(delay)
            guard !Task.isCancelled else { return }
            try? await self?.openSession(channelId: channelId, isReconnect: true)
        }
    }

    private func connectionFailed(_ error: Error) {
        if lifecycle.wantsConnection, let channelId, RealtimeConnectionPolicy.isActionRequired(error) {
            // The server may be fixed, or the guess from its wording wrong, so keep trying slowly.
            setConnectionState(lifecycle.requireAction(error.localizedDescription))
            reconnect(to: channelId, after: Self.actionRequiredRetrySeconds)
        } else {
            scheduleReconnect()
        }
    }

    private func setConnectionState(_ state: RealtimeConnectionState) {
        guard connectionState != state else { return }
        connectionState = state
        onConnectionStateChanged?(state)
    }
}

/// Reports the moments when an existing connection is probably dead: waking, and network changes.
@MainActor
private final class RealtimeSystemObserver {
    private let monitor = NWPathMonitor()
    private var wakeObserver: NSObjectProtocol?
    private var wasOnline: Bool?

    init(onReconnectNeeded: @escaping @MainActor (String) -> Void) {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { onReconnectNeeded("the Mac woke up") }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let isOnline = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                if isOnline, wasOnline == false { onReconnectNeeded("the network is back") }
                wasOnline = isOnline
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.nishantattrey.ClipSync.network"))
    }

    deinit {
        monitor.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }
}

enum RealtimeConnectionPolicy {
    static func isActionRequired(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.code == 401 || nsError.code == 403 { return true }
        let message = error.localizedDescription.lowercased()
        let permanentMarkers = [
            "42501", "authentication", "authorization", "invalid api key", "invalid jwt",
            "permission denied", "publication", "relation", "schema", "table"
        ]
        return permanentMarkers.contains(where: message.contains)
    }
}
