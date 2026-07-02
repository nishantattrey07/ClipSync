import Cocoa
import SwiftUI
import SwiftData
import Combine

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var popover: NSPopover!
    var settingsWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var autoRestoreTask: Task<Void, Never>?
    private var hasAttemptedAutoRestore = false
    
    // Core Data / SwiftData container passed from App
    var modelContainer: ModelContainer?
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hosted unit tests launch the app executable. Keep test fixtures isolated from
        // the user's real clipboard, Keychain, network, and persistent store.
        if RuntimeEnvironment.isRunningTests {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            return
        }

        // Create the popover
        let popover = NSPopover()
        popover.contentSize = NSSize(width: 320, height: 500)
        popover.behavior = .transient
        self.popover = popover
        
        self.modelContainer = AppDependencies.shared.modelContainer
        self.setPopoverContent(syncEngine: AppDependencies.shared.syncEngine, appState: AppDependencies.shared.appState)
        
        NotificationCenter.default.addObserver(forName: .closePopover, object: nil, queue: .main) { [weak self] _ in
            self?.popover?.performClose(nil)
        }
        
        if AppDependencies.shared.isPersistentStoreAvailable {
            AppDependencies.shared.syncEngine.startLocalMonitoring()
        } else if let message = AppDependencies.shared.persistenceErrorMessage {
            presentPersistenceError(message)
        }
        
        // Observe AppState to start remote sync once configured
        AppDependencies.shared.appState.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] newState in
                guard let self else { return }
                guard AppDependencies.shared.isPersistentStoreAvailable else { return }
                if newState == .configured {
                    AppDependencies.shared.syncEngine.startRemoteSync()
                    
                    // Auto-restore cloud history for a genuinely empty local store.
                    guard !hasAttemptedAutoRestore, autoRestoreTask == nil else { return }
                    hasAttemptedAutoRestore = true
                    autoRestoreTask = Task { @MainActor in
                        defer { self.autoRestoreTask = nil }
                        let context = AppDependencies.shared.modelContainer.mainContext
                        let countDesc = FetchDescriptor<LocalClipboardItem>()
                        let count: Int
                        do {
                            count = try context.fetchCount(countDesc)
                        } catch {
                            AppLogger.shared.error("Failed to count local items for auto-restore", category: .database, error: error)
                            return
                        }
                        if count == 0 {
                            AppLogger.shared.info("Local DB is empty — auto-restoring from cloud", category: .sync)
                            let restored = await AppDependencies.shared.syncEngine.restoreFromCloud(limit: 50)
                            AppLogger.shared.info("Auto-restore complete: \(restored) items recovered", category: .sync)
                        }
                    }
                } else if newState == .unconfigured {
                    autoRestoreTask?.cancel()
                    autoRestoreTask = nil
                    hasAttemptedAutoRestore = false
                    AppDependencies.shared.syncEngine.stop()
                }
            }
            .store(in: &cancellables)
        
        // Create the status item
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = self.statusItem.button {
            button.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "ClipSync")
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

#if DEBUG
        if CommandLine.arguments.contains("--open-settings") {
            DispatchQueue.main.async { [weak self] in self?.openSettings() }
        }
#endif
    }
    
    func setPopoverContent(syncEngine: SyncEngine, appState: AppState) {
        guard let container = modelContainer else { return }
        
        let contentView = PopoverContentView(syncEngine: syncEngine)
            .frame(width: 320, height: 500)
            .environmentObject(appState)
            .modelContainer(container)
        
        popover.contentViewController = NSHostingController(rootView: contentView)
    }
    
    @objc func togglePopover(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else { return }
        
        if event.type == .rightMouseUp {
            // Right click: Show context menu
            showContextMenu()
        } else {
            // Left click: Toggle popover
            if popover.isShown {
                closePopover(sender)
            } else {
                showPopover(sender)
            }
        }
    }
    
    func showPopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }

        // A menu-bar app can still be inactive when its status item receives the
        // click. Activate before SwiftUI performs the popover's first render, then
        // make the popover key so controls never start in the disabled appearance.
        activateApp()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: NSRectEdge.minY)
        popover.contentViewController?.view.window?.makeKey()
    }
    
    func closePopover(_ sender: AnyObject?) {
        popover.performClose(sender)
    }
    
    func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "ClipSync Settings…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem.separator())
        let clearItem = NSMenuItem(
            title: "Clear Unbookmarked History",
            action: #selector(clearAllHistory),
            keyEquivalent: ""
        )
        menu.addItem(clearItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit ClipSync", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        
        // Use popUp directly — reliable and synchronous, unlike the old
        // statusItem.menu + performClick + nil approach which had timing issues
        if let button = statusItem.button {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
        }
    }
    
    @MainActor
    @objc func openSettings() {
        if settingsWindow == nil {
            guard let container = modelContainer else { return }
            let contentView = ContentView(syncEngine: AppDependencies.shared.syncEngine)
                .environmentObject(AppDependencies.shared.appState)
                .modelContainer(container)
            
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 920, height: 650),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "ClipSync Settings"
            window.contentViewController = NSHostingController(rootView: contentView)
            window.center()
            window.isReleasedWhenClosed = false
            self.settingsWindow = window
        }
        
        settingsWindow?.makeKeyAndOrderFront(nil)
        activateApp()
        
        // Also close popover if it's open
        popover.performClose(nil)
    }
    
    @MainActor
    @objc func clearAllHistory() {
        let alert = NSAlert()
        alert.messageText = "Clear All Clipboard History?"
        alert.informativeText = "This will permanently delete all non-bookmarked clipboard items from this device. Bookmarked items will be preserved. This cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear All")
        alert.addButton(withTitle: "Cancel")
        
        if alert.runModal() == .alertFirstButtonReturn {
            guard let container = modelContainer else { return }
            ClipboardHistoryStore.clearAllNonBookmarked(context: container.mainContext)
        }
    }

    private func activateApp() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func presentPersistenceError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "ClipSync Paused to Protect Your History"
        alert.informativeText = "ClipSync could not open local clipboard history. No database or image files were deleted. Clipboard capture and cloud sync are paused.\n\n\(message)"
        alert.alertStyle = .critical
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
