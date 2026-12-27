import Foundation

// 对 Objective-C 包装层（WQ/AgentDockWQ）的 Swift 适配。
// 只有 iOS App / 模拟器目标会编译本文件；主机上的协议测试不依赖它。
enum WQSandbox {
    struct Probe: Sendable {
        let ok: Bool
        let count: Int
        let message: String
    }

    static func probe(_ path: String) -> Probe {
        let result = AgentDockWQ.probeDirectory(path)
        let count = (result["count"] as? NSNumber)?.intValue ?? 0
        if (result["ok"] as? NSNumber)?.boolValue == true {
            return Probe(ok: true, count: count, message: "")
        }
        return Probe(ok: false, count: 0, message: result["error"] as? String ?? "无法列出目录")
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
}
