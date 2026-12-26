import XCTest
import AppKit
import ServiceManagement
@testable import WorkbenchKit

final class WorkbenchWindowLayoutTests: XCTestCase {
    @MainActor func testToolbarHelpCoversEverySymbolInChineseAndEnglish() throws {
        _ = NSApplication.shared
        let previous = L10n.languagePreference()
        defer { L10n.setLanguagePreference(previous) }
        for language in [UILanguagePreference.simplifiedChinese, .english] {
            L10n.setLanguagePreference(language)
            let controller = WorkbenchWindowController(fixtureMode: true)
            defer { controller.close() }
            let window = try XCTUnwrap(controller.window)
            let toolbar = try XCTUnwrap(window.toolbar)
            let items = toolbar.items.filter { $0.itemIdentifier != .flexibleSpace }
            let expected = [
                L10n.text("Refresh from AgentDock Core"),
                L10n.text("Open the management center for tasks, history, and resources"),
                L10n.text("Edit execution mode and approval rules for the current scope"),
                L10n.text("Check macOS system permissions"),
                L10n.text("Switch between system, light and dark themes"),
                L10n.text("Open AgentDock settings")
            ]
            XCTAssertEqual(items.compactMap { $0.toolTip }, expected)
            XCTAssertEqual(items.count, 6)
            for item in items {
                XCTAssertNotNil(item.image)
                XCTAssertNotNil(item.action)
                XCTAssertEqual(item.paletteLabel, item.label)
            }
            func findAdd(_ root: NSView) -> NSButton? {
                if root.accessibilityIdentifier() == "workbench.sidebar.register" { return root as? NSButton }
                return root.subviews.lazy.compactMap(findAdd).first
            }
            let add = try XCTUnwrap(findAdd(try XCTUnwrap(window.contentView)))
            XCTAssertEqual(add.toolTip, L10n.text("Register workspace"))
            XCTAssertEqual(add.accessibilityLabel(), add.toolTip)
        }
    }

    func testManualRestoreRequiresPrivateStateAndPreservesDisabledServices() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = dir.appendingPathComponent("update-services.json")
        let link = dir.appendingPathComponent("linked-state")
        XCTAssertThrowsError(try DesktopUpdateServiceState.loadForManualRestore(from: path))
        try DesktopUpdateServiceState(coreEnabled: true, tunnelEnabled: false).write(to: path)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = try DesktopUpdateServiceState.loadForManualRestore(from: path)
        XCTAssertTrue(state.coreEnabled)
        XCTAssertFalse(state.tunnelEnabled)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
        XCTAssertThrowsError(try DesktopUpdateServiceState.loadForManualRestore(from: link))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path)
        XCTAssertThrowsError(try DesktopUpdateServiceState.loadForManualRestore(from: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        try Data("{}".utf8).write(to: path)
        XCTAssertThrowsError(try DesktopUpdateServiceState.loadForManualRestore(from: path))
    }

    func testOnlyTheInstalledCopyCanOwnTheServiceHandoff() {
        let main = URL(fileURLWithPath: "/Applications/AgentDock.app")
        let copy = URL(fileURLWithPath: "/tmp/archive/AgentDock.app")
        XCTAssertEqual(ServiceController.conflictingInstallation(current: copy, installed: [main]), main)
        XCTAssertNil(ServiceController.conflictingInstallation(current: main, installed: [main]))
        XCTAssertNil(ServiceController.conflictingInstallation(current: copy, installed: []))
        XCTAssertEqual(ServiceController.conflictingInstallation(current: copy, installed: [main, copy]), main)
        XCTAssertTrue(MenuLoginAgentController.isDetached(.notFound))
        XCTAssertTrue(MenuLoginAgentController.isDetached(.notRegistered))
        XCTAssertFalse(MenuLoginAgentController.isDetached(.requiresApproval))
        XCTAssertFalse(MenuLoginAgentController.isDetached(.enabled))
    }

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
