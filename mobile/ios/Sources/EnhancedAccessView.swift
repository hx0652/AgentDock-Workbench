import SwiftUI
import UIKit
import UniformTypeIdentifiers

// WQFiles 沙盒逃逸（worse_query / hotd0g）的选择与诊断页面。
// 是否共享、共享到哪里、是否允许写入都由用户在这里和上一页明确确认。
struct EnhancedAccessView: View {
    @ObservedObject var phone: Phone
    @StateObject private var picker = AccessPresenter()

    @State private var status: ADWQStatus?
    @State private var loadingStatus = false
    @State private var apps: [[String: String]] = []
    @State private var appsError: String?
    @State private var loadingApps = false
    @State private var selected = ""
    @State private var probe: ProbeResult?
    @State private var checking = false
    @State private var carrierMessage = ""
    @State private var carrierWorking = false
    @State private var logText = ""
    @State private var showLog = false
    @State private var copied = false
    @State private var signatureMismatch: String?

    private struct ProbeResult {
        let ok: Bool
        let text: String
    }

    // iOS 27.2.1 上两条路线都只能授权 mobile 下的子目录（Containers / Media / Library），
    // mobile 根目录本身会被 Photos / LocalStorage / worse_query 全部拒绝，所以默认选 Containers。
    // 「组合共享」用 /private/var/mobile 作虚拟根，只挂载这三个真实目录。
    private let scopes: [(title: String, path: String, detail: String)] = [
        ("组合共享（App 数据 + 媒体 + Library）", "/private/var/mobile", "同时访问三个目录：路径前缀 Containers/、Media/、Library/"),
        ("App 数据（容器）", "/private/var/mobile/Containers", "其他 App 的 Documents / Library / tmp、App Group、扩展；默认推荐"),
        ("媒体与相册", "/private/var/mobile/Media", "DCIM、PhotoData、Books、下载"),
        ("Library", "/private/var/mobile/Library", "iOS 27 部分可读；iOS 27.2+ 的 Caches/Preferences 可能被拒绝")
    ]

    // 没有 App Group 时 worse_query 不可用；hotd0g 在 iOS 18+ 必须有承载文件夹。
    private var needsCarrier: Bool {
        guard let status else { return false }
        return !status.worseQueryAvailable && status.carrierState != 2
    }

    var body: some View {
        Form {
            if let status, needsCarrier || signatureMismatch != nil {
                setupSection(status)
            }
            routeSection
            scopeSection
            appsSection
            currentSection
            logSection
        }
        .navigationTitle("WQFiles 增强访问")
        .navigationBarTitleDisplayMode(.inline)
        .background { PickerAnchor(presenter: picker).allowsHitTesting(false) }
        .task {
            if selected.isEmpty { selected = phone.enhancedRoot ?? "/private/var/mobile/Containers" }
            await loadStatus()
            // 已有保存的位置时直接重新检测；否则等用户选位置后点「检测访问」，
            // 避免在没有任何沙盒授权时就去读 LaunchServices 数据库。
            if phone.enhancedRoot != nil && !selected.isEmpty {
                runProbe()
            }
        }
    }

    // MARK: - 开始前检查

    private func setupSection(_ status: ADWQStatus) -> some View {
        Section {
            if !status.worseQueryAvailable {
                if status.carrierState != 2 {
                    Label("当前签名没有 App Group（全能签 + 通配符证书常见），worse_query 不可用，只能走 hotd0g。hotd0g 需要先设置一次承载文件夹：点下面按钮，在「我的 iPhone」下选 AgentDock 或任意真实文件夹，不要选 iCloud 云盘。", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Color.orange)
                    Button {
                        chooseCarrier()
                    } label: {
                        Label(carrierWorking ? "正在保存…" : "选择 hotd0g 承载文件夹（必须）", systemImage: "folder.badge.plus")
                    }
                    .disabled(phone.active || carrierWorking)
                } else {
                    Label("签名未带 App Group，worse_query 不可用；hotd0g 承载文件夹已就绪。", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(Color.secondary)
                }
                if !carrierMessage.isEmpty {
                    Text(carrierMessage).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if let signatureMismatch {
                let suggested = signatureMismatch.split(separator: ".", maxSplits: 1).last.map(String.init) ?? ""
                Label("签名里的 application-identifier 是「\(signatureMismatch)」，与安装的 Bundle ID 不一致，hotd0g 连接 Siri 快捷指令服务时会被系统切断（XPC 4097）。用全能签 / 轻松签时，把签名界面的 Bundle Identifier 填成「\(suggested)」（证书的 App ID）再签；用 AltStore / SideStore / Impactor 则重新签名即可。", systemImage: "xmark.octagon.fill")
                    .font(.callout).foregroundStyle(Color.red)
            }
        } header: {
            Text("开始前检查")
        }
    }

    // MARK: - 路线

    private var routeSection: some View {
        Section {
            if let status {
                LabeledContent("worse_query", value: status.worseQueryAvailable ? "可用"
                               : (status.worseQuerySupportedOS ? "不可用（缺少 App Group）" : "此系统不支持"))
                LabeledContent("hotd0g", value: status.hotdogStatus.isEmpty ? (status.hotdogConnected ? "可用" : "未连接") : status.hotdogStatus)
                LabeledContent("当前路线", value: status.routeDescription)
                LabeledContent("签名 App Group", value: (status.appGroup?.isEmpty == false) ? status.appGroup! : "未携带")
                LabeledContent("hotd0g 承载文件夹", value: carrierLabel(status.carrierState))
                if status.carrierState != 2 {
                    Button {
                        chooseCarrier()
                    } label: {
                        Label(carrierWorking ? "正在保存…" : "选择 hotd0g 承载文件夹…", systemImage: "folder")
                    }
                    .disabled(phone.active || carrierWorking)
                }
                if !carrierMessage.isEmpty && !needsCarrier {
                    Text(carrierMessage).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在探测访问路线…")
                }
            }
        } header: {
            Text("沙盒逃逸路线")
        } footer: {
            Text("worse_query 需要 iOS 26+ 且签名带 App Group（自购证书的通配符描述文件装不下 App Group）；hotd0g 适用于 iOS 15+，iOS 18+ 需要一次「我的 iPhone」承载文件夹，在 iOS 27.3+ 自动接管。两条路线都不需要越狱或内核漏洞；Keychain、TCC 隐私数据和实时健康数据不可访问。")
        }
    }

    // MARK: - 位置

    private var scopeSection: some View {
        Section {
            ForEach(scopes.indices, id: \.self) { index in
                Button {
                    selected = scopes[index].path
                    probe = nil
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(scopes[index].title).foregroundStyle(.primary)
                            Text(scopes[index].detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selected == scopes[index].path { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                }
                .disabled(phone.active)
            }
            Button {
                runProbe()
            } label: {
                Label(checking ? "正在检测…" : "检测访问「\(EnhancedRoot.label(selected))」", systemImage: "stethoscope")
            }
            .disabled(phone.active || checking || selected.isEmpty)
            if let probe {
                Label(probe.text, systemImage: probe.ok ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(probe.ok ? Color.green : Color.orange)
                    .textSelection(.enabled)
                if !probe.ok {
                    Text("提示：「组合共享」要求 Containers、Media、Library 三个目录都可用；若某个失败，可改选下面的单项位置分别共享。「App 数据（容器）」失败时可改选具体 App 容器再检测；仍未通过就看下方诊断日志。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Button {
                phone.useEnhanced(root: selected)
            } label: {
                Label("使用此位置", systemImage: "checkmark.seal")
            }
            .disabled(phone.active || phone.authorizing || selected.isEmpty)
            if !phone.accessNotice.isEmpty {
                Text(phone.accessNotice).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if phone.authorizing { ProgressView("正在验证…") }
        } header: {
            Text("共享位置")
        } footer: {
            Text("位置只保存到本机偏好。上线前仍要在上一页选择只读或允许写入，并确认写入授权。共享期间不能更换位置。")
        }
    }

    // MARK: - App 容器

    private var appsSection: some View {
        Section {
            if loadingApps {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在读取 LaunchServices 应用列表…")
                }
            }
            if probe?.ok != true && apps.isEmpty && !loadingApps {
                Text("先在上方选择「App 数据（容器）」并点「检测访问」。沙盒授权生效后，这里会自动读取 LaunchServices 应用列表；也可直接共享整个「App 数据（容器）」。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if probe?.ok == true, let appsError {
                Text(appsError).font(.footnote).foregroundStyle(Color.orange).textSelection(.enabled)
            }
            ForEach(apps.prefix(400), id: \.self) { app in
                Button {
                    selected = app["path"] ?? ""
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(appTitle(app))
                                .foregroundStyle(.primary).lineLimit(1)
                            Text(appSubtitle(app))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if selected == app["path"] { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                }
                .disabled(phone.active)
            }
            Button {
                Task { await loadApps() }
            } label: {
                Label("刷新 App 列表", systemImage: "arrow.clockwise")
            }
            .disabled(phone.active || loadingApps || (probe?.ok != true && apps.isEmpty))
        } header: {
            Text("App 容器")
        } footer: {
            Text("列表来自 LaunchServices 数据库，需要先成功完成一次「检测访问」（沙盒授权已生效）才能读取。若检测已通过仍报「无法读取 LaunchServices 应用数据库」，点刷新重试；也可以不使用列表，直接共享整个「App 数据（容器）」。")
        }
    }

    // MARK: - 当前位置

    private var currentSection: some View {
        Section {
            LabeledContent("当前共享位置", value: phone.locationName)
            if phone.enhancedRoot != nil {
                Button("退出 WQFiles 位置", role: .destructive) { phone.clearEnhanced() }
                    .disabled(phone.active || phone.authorizing)
            }
            if phone.active {
                Text("正在共享中。如需更换位置，请先返回上一页停止共享。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            Text("增强位置不会随连接自动撤销；每次上线仍会确认只读或读写。覆盖前会把原文件备份到 AgentDock 的私有目录，写入后回读核对。")
        }
    }

    // MARK: - 日志与诊断

    private var logSection: some View {
        Section {
            Button {
                logText = WQSandbox.logText()
                showLog = true
            } label: {
                Label("查看 WQFiles 日志", systemImage: "doc.text.magnifyingglass")
            }
            Button {
                copyDiagnostics()
            } label: {
                Label(copied ? "已复制到剪贴板" : "复制诊断信息（发给我排查）", systemImage: "doc.on.doc")
            }
            if showLog {
                ScrollView {
                    Text(logText.isEmpty ? "（暂无日志）" : String(logText.suffix(6000)))
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 240)
            }
        } header: {
            Text("诊断")
        } footer: {
            Text("「复制诊断信息」会包含系统版本、路线状态、签名标识与 WQFiles 日志；如果按上面设置后仍失败，请把复制的内容发给我。")
        }
    }

    // MARK: - 操作

    @MainActor private func loadStatus() async {
        guard !loadingStatus else { return }
        loadingStatus = true
        let result = await Task.detached(priority: .userInitiated) { WQSandbox.status() }.value
        let mismatch = WQSandbox.applicationIdentifierMismatch()
        status = result
        signatureMismatch = mismatch
        loadingStatus = false
    }

    @MainActor private func loadApps() async {
        guard !loadingApps else { return }
        loadingApps = true
        appsError = nil
        let result = await Task.detached(priority: .utility) { WQSandbox.installedAppsResult() }.value
        apps = result.apps.compactMap { raw in
            guard let path = raw["path"] as? String, !path.isEmpty else { return nil }
            return ["name": raw["name"] as? String ?? "",
                    "bundle_id": raw["bundle_id"] as? String ?? "",
                    "kind": raw["kind"] as? String ?? "other",
                    "path": path]
        }
        if let error = result.error { appsError = error }
        else if apps.isEmpty { appsError = "没有从 LaunchServices 读到 App 容器。仍可选择上面的共享位置。" }
        loadingApps = false
    }

    @MainActor private func runProbe() {
        guard let canonical = EnhancedRoot.canonical(selected) else {
            probe = ProbeResult(ok: false, text: "路径不在 /private/var/mobile 下")
            return
        }
        checking = true
        probe = nil
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { WQSandbox.probe(canonical) }.value
            checking = false
            let okText = canonical == EnhancedRoot.composite
                ? "可访问：App 数据、媒体、Library 三个目录均已授权"
                : "可访问，列出 \(result.count) 项"
            probe = result.ok
                ? ProbeResult(ok: true, text: okText)
                : ProbeResult(ok: false, text: result.message)
            if result.ok {
                await loadApps()
            } else {
                // 失败时把日志直接展开，用户截图就能看到真实原因。
                logText = WQSandbox.logText()
                showLog = true
            }
        }
    }

    @MainActor private func chooseCarrier() {
        carrierMessage = ""
        picker.open(.directory) { result in
            Task { @MainActor in await handleCarrier(result) }
        }
    }

    @MainActor private func handleCarrier(_ result: Result<URL?, Error>) async {
        switch result {
        case .success(let url?):
            carrierWorking = true
            let ok = await Task.detached(priority: .userInitiated) { WQSandbox.setCarrier(url) }.value
            carrierWorking = false
            carrierMessage = ok ? "已保存承载文件夹，正在用 hotd0g 重新检测…"
                : "这个位置不能作为承载文件夹，请选择「我的 iPhone」下的真实文件夹（不要选 iCloud 云盘）。"
            await loadStatus()
            if ok && !selected.isEmpty {
                runProbe()
            }
        case .success(nil):
            carrierMessage = "已取消，原承载文件夹不变。"
        case .failure(let error):
            carrierMessage = error.localizedDescription
        }
    }

    @MainActor private func copyDiagnostics() {
        let path = selected
        Task {
            let text = await Task.detached(priority: .userInitiated) { WQSandbox.diagnostics(path) }.value
            UIPasteboard.general.string = text
            copied = true
        }
    }

    private func carrierLabel(_ state: Int) -> String {
        switch state {
        case 2: return "已就绪"
        case 1: return "待检查"
        default: return "未找到"
        }
    }

    private func kindLabel(_ kind: String) -> String {
        switch kind {
        case "app": return "App"
        case "extension": return "扩展"
        case "group": return "App Group"
        default: return "其他"
        }
    }

    // App Group 没有单一所属 App，主标题直接显示 group id；App/扩展显示 App 名称。
    private func appTitle(_ app: [String: String]) -> String {
        if app["kind"] == "group" {
            return app["bundle_id"]?.isEmpty == false ? app["bundle_id"]! : "未知 App Group"
        }
        if app["name"]?.isEmpty == false { return app["name"]! }
        if app["bundle_id"]?.isEmpty == false { return app["bundle_id"]! }
        return "未知"
    }

    private func appSubtitle(_ app: [String: String]) -> String {
        if app["kind"] == "group" { return "App Group 共享目录" }
        return (app["bundle_id"] ?? "") + " · " + kindLabel(app["kind"] ?? "")
    }
}
