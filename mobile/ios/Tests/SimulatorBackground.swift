#if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
import Foundation
import BackgroundTasks

@MainActor
enum SimulatorBackground {
    static func verify(_ service: BackgroundSharing) async throws {
        guard #available(iOS 26.0, *) else { throw DockError("iOS 26 simulator required") }
        guard let bundle = Bundle.main.bundleIdentifier,
              Bundle.main.object(forInfoDictionaryKey:"BGTaskSchedulerPermittedIdentifiers") as? [String] == [bundle + ".sharing"],
              Bundle.main.object(forInfoDictionaryKey:"UIBackgroundModes") as? [String] == ["processing"],
              service.status == "idle" else { throw DockError("background registration failed") }

        // 直接请求系统调度，不伪造系统回调或连接成功。模拟器可能只允许验证拒绝分支。
        var probes = 0
        var aborted = false
        service.request(minutes:15, writable:false, probe:{ probes += 1 }, cancelled:{ aborted = true })
        for _ in 0..<100 where service.pending {
            try await Task.sleep(for:.milliseconds(100))
        }
        let result: String
        switch service.status {
        case "granted":
            guard service.running, service.window?.total == 90, service.window?.confirmed == 0,
                  service.notice.contains("已获准"), !aborted else { throw DockError("invalid task grant") }
            result = "granted by simulator, no unverified connections counted"
        case "denied":
            guard let error = service.rejection as? BGTaskScheduler.Error, error.code == .unavailable,
                  !service.running, service.window == nil, probes == 0, !aborted,
                  service.notice.contains("未获后台执行时间") else {
                throw DockError("unexpected scheduler failure: \(service.notice)")
            }
            result = "simulator unavailable, explicit refusal shown, no task running"
        default: throw DockError("scheduler callback missing: \(service.status), \(service.notice)")
        }
        service.stop()
        guard service.status == "idle", service.window == nil, !service.running, !service.pending,
              service.notice.isEmpty else { throw DockError("background state retained after stop") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("scheduler-result")
        try Data((result + "\n").utf8).write(to:file,options:.atomic)
    }
}
#endif
