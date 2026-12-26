import AppKit
import Foundation

@MainActor
final class FileAccessPermissionsWindowController: NSWindowController {
    private let contentStack = TopAlignedStackView()
    private let standardRows = NSStackView()
    private let selectedRows = NSStackView()
    private var standardChecks = FileAccessPermissionChecker.uncheckedStandardLocations()
    private var selectedURLs: [URL] = []

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 570),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.text("AgentDock File Access Check")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 610, height: 500)
        window.center()
        super.init(window: window)
        configureUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present() {
        renderRows()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func configureUI() {
        guard let contentView = window?.contentView else { return }

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(scrollView)

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentStack.edgeInsets = NSEdgeInsets(top: 22, left: 26, bottom: 22, right: 26)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = contentStack

        let title = NSTextField(labelWithString: L10n.text("File access"))
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        let intro = PermissionUI.detailLabel(
            L10n.text("Check whether AgentDock can access Desktop, Documents, Downloads, and other folders you select.")
        )
        contentStack.addArrangedSubview(title)
        contentStack.addArrangedSubview(intro)
        contentStack.addArrangedSubview(PermissionUI.separator())

        standardRows.orientation = .vertical
        standardRows.alignment = .leading
        standardRows.spacing = 8
        contentStack.addArrangedSubview(standardRows)
        let checkStandardButton = NSButton(
            title: L10n.text("Check standard folders"),
            target: self,
            action: #selector(checkStandardDirectories)
        )
        checkStandardButton.bezelStyle = .rounded
        contentStack.addArrangedSubview(checkStandardButton)

        let selectedTitle = NSTextField(labelWithString: L10n.text("Other folders"))
        selectedTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        contentStack.addArrangedSubview(PermissionUI.separator())
        contentStack.addArrangedSubview(selectedTitle)
        selectedRows.orientation = .vertical
        selectedRows.alignment = .leading
        selectedRows.spacing = 8
        contentStack.addArrangedSubview(selectedRows)

        let selectButton = NSButton(title: L10n.text("Choose a folder to check…"), target: self, action: #selector(selectDirectory))
        selectButton.bezelStyle = .rounded
        let filesSettingsButton = NSButton(title: L10n.text("Open Files and Folders settings"), target: self, action: #selector(openFilesSettings))
        filesSettingsButton.bezelStyle = .rounded
        let selectedActions = NSStackView(views: [selectButton, filesSettingsButton])
        selectedActions.orientation = .horizontal
        selectedActions.spacing = 8
        contentStack.addArrangedSubview(selectedActions)

        contentStack.addArrangedSubview(PermissionUI.separator())
        let fullDiskTitle = NSTextField(labelWithString: L10n.text("Full Disk Access"))
        fullDiskTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        let fullDiskDetail = PermissionUI.detailLabel(
            L10n.text("Used to access protected data from other applications.")
        )
        let fullDiskButton = NSButton(title: L10n.text("Open Full Disk Access settings"), target: self, action: #selector(openFullDiskSettings))
        fullDiskButton.bezelStyle = .rounded
        contentStack.addArrangedSubview(fullDiskTitle)
        contentStack.addArrangedSubview(fullDiskDetail)
        contentStack.addArrangedSubview(fullDiskButton)

        for item in contentStack.arrangedSubviews where item is NSStackView || item is NSBox || item is NSTextField {
            item.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -52).isActive = true
        }
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: contentView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            contentStack.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
        ])
    }

    private func renderRows() {
        replaceRows(in: standardRows, with: standardChecks)
        let selectedChecks = selectedURLs.map {
            FileAccessPermissionChecker.check(title: $0.lastPathComponent.isEmpty ? $0.path : $0.lastPathComponent, url: $0)
        }
        replaceRows(in: selectedRows, with: selectedChecks, emptyText: L10n.text("No additional folders selected."))
    }

    private func replaceRows(in stack: NSStackView, with checks: [FileAccessCheck], emptyText: String? = nil) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        if checks.isEmpty, let emptyText {
            stack.addArrangedSubview(PermissionUI.detailLabel(emptyText))
            return
        }
        for check in checks {
            WorkbenchUI.fillWidth(makeFileRow(check), in: stack)
        }
    }

    private func makeFileRow(_ check: FileAccessCheck) -> NSView {
        let title = NSTextField(labelWithString: check.title)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        let path = PermissionUI.detailLabel(check.url.path)
        path.lineBreakMode = .byTruncatingMiddle
        path.maximumNumberOfLines = 1
        path.toolTip = check.url.path
        path.setAccessibilityIdentifier("workbench.file-access.path")
        title.toolTip = check.title
        for label in [title, path] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = NSStackView(views: [title, path])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        for label in [title, path] { label.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true }

        let status = PermissionUI.statusLabel(check.state.title)
        status.widthAnchor.constraint(greaterThanOrEqualToConstant: 88).isActive = true
        switch check.state {
        case .accessible:
            PermissionUI.applyColor(to: status, granted: true)
        case .denied:
            PermissionUI.applyColor(to: status, granted: false)
        case .notChecked:
            PermissionUI.applyColor(to: status, granted: nil, attention: true)
        case .missing, .unavailable:
            PermissionUI.applyColor(to: status, granted: nil)
        }

        // 路径优先使用状态列左侧的全部宽度，避免弹性占位视图将其压缩为几个字符。
        let row = NSView()
        text.translatesAutoresizingMaskIntoConstraints = false
        status.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(text)
        row.addSubview(status)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            text.topAnchor.constraint(equalTo: row.topAnchor),
            text.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            text.trailingAnchor.constraint(equalTo: status.leadingAnchor, constant: -12),
            status.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            status.trailingAnchor.constraint(equalTo: row.trailingAnchor)
        ])
        return row
    }

    @objc private func selectDirectory() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("Choose a folder to check")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !selectedURLs.contains(url) {
            selectedURLs.append(url)
        }
        renderRows()
    }

    @objc private func openFilesSettings() {
        DesktopPermissionChecker.openFilesAndFoldersSettings()
    }

    @objc private func openFullDiskSettings() {
        DesktopPermissionChecker.openFullDiskAccessSettings()
    }

    @objc private func checkStandardDirectories() {
        standardChecks = FileAccessPermissionChecker.standardLocations()
        renderRows()
    }
}
