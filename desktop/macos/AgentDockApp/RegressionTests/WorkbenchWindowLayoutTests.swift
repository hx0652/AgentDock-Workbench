import XCTest
import AppKit
@testable import WorkbenchKit

final class WorkbenchWindowLayoutTests: XCTestCase {
    @MainActor func testContentStaysBelowTitlebarAndToolbarAcrossWindowSizes() throws {
        _ = NSApplication.shared
        let controller = WorkbenchWindowController(fixtureMode: true)
        let window = try XCTUnwrap(controller.window)
        defer { controller.close() }
        let toolbar = try XCTUnwrap(window.toolbar)
        let identifiers = Set(toolbar.items.map { $0.itemIdentifier.rawValue })
        for identifier in ["workbench.refresh", "workbench.manager", "workbench.policy",
                           "workbench.permissions", "workbench.theme", "workbench.settings"] {
            XCTAssertTrue(identifiers.contains(identifier), "Missing toolbar action: \(identifier)")
        }
        let split = try XCTUnwrap(window.contentViewController as? NSSplitViewController)
        for size in [NSSize(width: 1320, height: 820), NSSize(width: 1100, height: 730)] {
            window.setContentSize(size)
            window.contentView?.layoutSubtreeIfNeeded()
            let unobscured = window.contentLayoutRect
            for item in split.splitViewItems where !item.isCollapsed {
                let pane = item.viewController.view
                let frame = pane.convert(pane.bounds, to: nil)
                XCTAssertLessThanOrEqual(frame.maxY, unobscured.maxY + 1,
                                         "Pane content overlaps the titlebar or toolbar")
                XCTAssertGreaterThan(frame.height, 0)
            }
        }
    }
}
