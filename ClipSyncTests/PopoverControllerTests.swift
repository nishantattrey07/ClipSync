import AppKit
import XCTest
@testable import ClipSync

@MainActor
final class PopoverControllerTests: XCTestCase {
    private func action(
        _ state: PopoverController.State,
        visible: Bool = true,
        clicks: Int = 1,
        justClosed: Bool = false
    ) -> PopoverController.ClickAction {
        PopoverController.clickAction(
            state: state,
            isWindowVisible: visible,
            clickCount: clicks,
            justClosedByThisClick: justClosed
        )
    }

    func testPopoverIsNotDismissedByAppKitFocusChanges() {
        let controller = PopoverController(contentSize: NSSize(width: 320, height: 500)) { nil }
        XCTAssertEqual(controller.popover.behavior, .applicationDefined)
    }

    func testClickOpensOrClosesAccordingToState() {
        XCTAssertEqual(action(.closed, visible: false), .open)
        XCTAssertEqual(action(.open), .close)
        XCTAssertEqual(action(.closing), .reopenAfterClosing)
    }

    func testClickRecoversWhenPopoverIsMarkedOpenButNotVisible() {
        XCTAssertEqual(action(.open, visible: false), .reopen)
    }

    func testDoubleClickLeavesPopoverOpen() {
        XCTAssertEqual(action(.opening, clicks: 2), .ignore)
        XCTAssertEqual(action(.opening, clicks: 1), .ignore)
        XCTAssertEqual(action(.open, clicks: 2), .ignore)
    }

    func testClickThatAlreadyDismissedThePopoverDoesNotReopenIt() {
        XCTAssertEqual(action(.closed, visible: false, justClosed: true), .ignore)
    }

    func testFocusChangesDuringActivationDoNotClose() {
        XCTAssertFalse(PopoverController.shouldCloseOnAppSwitch(secondsSinceOpening: 0.6))
        XCTAssertTrue(PopoverController.shouldCloseOnAppSwitch(secondsSinceOpening: 1.5))
    }

    func testAMissedCallbackCannotBlockTheIcon() {
        func settled(_ state: PopoverController.State, shown: Bool, after seconds: TimeInterval) -> PopoverController.State? {
            PopoverController.settledState(state, isShown: shown, secondsInTransition: seconds)
        }
        XCTAssertEqual(settled(.opening, shown: true, after: 3), .open)
        XCTAssertEqual(settled(.opening, shown: false, after: 3), .closed)
        XCTAssertEqual(settled(.closing, shown: false, after: 3), .closed)
        XCTAssertNil(settled(.opening, shown: true, after: 1), "A normal opening may still finish")
        XCTAssertNil(settled(.open, shown: true, after: 60))
        XCTAssertNil(settled(.closed, shown: false, after: 60))
    }

    func testChildWindowsBelongToPopover() {
        let popover = NSWindow(), child = NSWindow(), other = NSWindow()
        popover.addChildWindow(child, ordered: .above)
        XCTAssertTrue(PopoverController.belongsToPopover(popover, popoverWindow: popover))
        XCTAssertTrue(PopoverController.belongsToPopover(child, popoverWindow: popover))
        XCTAssertFalse(PopoverController.belongsToPopover(other, popoverWindow: popover))
        XCTAssertFalse(PopoverController.belongsToPopover(nil, popoverWindow: popover))
    }
}
