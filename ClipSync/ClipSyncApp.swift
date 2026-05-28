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
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()
    
    init() {
        syncEngine.onLocalItemCopied = { [weak self] localItem in
            guard let self = self else { return }
            let context = ModelContext(self.modelContainer)
            context.insert(localItem)
            do {
                try context.save()
            } catch {
                print("SwiftData save failed: \(error)")
            }
            
            // Limit to 100 items
            let descriptor = FetchDescriptor<LocalClipboardItem>(sortBy: [SortDescriptor(\.timestamp, order: .forward)])
            if let items = try? context.fetch(descriptor), items.count > 100 {
                let itemsToDelete = items.prefix(items.count - 100)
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

@main
struct ClipSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        Settings {
            ContentView(syncEngine: AppDependencies.shared.syncEngine)
                .environmentObject(AppDependencies.shared.appState)
                .modelContainer(AppDependencies.shared.modelContainer)
                .onChange(of: AppDependencies.shared.appState.state) { _, newState in
                    if newState == .configured {
                        AppDependencies.shared.syncEngine.start()
                    } else if newState == .unconfigured {
                        AppDependencies.shared.syncEngine.stop()
                    }
                }
        }
        // Instead of a main window, we use a Settings scene which doesn't open on launch by default.
        // MenuBarExtra is replaced by the AppDelegate's NSStatusItem
    }
}
