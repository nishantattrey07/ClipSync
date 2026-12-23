//
//  ClipSyncApp.swift
//  ClipSync
//
//  Created by Nishant Attrey on 27/05/26.
//

import SwiftData
import SwiftUI

enum ClipboardHistoryStore {
    @MainActor
    static func persist(
        _ item: LocalClipboardItem,
        origin: SyncEngine.PersistenceOrigin,
        context: ModelContext
    ) -> UUID? {
        let itemId = item.id
        let existing = try? context.fetch(
            FetchDescriptor<LocalClipboardItem>(
                predicate: #Predicate { $0.id == itemId }
            )
        )
        if let existingItem = existing?.first {
            AppLogger.shared.debug(
                "Skipping duplicate item (same UUID): \(itemId)",
                category: .database
            )
            return existingItem.id
        }

        if origin == .localCapture,
           let hash = item.contentHash,
           !hash.isEmpty {
            let hashMatches = try? context.fetch(
                FetchDescriptor<LocalClipboardItem>(
                    predicate: #Predicate { $0.contentHash == hash }
                )
            )
            if let match = hashMatches?.first {
                match.contentHash = item.contentHash
                match.timestamp = max(match.timestamp, item.timestamp)
                match.preview = item.preview
                match.sourceDevice = item.sourceDevice
                match.isFromThisDevice = true
                match.rawData = item.rawData
                match.rtfData = item.rtfData
                match.thumbnailData = item.thumbnailData
                match.mimeType = item.mimeType
                do {
                    try context.save()
                    AppLogger.shared.debug(
                        "Dedup: updated existing local item with matching content",
                        category: .database
                    )
                    return match.id
                } catch {
                    AppLogger.shared.error(
                        "SwiftData save failed after local dedup update",
                        category: .database,
                        error: error
                    )
                    return nil
                }
            }
        }

        context.insert(item)
        do {
            try context.save()
        } catch {
            AppLogger.shared.error("SwiftData save failed", category: .database, error: error)
            return nil
        }

        enforceHistoryLimit(context: context)
        performRetentionCleanup(context: context)
        return item.id
    }

    @MainActor
    static func clearAllNonBookmarked(context: ModelContext) {
        let descriptor = FetchDescriptor<LocalClipboardItem>(
            predicate: #Predicate { !$0.isBookmarked }
        )
        deleteItems(matching: descriptor, context: context, logMessage: "Failed to clear clipboard history")
    }

    @MainActor
    static func performRetentionCleanup(context: ModelContext) {
        let textRetention = Preferences.shared.textRetentionPeriod
        let imageRetention = Preferences.shared.imageRetentionPeriod

        guard textRetention > 0 || imageRetention > 0 else { return }

        if textRetention > 0 {
            let cutoff = Date().addingTimeInterval(-textRetention)
            let descriptor = FetchDescriptor<LocalClipboardItem>(
                predicate: #Predicate { item in
                    !item.isBookmarked && item.kind == "text" && item.timestamp < cutoff
                }
            )
            deleteItems(matching: descriptor, context: context, logMessage: "Failed to delete expired text items")
        }

        if imageRetention > 0 {
            let cutoff = Date().addingTimeInterval(-imageRetention)
            let descriptor = FetchDescriptor<LocalClipboardItem>(
                predicate: #Predicate { item in
                    !item.isBookmarked && item.kind == "image" && item.timestamp < cutoff
                }
            )
            deleteItems(matching: descriptor, context: context, logMessage: "Failed to delete expired image items")
        }
    }

    @MainActor
    private static func deleteItems(
        matching descriptor: FetchDescriptor<LocalClipboardItem>,
        context: ModelContext,
        logMessage: String
    ) {
        do {
            let items = try context.fetch(descriptor)
            guard !items.isEmpty else { return }
            for item in items {
                context.delete(item)
            }
            try context.save()
        } catch {
            AppLogger.shared.error(logMessage, category: .database, error: error)
        }
    }

    @MainActor
    private static func enforceHistoryLimit(context: ModelContext) {
        let descriptor = FetchDescriptor<LocalClipboardItem>(sortBy: [
            SortDescriptor(\.timestamp, order: .forward)
        ])
        guard let items = try? context.fetch(descriptor) else { return }
        let unbookmarkedItems = items.filter { !$0.isBookmarked }
        guard unbookmarkedItems.count > 200 else { return }

        for item in unbookmarkedItems.prefix(unbookmarkedItems.count - 200) {
            context.delete(item)
        }
        do {
            try context.save()
        } catch {
            AppLogger.shared.error(
                "SwiftData save failed after cleanup",
                category: .database,
                error: error
            )
        }
    }
}

@MainActor
class AppDependencies {
    static let shared = AppDependencies()
    private var retentionTimer: Timer?
    let appState: AppState
    let syncEngine: SyncEngine
    let modelContainer: ModelContainer
    let persistenceErrorMessage: String?

    var isPersistentStoreAvailable: Bool {
        persistenceErrorMessage == nil
    }

    init() {
        BuildIsolation.verify()
        appState = AppState.shared
        syncEngine = SyncEngine()

        if RuntimeEnvironment.isRunningTests {
            do {
                modelContainer = try PersistenceStoreManager.makeInMemoryFallback()
            } catch {
                fatalError("Could not create the isolated test container: \(error)")
            }
            persistenceErrorMessage = nil
        } else {
            do {
                let storeManager = try PersistenceStoreManager.application()
                let openedStore = try storeManager.openStore()
                modelContainer = openedStore.container
                persistenceErrorMessage = nil
                if let snapshotURL = openedStore.migrationSnapshotURL {
                    AppLogger.shared.info(
                        "Created migration safety snapshot at \(snapshotURL.path)",
                        category: .database
                    )
                }
                if openedStore.relocatedLegacyStore {
                    AppLogger.shared.info(
                        "Relocated clipboard history into ClipSync's application support directory",
                        category: .database
                    )
                }
            } catch {
                AppLogger.shared.error(
                    "Persistent clipboard history is unavailable; ClipSync will pause capture and sync without deleting data",
                    category: .database,
                    error: error
                )
                do {
                    modelContainer = try PersistenceStoreManager.makeInMemoryFallback()
                } catch let fallbackError {
                    fatalError("Could not create the recovery UI container: \(fallbackError)")
                }
                persistenceErrorMessage = error.localizedDescription
            }
        }

        syncEngine.modelContext = modelContainer.mainContext
        syncEngine.onLocalItemCopied = { [weak self] localItem, origin in
            guard let self else { return nil }
            return ClipboardHistoryStore.persist(
                localItem,
                origin: origin,
                context: self.modelContainer.mainContext
            )
        }

        if isPersistentStoreAvailable {
            // Run retention cleanup every 5 minutes
            retentionTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
                Task { @MainActor in
                    let context = AppDependencies.shared.modelContainer.mainContext
                    ClipboardHistoryStore.performRetentionCleanup(context: context)
                }
            }
        }
    }
}

@main
struct ClipSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            ContentView(syncEngine: AppDependencies.shared.syncEngine)
                .environmentObject(AppDependencies.shared.appState)
                .modelContainer(AppDependencies.shared.modelContainer)
        }
        // Instead of a main window, we use a Settings scene which doesn't open on launch by default.
        // MenuBarExtra is replaced by the AppDelegate's NSStatusItem
    }
}
