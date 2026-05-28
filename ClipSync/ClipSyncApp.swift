//
//  ClipSyncApp.swift
//  ClipSync
//
//  Created by Nishant Attrey on 27/05/26.
//

import SwiftUI
import SwiftData

struct MenuBarContent: View {
    @Environment(\.openWindow) private var openWindow
    
    var body: some View {
        Button("Open ClipSync") {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("Quit") {
            NSApplication.shared.terminate(nil)
        }
    }
}

class AppDependencies {
    static let shared = AppDependencies()
    let appState = AppState.shared
    let syncEngine = SyncEngine()
    let modelContainer: ModelContainer = {
        let schema = Schema([LocalClipboardItem.self])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            // Schema migration failed — delete old store and retry
            print("[AppDependencies] ModelContainer creation failed: \(error). Deleting old store...")
            let storeURL = modelConfiguration.url
            let fm = FileManager.default
            // Remove the main SQLite file and WAL/SHM sidecars
            for url in [
                storeURL,
                storeURL.deletingLastPathComponent().appendingPathComponent(storeURL.lastPathComponent + "-wal"),
                storeURL.deletingLastPathComponent().appendingPathComponent(storeURL.lastPathComponent + "-shm")
            ] {
                try? fm.removeItem(at: url)
            }
            // Also remove the external storage directory SwiftData uses for @Attribute(.externalStorage)
            let externalDir = storeURL.deletingLastPathComponent().appendingPathComponent(".LocalClipboardItem_SwiftData")
            try? fm.removeItem(at: externalDir)
            
            do {
                return try ModelContainer(for: schema, configurations: [modelConfiguration])
            } catch {
                fatalError("Could not create ModelContainer after migration cleanup: \(error)")
            }
        }
    }()
    
    init() {
        syncEngine.modelContext = modelContainer.mainContext
        syncEngine.onLocalItemCopied = { [weak self] localItem in
            guard let self = self else { return }
            Task { @MainActor in
                let context = self.modelContainer.mainContext
                
                // Check for duplicate (realtime + catch-up can deliver the same item)
                let existingId = localItem.id
                let existing = try? context.fetch(FetchDescriptor<LocalClipboardItem>(predicate: #Predicate { $0.id == existingId }))
                if let existing = existing, !existing.isEmpty {
                    return // Already exists, skip
                }
                
                context.insert(localItem)
                do {
                    try context.save()
                } catch {
                    print("SwiftData save failed: \(error)")
                }
                
                // Limit to 1000 items (excluding bookmarks)
                let descriptor = FetchDescriptor<LocalClipboardItem>(sortBy: [SortDescriptor(\.timestamp, order: .forward)])
                if let items = try? context.fetch(descriptor) {
                    let unbookmarkedItems = items.filter { !$0.isBookmarked }
                    if unbookmarkedItems.count > 1000 {
                        let itemsToDelete = unbookmarkedItems.prefix(unbookmarkedItems.count - 1000)
                        for item in itemsToDelete {
                            context.delete(item)
                        }
                        do {
                            try context.save()
                        } catch {
                            print("SwiftData save failed after cleanup: \(error)")
                        }
                    }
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
