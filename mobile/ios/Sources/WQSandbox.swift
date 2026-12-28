import Foundation
import UIKit

// 对 Objective-C 包装层（WQ/AgentDockWQ）的 Swift 适配。
// 只有 iOS App / 模拟器目标会编译本文件；主机上的协议测试不依赖它。
enum WQSandbox {
    struct Probe: Sendable {
        let ok: Bool
        let count: Int
        let message: String
    }

    static func probe(_ path: String) -> Probe {
        if path == EnhancedRoot.composite { return probeComposite() }
        let result = AgentDockWQ.probeDirectory(path)
        let count = (result["count"] as? NSNumber)?.intValue ?? 0
        if (result["ok"] as? NSNumber)?.boolValue == true {
            return Probe(ok: true, count: count, message: "")
        }
        var message = result["error"] as? String ?? "无法列出目录"
        let route = result["route"] as? String ?? ""
        let carrier = (result["carrier"] as? NSNumber)?.intValue ?? 0
        let hotdog = result["hotdog_status"] as? String ?? ""
        let appGroup = result["app_group"] as? String ?? ""
        if route == "hotd0g" {
            if appGroup.isEmpty && carrier != 2 {
                message += "。当前签名未携带 App Group（全能签 + 通配符证书常见），worse_query 不可用；hotd0g 需要先设置一次承载文件夹：点顶部「选择 hotd0g 承载文件夹…」，选「我的 iPhone」下的真实文件夹后再检测。"
            } else if !hotdog.isEmpty && !hotdog.hasPrefix("active") {
                message += "。hotd0g：\(hotdog)"
            }
        }
        return Probe(ok: false, count: 0, message: message)
    }

    // 组合共享：逐一检测三个挂载目录，全部可用才通过。
    private static func probeComposite() -> Probe {
        var failed: [String] = []
        for name in EnhancedRoot.compositeChildren {
            let child = EnhancedRoot.composite + "/" + name
            let result = AgentDockWQ.probeDirectory(child)
            if (result["ok"] as? NSNumber)?.boolValue != true {
                let error = result["error"] as? String ?? "无法访问"
                failed.append("\(name)（\(error)）")
            }
        }
        if failed.isEmpty { return Probe(ok: true, count: EnhancedRoot.compositeChildren.count, message: "") }
        return Probe(ok: false, count: 0,
                     message: "组合共享需要 Containers、Media、Library 三个目录都可用，但 " +
                              failed.joined(separator: "；") + "。可改选下面的单项位置分别共享。")
    }

    static func grant(_ path: String) -> Bool {
        AgentDockWQ.grantPath(path)
    }

    static func routeDescription() -> String {
        AgentDockWQ.routeDescription()
    }

    static func installedAppsResult() -> (apps: [[String: Any]], error: String?) {
        let result = AgentDockWQ.installedContainers()
        return (result["apps"] as? [[String: Any]] ?? [], result["error"] as? String)
    }

    static func installedApps() -> [[String: Any]] {
        installedAppsResult().apps
    }

    static func setCarrier(_ url: URL) -> Bool {
        AgentDockWQ.setCarrierURL(url)
    }

    static func status() -> ADWQStatus {
        AgentDockWQ.status()
    }

    static func resetHotdog() {
        AgentDockWQ.resetHotdog()
    }

    static func logText() -> String {
        AgentDockWQ.logText()
    }

    static func signatureInfo() -> [String: Any] {
        AgentDockWQ.signatureInfo()
    }

    // application-identifier 的 bundle 部分必须等于实际安装的 Bundle ID，
    // 否则 Siri Shortcuts XPC 会切断 hotd0g 的连接（4097）。返回异常值，正常为 nil。
    static func applicationIdentifierMismatch() -> String? {
        let info = signatureInfo()
        guard let appID = info["application_identifier"] as? String, !appID.isEmpty,
              let bundle = info["bundle_identifier"] as? String, !bundle.isEmpty else { return nil }
        return appID.hasSuffix("." + bundle) ? nil : appID
    }

    static func diagnostics(_ selected: String) -> String {
        var lines: [String] = []
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let device = UIDevice.current
        lines.append("AgentDock \(version) (\(build))")
        lines.append("\(device.model) · \(device.systemName) \(device.systemVersion)")
        let current = status()
        let worse = current.worseQuerySupportedOS
            ? (current.worseQueryAvailable ? "available" : "unavailable-no-app-group")
            : "unsupported-os"
        lines.append("route=\(current.routeDescription) worse_query=\(worse) hotd0g=\(current.hotdogConnected ? "connected" : "not-connected") carrier=\(current.carrierState)")
        lines.append("hotd0g_status=\(current.hotdogStatus)")
        lines.append("app_group=\(current.appGroup ?? "(none)")")
        let sig = signatureInfo()
        let bundle = sig["bundle_identifier"] as? String ?? ""
        let appID = sig["application_identifier"] as? String ?? "(missing)"
        let taskAllow = sig["get_task_allow"] as? NSNumber
        let siri = sig["has_siri"] as? NSNumber
        lines.append("bundle=\(bundle) application_identifier=\(appID) get_task_allow=\(taskAllow?.boolValue == true) siri=\(siri?.boolValue == true)")
        lines.append("selected=\(selected)")
        let log = AgentDockWQ.logText()
        lines.append("--- WQ log ---")
        lines.append(String(log.suffix(8000)))
        return lines.joined(separator: "\n")
    }
}
