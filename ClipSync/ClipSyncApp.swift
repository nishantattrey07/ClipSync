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
}

@MainActor
class AppDependencies {
    static let shared = AppDependencies()
    private var retentionTimer: Timer?
    let appState = AppState.shared
    let syncEngine = SyncEngine()
    let modelContainer: ModelContainer = {
        let schema = Schema([LocalClipboardItem.self])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            // Schema migration failed — delete old store and retry
            AppLogger.shared.error(
                "ModelContainer creation failed, deleting old store", category: .database,
                error: error)
            let storeURL = modelConfiguration.url
            let fm = FileManager.default
            // Remove the main SQLite file and WAL/SHM sidecars
            for url in [
                storeURL,
                storeURL.deletingLastPathComponent().appendingPathComponent(
                    storeURL.lastPathComponent + "-wal"),
                storeURL.deletingLastPathComponent().appendingPathComponent(
                    storeURL.lastPathComponent + "-shm"),
            ] {
                try? fm.removeItem(at: url)
            }
            // Also remove the external storage directory SwiftData uses for @Attribute(.externalStorage)
            let externalDir = storeURL.deletingLastPathComponent().appendingPathComponent(
                ".LocalClipboardItem_SwiftData")
            try? fm.removeItem(at: externalDir)

            // CRITICAL: Since we wiped the local DB, we must reset the catch-up cursor so it
            // redownloads recent history from Supabase instead of thinking it's up to date.
            Preferences.shared.lastSeenItemId = nil
            SyncCursorStore.shared.clear()

            do {
                return try ModelContainer(for: schema, configurations: [modelConfiguration])
            } catch {
                // This is intentionally a fatalError: if the database can't be created even
                // after deleting the old store, the app is in an unrecoverable state.
                // SwiftData requires a valid ModelContainer to function at all.
                fatalError("Could not create ModelContainer after migration cleanup: \(error)")
            }
        }
    }()

    init() {
        syncEngine.modelContext = modelContainer.mainContext
        syncEngine.onLocalItemCopied = { [weak self] localItem in
            guard let self else { return nil }
            let context = self.modelContainer.mainContext

            // Check for duplicate by UUID (realtime + catch-up can deliver the same item)
            let existingId = localItem.id
            let existing = try? context.fetch(
                FetchDescriptor<LocalClipboardItem>(
                    predicate: #Predicate { $0.id == existingId }))
            if let existingItem = existing?.first {
                AppLogger.shared.debug(
                    "Skipping duplicate item (same UUID): \(existingId)", category: .database)
                return existingItem.id
            }

            // Content-hash dedup: reuse the existing persisted UUID so auto-sync can
            // upload an unsynced match instead of looking for a discarded new UUID.
            var dedupMatch: LocalClipboardItem?
            if let hash = localItem.contentHash, !hash.isEmpty {
                let hashToCheck = hash
                let hashMatches = try? context.fetch(
                    FetchDescriptor<LocalClipboardItem>(
                        predicate: #Predicate { $0.contentHash == hashToCheck })
                )
                dedupMatch = hashMatches?.first
            }

            // Older releases switched between SHA-256 and HMAC hashes depending on
            // connection state. Compare the stored bytes as a migration-free fallback.
            if dedupMatch == nil, let rawData = localItem.rawData {
                let kind = localItem.kind
                let candidates = try? context.fetch(
                    FetchDescriptor<LocalClipboardItem>(
                        predicate: #Predicate { $0.kind == kind })
                )
                dedupMatch = candidates?.first { $0.rawData == rawData }
            }

            if let match = dedupMatch {
                match.contentHash = localItem.contentHash ?? match.contentHash
                match.timestamp = max(match.timestamp, localItem.timestamp)
                if localItem.isFromThisDevice {
                    match.preview = localItem.preview
                    match.sourceDevice = localItem.sourceDevice
                    match.isFromThisDevice = true
                    match.rawData = localItem.rawData
                    match.rtfData = localItem.rtfData
                    match.thumbnailData = localItem.thumbnailData
                    match.mimeType = localItem.mimeType
                } else {
                    match.rawData = match.rawData ?? localItem.rawData
                    match.thumbnailData = match.thumbnailData ?? localItem.thumbnailData
                    match.mimeType = match.mimeType ?? localItem.mimeType
                }
                do {
                    try context.save()
                } catch {
                    AppLogger.shared.error(
                        "SwiftData save failed after dedup timestamp update",
                        category: .database,
                        error: error)
                    return nil
                }
                AppLogger.shared.debug(
                    "Dedup: updated existing item with matching content",
                    category: .database)
                return match.id
            }

            context.insert(localItem)
            do {
                try context.save()
            } catch {
                AppLogger.shared.error(
                    "SwiftData save failed", category: .database, error: error)
                return nil
            }

            // Limit to 200 items (excluding bookmarks)
            let descriptor = FetchDescriptor<LocalClipboardItem>(sortBy: [
                SortDescriptor(\.timestamp, order: .forward)
            ])
            if let items = try? context.fetch(descriptor) {
                let unbookmarkedItems = items.filter { !$0.isBookmarked }
                if unbookmarkedItems.count > 200 {
                    let itemsToDelete = unbookmarkedItems.prefix(unbookmarkedItems.count - 200)
                    for item in itemsToDelete {
                        context.delete(item)
                    }
                    do {
                        try context.save()
                    } catch {
                        AppLogger.shared.error(
                            "SwiftData save failed after cleanup", category: .database,
                            error: error)
                    }
                }
            }

            // Time-based retention cleanup
            ClipboardHistoryStore.performRetentionCleanup(context: context)
            return localItem.id
        }

        // Run retention cleanup every 5 minutes
        retentionTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            Task { @MainActor in
                let context = AppDependencies.shared.modelContainer.mainContext
                ClipboardHistoryStore.performRetentionCleanup(context: context)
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
