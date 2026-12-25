import XCTest
import AppKit
@testable import WorkbenchKit

final class WorkbenchTimelineSelectionTests: XCTestCase {
    @MainActor func testOpaqueTimelineCardsKeepNormalTextAcrossSelectionAndAppearanceChanges() throws {
        _ = NSApplication.shared
        let controller = WorkbenchWindowController(fixtureMode: true)
        controller.present()
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }
            .first { $0.accessibilityIdentifier() == "workbench.timeline" })
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.makeFirstResponder(table)
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            content.layoutSubtreeIfNeeded()
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
            let labels = descendants(cell).compactMap { $0 as? NSTextField }
            XCTAssertEqual(labels.count, 3)
            for style in [NSView.BackgroundStyle.emphasized, .normal, .normal, .emphasized] {
                cell.backgroundStyle = style
                XCTAssertEqual(cell.backgroundStyle, .normal)
                for label in labels {
                    XCTAssertFalse(label.stringValue.isEmpty)
                    XCTAssertEqual(label.cell?.backgroundStyle, .normal)
                }
            }
            table.deselectAll(nil)
        }
    }

    @MainActor private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }
}
