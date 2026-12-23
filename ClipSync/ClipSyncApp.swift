//
//  ClipSyncApp.swift
//  ClipSync
//
//  Created by Nishant Attrey on 27/05/26.
//

import SwiftData
import SwiftUI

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
