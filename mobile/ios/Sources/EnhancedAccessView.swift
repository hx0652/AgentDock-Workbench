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

    private struct ProbeResult {
        let ok: Bool
        let text: String
    }

    private let scopes: [(title: String, path: String, detail: String)] = [
        ("全部 App 数据与媒体", "/private/var/mobile", "mobile 用户目录：Containers、Media、Library"),
        ("App 容器", "/private/var/mobile/Containers", "其他 App 的 Documents / Library / tmp"),
        ("媒体与相册", "/private/var/mobile/Media", "DCIM、PhotoData、Books、下载"),
        ("Library", "/private/var/mobile/Library", "iOS 27 部分可读；iOS 15–18 通常被拒绝")
    ]

    var body: some View {
        Form {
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
            if selected.isEmpty { selected = phone.enhancedRoot ?? "/private/var/mobile" }
            await loadStatus()
            await loadApps()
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
                if !carrierMessage.isEmpty {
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
            Text("worse_query 需要 iOS 26+ 和带 App Group 的签名；hotd0g 适用于 iOS 15+（iOS 18+ 需要一次「我的 iPhone」承载文件夹），在 iOS 27.3+ 自动接管。两条路线都不需要越狱或内核漏洞；Keychain、TCC 隐私数据和实时健康数据不可访问。")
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
            if let appsError {
                Text(appsError).font(.footnote).foregroundStyle(Color.orange).textSelection(.enabled)
            }
            ForEach(apps.prefix(400), id: \.self) { app in
                Button {
                    selected = app["path"] ?? ""
                    probe = nil
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app["name"]?.isEmpty == false ? app["name"]! : (app["bundle_id"]?.isEmpty == false ? app["bundle_id"]! : "未知"))
                                .foregroundStyle(.primary).lineLimit(1)
                            Text((app["bundle_id"] ?? "") + " · " + kindLabel(app["kind"] ?? ""))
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
            .disabled(phone.active || loadingApps)
        } header: {
            Text("App 容器")
        } footer: {
            Text("列表来自 LaunchServices 数据库，只显示能通过当前路线读取的容器。若某个 App 的容器无法列举，可改选「全部 App 数据与媒体」后由电脑按路径访问。")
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

    // MARK: - 日志

    private var logSection: some View {
        Section {
            Button {
                logText = WQSandbox.logText()
                showLog = true
            } label: {
                Label("查看 WQFiles 日志", systemImage: "doc.text.magnifyingglass")
            }
            if showLog {
                ScrollView {
                    Text(logText.isEmpty ? "（暂无日志）" : String(logText.suffix(6000)))
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 220)
            }
        } header: {
            Text("诊断")
        } footer: {
            Text("日志包含访问路线、App Group 与授权失败原因，排查问题时可复制给开发者。")
        }
    }

    // MARK: - 操作

    @MainActor private func loadStatus() async {
        guard !loadingStatus else { return }
        loadingStatus = true
        let result = await Task.detached(priority: .userInitiated) { WQSandbox.status() }.value
        status = result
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

    private func runProbe() {
        guard let canonical = EnhancedRoot.canonical(selected) else {
            probe = ProbeResult(ok: false, text: "路径不在 /private/var/mobile 下")
            return
        }
        checking = true
        probe = nil
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { WQSandbox.probe(canonical) }.value
            checking = false
            probe = result.ok
                ? ProbeResult(ok: true, text: "可访问，列出 \(result.count) 项")
                : ProbeResult(ok: false, text: result.message)
        }
    }

    private func chooseCarrier() {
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
            carrierMessage = ok ? "已保存承载文件夹，hotd0g 会用它读取容器父目录。"
                : "这个位置不能作为承载文件夹，请选择「我的 iPhone」下的真实文件夹。"
            await loadStatus()
        case .success(nil):
            carrierMessage = "已取消，原承载文件夹不变。"
        case .failure(let error):
            carrierMessage = error.localizedDescription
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
}
