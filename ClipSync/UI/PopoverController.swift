import AppKit

/// Shows and hides the menu-bar popover.
///
/// AppKit's `.transient` behaviour closes a popover whenever its window loses key status, which
/// also happens for a moment while a menu-bar app is still activating. The popover then closes as
/// soon as it opens and the click appears to do nothing. This controller decides by itself when
/// the popover closes.
final class PopoverController: NSObject, NSPopoverDelegate {
    enum State: String {
        case closed, opening, open, closing
    }

    enum ClickAction: String {
        case open, close, reopen, reopenAfterClosing, ignore
    }

    enum CloseReason: String {
        case iconClick, outsideClick, escape, appSwitch, request
    }

    /// Focus moves around while the app activates; app switches in this period are not dismissals.
    static let activationGracePeriod: TimeInterval = 1

    let popover = NSPopover()
    private(set) var state: State = .closed

    private let statusButton: () -> NSStatusBarButton?
    private var openedAt: TimeInterval = 0
    /// When the current opening or closing began, to notice one that macOS never reported as done.
    private var transitionStartedAt: TimeInterval = 0
    private var reopensAfterClosing = false
    private var lastOutsideClick: (location: NSPoint, time: TimeInterval)?
    private var eventMonitors: [Any] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    init(contentSize: NSSize, statusButton: @escaping () -> NSStatusBarButton?) {
        self.statusButton = statusButton
        super.init()
        popover.contentSize = contentSize
        popover.behavior = .applicationDefined
        popover.delegate = self
    }

    // MARK: - Decisions

    static func clickAction(
        state: State,
        isWindowVisible: Bool,
        clickCount: Int,
        justClosedByThisClick: Bool
    ) -> ClickAction {
        // The mouse-down of this same click already dismissed the popover.
        if justClosedByThisClick { return .ignore }
        switch state {
        case .closed:
            return .open
        case .opening:
            // A double-click, an impatient second click, or the menu bar delivering one click
            // twice must not undo the opening that is already under way.
            return .ignore
        case .open:
            if !isWindowVisible { return .reopen }
            return clickCount > 1 ? .ignore : .close
        case .closing:
            return .reopenAfterClosing
        }
    }

    static func shouldCloseOnAppSwitch(secondsSinceOpening: TimeInterval) -> Bool {
        secondsSinceOpening > activationGracePeriod
    }

    /// A window belongs to the popover if it is the popover, or hangs off it as a child or sheet.
    static func belongsToPopover(_ window: NSWindow?, popoverWindow: NSWindow?) -> Bool {
        guard let popoverWindow else { return false }
        var current = window
        while let candidate = current {
            if candidate === popoverWindow { return true }
            current = candidate.sheetParent ?? candidate.parent
        }
        return false
    }

    // MARK: - Actions

    func handleIconClick(clickCount: Int) {
        settleStalledTransition()
        let action = Self.clickAction(
            state: state,
            isWindowVisible: popoverWindow?.isVisible ?? false,
            clickCount: clickCount,
            justClosedByThisClick: wasJustClosedByThisClick
        )
        AppLogger.shared.info("Menu bar click: state=\(state.rawValue) clicks=\(clickCount) action=\(action.rawValue)", category: .ui)
        switch action {
        case .open:
            show()
        case .close:
            close(reason: .iconClick)
        case .reopen:
            popover.close()
            finishClosing()
            show()
        case .reopenAfterClosing:
            reopensAfterClosing = true
        case .ignore:
            break
        }
    }

    func close(reason: CloseReason) {
        guard state == .open || state == .opening else { return }
        AppLogger.shared.info("Popover closing: reason=\(reason.rawValue)", category: .ui)
        // `close()` also works while a hover preview or dialog is attached; `performClose` does not.
        popover.close()
    }

    private func show() {
        guard let button = statusButton() else {
            AppLogger.shared.error("Popover could not open: the menu bar item has no button", category: .ui)
            return
        }
        reopensAfterClosing = false
        openedAt = ProcessInfo.processInfo.systemUptime
        state = .opening
        startMonitoring()
        // Activate before SwiftUI's first render so controls never start in the disabled look.
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popoverWindow?.makeKey()
        transitionStartedAt = ProcessInfo.processInfo.systemUptime
        if !popover.isShown, popoverWindow == nil {
            AppLogger.shared.error("Popover did not open", category: .ui)
            finishClosing()
        }
    }

    /// The state an unfinished transition should be treated as, or `nil` while it may still finish.
    static func settledState(
        _ state: State,
        isShown: Bool,
        secondsInTransition: TimeInterval
    ) -> State? {
        guard state == .opening || state == .closing, secondsInTransition > 2 else { return nil }
        return isShown ? .open : .closed
    }

    /// Without this, one missed callback would make the icon ignore every later click.
    private func settleStalledTransition() {
        let elapsed = ProcessInfo.processInfo.systemUptime - transitionStartedAt
        guard let settled = Self.settledState(
            state, isShown: popover.isShown, secondsInTransition: elapsed
        ) else { return }
        AppLogger.shared.warning(
            "Popover was stuck in \(state.rawValue); continuing as \(settled.rawValue)", category: .ui
        )
        if settled == .closed { finishClosing() } else { state = settled }
    }

    private var popoverWindow: NSWindow? {
        popover.contentViewController?.viewIfLoaded?.window
    }

    // MARK: - NSPopoverDelegate

    func popoverDidShow(_ notification: Notification) {
        guard state == .opening else { return }
        state = .open
        if popoverWindow?.isKeyWindow == false {
            NSApp.activate()
            popoverWindow?.makeKey()
        }
    }

    func popoverWillClose(_ notification: Notification) {
        state = .closing
        transitionStartedAt = ProcessInfo.processInfo.systemUptime
    }

    func popoverDidClose(_ notification: Notification) {
        // A late callback from an earlier presentation must not affect the current one.
        guard state == .closing else { return }
        finishClosing()
        if reopensAfterClosing { show() }
    }

    private func finishClosing() {
        state = .closed
        stopMonitoring()
    }

    // MARK: - Dismissal

    private var wasJustClosedByThisClick: Bool {
        guard let lastOutsideClick, state == .closed || state == .closing else { return false }
        let location = NSEvent.mouseLocation
        return ProcessInfo.processInfo.systemUptime - lastOutsideClick.time < 0.5
            && abs(location.x - lastOutsideClick.location.x) < 4
            && abs(location.y - lastOutsideClick.location.y) < 4
            && isOverStatusItem(location)
    }

    private func isOverStatusItem(_ location: NSPoint) -> Bool {
        statusButton()?.window?.frame.contains(location) ?? false
    }

    private func startMonitoring() {
        stopMonitoring()
        let mouseDowns: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDowns, handler: { [weak self] _ in
            self?.handleMouseDown(in: nil)
        }) {
            eventMonitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mouseDowns, handler: { [weak self] event in
            // Only an ordinary ClipSync window counts as outside. Menus, dialogs, previews and
            // the menu bar item itself never do.
            if let window = event.window, window.canBecomeMain {
                self?.handleMouseDown(in: window)
            }
            return event
        }) {
            eventMonitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self, event.keyCode == 53,
                  let window = popoverWindow, event.window === window,
                  window.attachedSheet == nil else { return event }
            close(reason: .escape)
            return nil
        }) {
            eventMonitors.append(monitor)
        }

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let isOtherApp = app?.processIdentifier != ProcessInfo.processInfo.processIdentifier
            MainActor.assumeIsolated {
                if isOtherApp { self?.handleAppSwitch() }
            }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAppSwitch() }
        })
    }

    private func stopMonitoring() {
        eventMonitors.forEach(NSEvent.removeMonitor)
        eventMonitors.removeAll()
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers.removeAll()
    }

    private func handleMouseDown(in window: NSWindow?) {
        let location = NSEvent.mouseLocation
        // The icon's own click handler decides what a click on the icon does.
        guard !isOverStatusItem(location),
              !Self.belongsToPopover(window, popoverWindow: popoverWindow) else { return }
        lastOutsideClick = (location, ProcessInfo.processInfo.systemUptime)
        close(reason: .outsideClick)
    }

    private func handleAppSwitch() {
        let elapsed = ProcessInfo.processInfo.systemUptime - openedAt
        guard Self.shouldCloseOnAppSwitch(secondsSinceOpening: elapsed) else { return }
        close(reason: .appSwitch)
    }
}
