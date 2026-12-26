import XCTest
import AppKit
@testable import WorkbenchKit

final class NativeUITests: XCTestCase {
    private var previousLanguage: UILanguagePreference = .system
    override func setUp() {
        super.setUp()
        previousLanguage = L10n.languagePreference()
        L10n.setLanguagePreference(.simplifiedChinese)
    }
    override func tearDown() {
        L10n.setLanguagePreference(previousLanguage)
        super.tearDown()
    }

    @MainActor private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }
    @MainActor private func outputDirectory() throws -> URL {
        let path = ProcessInfo.processInfo.environment["WB06_EVIDENCE_DIR"] ?? NSTemporaryDirectory()
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    @MainActor private func capture(_ window: NSWindow, name: String) throws {
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 5000)
        try png.write(to: outputDirectory().appendingPathComponent(name))
    }
    @MainActor func testNativeWindowReuseThemesAndAccessibleControls() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let controller = WorkbenchWindowController(fixtureMode: true)
        controller.present()
        let original = try XCTUnwrap(controller.window)
        controller.present()
        XCTAssertTrue(controller.window === original)
        XCTAssertEqual(original.title, "AgentDock Workbench")
        let all = descendants(try XCTUnwrap(original.contentView))
        XCTAssertNotNil(all.first { $0.accessibilityIdentifier() == "workbench.search.conversations" })
        XCTAssertNotNil(all.first { $0.accessibilityIdentifier() == "workbench.timeline" })
        let send = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == "workbench.insertion.send" } as? NSButton)
        XCTAssertEqual(send.keyEquivalentModifierMask, [.command])
        let output = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == "workbench.detail.response" } as? NSTextView)
        XCTAssertTrue(output.string.contains("尚未展开"))
        for theme in [WorkbenchTheme.light, .dark] {
            WorkbenchAppearance.shared.setTheme(theme, persist: false)
            original.contentView?.layoutSubtreeIfNeeded()
            try capture(original, name: "xctest-native-\(theme.rawValue).png")
        }
        original.setContentSize(NSSize(width: 1100, height: 730))
        try capture(original, name: "xctest-native-narrow.png")
        let header = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == "workbench.detail.header" })
        let tabs = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == "workbench.detail.tabs" } as? NSTabView)
        let timeline = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == "workbench.timeline" } as? NSTableView)
        XCTAssertGreaterThan(timeline.numberOfRows, 0)
        let row = try XCTUnwrap(timeline.rowView(atRow: 0, makeIfNecessary: true))
        XCTAssertTrue(String(describing: type(of: row)).contains("WorkbenchTimelineRow"))
        XCTAssertEqual(tabs.numberOfTabViewItems, 5)
        let picker = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == "workbench.detail.picker" } as? NSSegmentedControl)
        XCTAssertEqual(picker.segmentCount, tabs.numberOfTabViewItems)
        picker.selectedSegment = 3
        NSApp.sendAction(try XCTUnwrap(picker.action), to: picker.target, from: picker)
        XCTAssertTrue(tabs.selectedTabViewItem === tabs.tabViewItem(at: 3))
        for size in [NSSize(width: 1080, height: 665), NSSize(width: 1390, height: 880)] {
            original.setContentSize(size)
            original.contentView?.layoutSubtreeIfNeeded()
            XCTAssertLessThan(header.bounds.height, 180)
            XCTAssertGreaterThan(tabs.bounds.height, 370)
            for index in 0..<tabs.numberOfTabViewItems {
                tabs.selectTabViewItem(at: index)
                XCTAssertEqual(picker.selectedSegment, index)
                XCTAssertFalse(try XCTUnwrap(picker.label(forSegment: index)).isEmpty)
                original.contentView?.layoutSubtreeIfNeeded()
                let pane = try XCTUnwrap(tabs.selectedTabViewItem?.view)
                XCTAssertGreaterThan(pane.bounds.width, 260)
                XCTAssertGreaterThan(pane.bounds.height, 320)
                if size.width == 1080 { try capture(original, name: "inspector-\(index).png") }
            }
        }
        controller.close()
        XCTAssertFalse(original.isVisible)
        controller.present()
        XCTAssertTrue(controller.window === original)
        controller.close()
    }
    @MainActor func testAuxiliaryWindowSizing() throws {
        _ = NSApplication.shared
        let service = ServiceController()
        let login = MenuLoginAgentController()
        let controllers: [(String, NSWindowController)] = [
            ("system", DesktopPermissionsWindowController()),
            ("files", FileAccessPermissionsWindowController()),
            ("connection", ExternalAgentAccessWindowController()),
            ("setup", SetupWindowController(service: service, menuLoginAgent: login, onChanged: {}, onUpdateRequested: {})),
            ("advanced", AdvancedSettingsWindowController(service: service, menuLoginAgent: login, onChanged: {})),
            ("progress", UpdateProgressWindowController())
        ]
        for (name, controller) in controllers {
            let window = try XCTUnwrap(controller.window)
            controller.showWindow(nil)
            if let files = controller as? FileAccessPermissionsWindowController { files.present() }
            try capture(window, name: "window-\(name).png")
            let content = try XCTUnwrap(window.contentView)
            if name == "system" || name == "files" {
                window.setContentSize(NSSize(width: 610, height: 510))
                content.layoutSubtreeIfNeeded()
                let document = try XCTUnwrap(descendants(content).compactMap { $0 as? TopAlignedStackView }.first)
                if name == "files" {
                    let paths = descendants(document).filter { $0.accessibilityIdentifier() == "workbench.file-access.path" }
                    XCTAssertGreaterThanOrEqual(paths.count, 3)
                    for path in paths { XCTAssertGreaterThan(path.frame.width, 350) }
                }
                for item in document.arrangedSubviews {
                    XCTAssertLessThanOrEqual(item.frame.maxX, document.bounds.width - 24, name)
                }
            }
            controller.close()
        }
    }

    @MainActor func testCompletionPanelsAreBoundedAndDeduplicated() async throws {
        _ = NSApplication.shared
        let initial = NSApp.windows.filter { $0.isVisible && $0.title == L10n.text("Completed") }.count
        let observer = WorkbenchCompletionNotifications { _ in }
        for index in 0..<8 {
            let item = try XCTUnwrap(WorkbenchCompletion(json: .object([
                "id": .string("notification_\(index)"), "task_id": .string("task_\(index)"),
                "title": .string("Completed fixture \(index)")])))
            observer.show(item); observer.show(item)
        }
        let visible = NSApp.windows.filter { $0.isVisible && $0.title == L10n.text("Completed") }
        XCTAssertEqual(visible.count - initial, 3)
        if let window = visible.first { try capture(window, name: "xctest-task-completion.png") }
        observer.stop()
        XCTAssertEqual(NSApp.windows.filter { $0.isVisible && $0.title == L10n.text("Completed") }.count, initial)
    }
    @MainActor func testNativeResourceNavigationAndScreenshots() async throws {
        _ = NSApplication.shared
        RuntimeProtocol.configure { request in
            let path = request.url!.path
            let key = path.hasSuffix("mcp") ? "servers" : path.components(separatedBy: "/").last!
            var json: WorkbenchJSON = .object([key: .array([]), "total": .integer(0)])
            if path.hasSuffix("display") {
                json = .object(["revision": .integer(1), "chatgpt_mcp_ui_enabled": .bool(false),
                    "tool_output": .object(["enabled": .bool(true), "max_chars": .integer(20000)])])
            }
            if path.hasSuffix("effective") {
                json = .object(["effective": .object(["revision": .integer(1), "mode": .string("full"),
                    "custom_permissions_enabled": .bool(false), "settings_source": .string("execution_mode"),
                    "settings": .object(["permission_profile": .object(["filesystem": .string("write"), "network": .string("allow"), "sandbox_boundary": .string("none")]),
                        "approval_policy": .object(["mode": .string("on-request")]), "approval_reviewer": .string("user")])])])
            }
            return (200, "application/json", try json.encodedData(), 0)
        }
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [RuntimeProtocol.self]
        let api = WorkbenchAPIClient(session: URLSession(configuration: config)) {
            try WorkbenchConnection(baseURL: URL(string: "http://127.0.0.1:18765")!, bearerToken: "ui-fixture")
        }
        let manager = WorkbenchManagementWindow(client: api)
        for resource in WorkbenchResource.allCases {
            manager.present(resource)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(manager.window!.isVisible)
            try capture(manager.window!, name: "xctest-manager-\(resource.rawValue).png")
        }
        manager.close()
        let editor = WorkbenchPermissionEditor(client: api)
        editor.present(workspaceID: "wsp_fixture")
        try await Task.sleep(nanoseconds: 100_000_000)
        let check = try XCTUnwrap(descendants(editor.window!.contentView!).first {
            $0.accessibilityIdentifier() == "workbench.permission.custom"
        } as? NSButton)
        XCTAssertEqual(check.state, .off)
        XCTAssertTrue(check.isEnabled)
        try capture(editor.window!, name: "xctest-permission-disabled.png")
        let window = try XCTUnwrap(editor.window)
        let views = descendants(try XCTUnwrap(window.contentView))
        let mode = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "workbench.permission.execution" })
        let summary = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "workbench.permission.summary" } as? NSTextField)
        for size in [NSSize(width: 820, height: 760), NSSize(width: 480, height: 340)] {
            window.setContentSize(size)
            window.contentView?.layoutSubtreeIfNeeded()
            let summaryFrame = summary.convert(summary.bounds, to: nil)
            let modeFrame = mode.convert(mode.bounds, to: nil)
            let toggleFrame = check.convert(check.bounds, to: nil)
            XCTAssertGreaterThan(summaryFrame.height, 10)
            XCTAssertLessThan(summaryFrame.minY - modeFrame.maxY, 65)
            XCTAssertLessThan(modeFrame.minY - toggleFrame.maxY, 55)
            XCTAssertGreaterThan(toggleFrame.height, 8)
        }
        check.performClick(nil)
        XCTAssertEqual(check.state, .on)
        try capture(editor.window!, name: "xctest-permission-enabled.png")
        let scroll = try XCTUnwrap(mode.enclosingScrollView)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).frame.height, scroll.contentSize.height)
        window.setContentSize(NSSize(width: 610, height: 710))
        try capture(window, name: "permission-expanded.png")
        editor.close()
        XCTAssertFalse(RuntimeProtocol.captured().contains { $0.httpMethod == "POST" })
    }
}
