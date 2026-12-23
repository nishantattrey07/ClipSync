import Foundation

@MainActor
protocol ClipboardMonitoring: AnyObject {
    var onClipboardChanged: ((ClipboardContent) -> Void)? { get set }
    func startMonitoring(interval: TimeInterval)
    func writeToClipboard(_ content: ClipboardContent)
    /// Writes text that no clipboard history should record.
    func writeSecretToClipboard(_ text: String)
}

extension ClipboardMonitor: ClipboardMonitoring {}

@MainActor
protocol RealtimeManaging: AnyObject {
    var onItemReceived: ((ClipboardItemRecord) -> Void)? { get set }
    var onDeviceProfileChanged: ((ClipboardDeviceRecord) -> Void)? { get set }
    var onReconnected: (() -> Void)? { get set }
    var onConnectionStateChanged: ((RealtimeConnectionState) -> Void)? { get set }
    func subscribe(channelId: String) async throws
    func unsubscribe()
}

extension RealtimeManager: RealtimeManaging {}

@MainActor
protocol CatchUpManaging: AnyObject {
    var pageSize: Int { get }
    func nextPage(channelId: String, after cursor: SyncCursor?) async throws -> [ClipboardItemRecord]
}

extension CatchUpManager: CatchUpManaging {
    var pageSize: Int { Self.pageSize }
}

@MainActor
protocol InboundItemJournaling: AnyObject {
    func enqueue(_ records: [ClipboardItemRecord]) throws
    func remove(id: UUID) throws
    func entry(id: UUID) -> InboundItemJournal.Entry?
    func retryCandidates(channelId: String, now: Date) -> [InboundItemJournal.Entry]
    func retryNow(id: UUID) throws
    func acknowledgePermanentFailure(id: UUID, now: Date) throws
    func markFailed(id: UUID, error: Error, kind: InboundItemJournal.FailureKind, now: Date) throws
    func pending(channelId: String) -> [InboundItemJournal.Entry]
}

extension InboundItemJournal: InboundItemJournaling {}

@MainActor
protocol SharedItemsStoring: AnyObject {
    var deviceFilter: UUID? { get }
    func configure(keys: DerivedKeys)
    func resetConnection()
    func loadInitial(deviceFilter: UUID?) async
    func applyRealtime(_ record: ClipboardItemRecord)
    func item(id: UUID) -> SharedClipboardItem?
    func setInboundFailure(id: UUID, failure: SharedItemFailure)
    func clearInboundFailure(id: UUID)
    func ensureFullContent(id: UUID) async throws -> SharedClipboardItem
}

extension SharedItemsStore: SharedItemsStoring {}

@MainActor
protocol DeviceDirectoryManaging: AnyObject {
    func configure(keys: DerivedKeys)
    func refresh() async throws
    func applyRealtime(_ record: ClipboardDeviceRecord)
}

extension DeviceDirectoryStore: DeviceDirectoryManaging {}

@MainActor
protocol DeviceIdentityProviding: AnyObject {
    var deviceId: UUID? { get }
    func requireIdentity() throws -> DeviceIdentity
}

extension DeviceIdentityStore: DeviceIdentityProviding {}

@MainActor
protocol AppStateProviding: AnyObject {
    var derivedKeys: DerivedKeys? { get }
    /// Uploads wait for this, because the server rejects items from an unregistered device.
    var isDeviceRegistered: Bool { get }
}

extension AppState: AppStateProviding {}

@MainActor
protocol PreferencesProviding: AnyObject {
    var autoSyncEnabled: Bool { get }
}

extension Preferences: PreferencesProviding {}

@MainActor
protocol SyncCursorStoring: AnyObject {
    func save(_ cursor: SyncCursor)
    func load(channelId: String) -> SyncCursor?
}

extension SyncCursorStore: SyncCursorStoring {}

struct SyncClock: Sendable {
    let now: @Sendable () -> Date
    let sleep: @Sendable (TimeInterval) async throws -> Void

    static let live = SyncClock(
        now: Date.init,
        sleep: { delay in
            try await Task.sleep(for: .seconds(max(0, delay)))
        }
    )
}

@MainActor
struct SyncEngineDependencies {
    let sharedStore: any SharedItemsStoring
    let deviceDirectory: any DeviceDirectoryManaging
    let clipboardMonitor: any ClipboardMonitoring
    let realtimeManager: any RealtimeManaging
    let catchUpManager: any CatchUpManaging
    let inboundJournal: any InboundItemJournaling
    let outboundRepository: any OutboundClipboardRepositoryProtocol
    let clipboardRepository: any ClipboardRepositoryProtocol
    let deviceIdentityStore: any DeviceIdentityProviding
    let appState: any AppStateProviding
    let preferences: any PreferencesProviding
    let cursorStore: any SyncCursorStoring
    let notificationCenter: NotificationCenter
    let clock: SyncClock
    var deletedItems: DeletedItemLog = .shared

    static func live() -> SyncEngineDependencies {
        SyncEngineDependencies(
            sharedStore: SharedItemsStore.shared,
            deviceDirectory: DeviceDirectoryStore.shared,
            clipboardMonitor: ClipboardMonitor(),
            realtimeManager: RealtimeManager(),
            catchUpManager: CatchUpManager(),
            inboundJournal: InboundItemJournal(),
            outboundRepository: ClipboardRepository.shared,
            clipboardRepository: ClipboardRepository.shared,
            deviceIdentityStore: DeviceIdentityStore.shared,
            appState: AppState.shared,
            preferences: Preferences.shared,
            cursorStore: SyncCursorStore.shared,
            notificationCenter: .default,
            clock: .live
        )
    }
}
