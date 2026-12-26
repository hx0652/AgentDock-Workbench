import AppKit
import Darwin
import Foundation
import ServiceManagement

struct HealthPayload: Decodable {
    let ok: Bool
    let version: String

    func matches(expectedVersion: String) -> Bool {
        ok && AppVersion.matchesHealthVersion(version, expectedDisplayVersion: expectedVersion)
    }
}

struct DesktopServiceStatusPayload: Decodable {
    let nexusConnected: Bool

    private enum CodingKeys: String, CodingKey {
        case nexusConnected = "nexus_connected"
    }
}

struct DesktopUpdateRegistrationState {
    let core: String
    let tunnel: String
}

enum NexusConnectionState: Equatable {
    case unconfigured
    case connected
    case disconnected
    case configurationError

    static func resolve(device: NexusDeviceStatus, connected: Bool) -> NexusConnectionState {
        if device.error != nil {
            return .configurationError
        }
        guard device.paired else {
            return .unconfigured
        }
        return connected ? .connected : .disconnected
    }
}

struct DesktopUpdateCheck: Decodable {
    let currentVersion: String?
    let latestVersion: String?
    let updateAvailable: Bool
    let message: String

    private enum CodingKeys: String, CodingKey {
        case currentVersion = "current_version"
        case latestVersion = "latest_version"
        case updateAvailable = "update_available"
        case message
    }

    static func decode(_ output: String) throws -> DesktopUpdateCheck {
        guard let data = output.data(using: .utf8) else {
            throw ValidationError(L10n.text("Unable to read the AgentDock update check result."))
        }
        do {
            return try JSONDecoder().decode(DesktopUpdateCheck.self, from: data)
        } catch {
            throw ValidationError(L10n.text("Unable to parse the AgentDock update check result."))
        }
    }
}

struct ServiceStatus {
    let installed: Bool
    let loaded: Bool
    let healthy: Bool
    let version: String?
    let configuration: ServiceConfiguration?
    let autostartEnabled: Bool
    let requiresApproval: Bool
    let migrationRequired: Bool
    let nexusConnection: NexusConnectionState

    static let missing = ServiceStatus(
        installed: false,
        loaded: false,
        healthy: false,
        version: nil,
        configuration: nil,
        autostartEnabled: false,
        requiresApproval: false,
        migrationRequired: false,
        nexusConnection: .unconfigured
    )
}

final class ServiceController: @unchecked Sendable {
    static let coreLabel = "com.uvwt.agentdock.core"
    static let tunnelLabel = "com.uvwt.agentdock.tunnel"
    static let corePlistName = "com.uvwt.agentdock.core.plist"
    static let tunnelPlistName = "com.uvwt.agentdock.tunnel.plist"

    let paths: AppPaths

    init(paths: AppPaths = AppPaths()) {
        self.paths = paths
    }

    func status() async -> ServiceStatus {
        let fileManager = FileManager.default
        let migrationRequired = LegacyDesktopRuntimeMigration.isPresent(paths: paths)
        let installed = fileManager.isExecutableFile(atPath: paths.binary.path)
            && fileManager.isExecutableFile(atPath: paths.cloudflared.path)
            && fileManager.fileExists(atPath: paths.coreSkillBundle.appendingPathComponent("manifest.json").path)
            && fileManager.fileExists(atPath: paths.environment.path)
        guard installed else { return .missing }

        let configuration = ServiceConfiguration.load(from: paths.environment)
        let nexusDevice = nexusDeviceStatus()
        let registration = coreService.status
        let requiresApproval = registration == .requiresApproval
        let enabled = registration == .enabled
        let registered = enabled || requiresApproval
        let loaded = enabled && isLoaded(label: Self.coreLabel)
        let processRunning = loaded && launchdPID(label: Self.coreLabel) != nil
        let nexusConnected = processRunning && nexusDevice.paired ? await fetchNexusConnected() : false

        guard processRunning, let healthURL = configuration?.healthURL else {
            return ServiceStatus(
                installed: true,
                loaded: loaded,
                healthy: false,
                version: nil,
                configuration: configuration,
                autostartEnabled: registered,
                requiresApproval: requiresApproval,
                migrationRequired: migrationRequired,
                nexusConnection: .resolve(device: nexusDevice, connected: nexusConnected)
            )
        }

        let health = await fetchHealth(url: healthURL)
        return ServiceStatus(
            installed: true,
            loaded: loaded,
            healthy: health?.ok == true,
            version: health?.version,
            configuration: configuration,
            autostartEnabled: registered,
            requiresApproval: requiresApproval,
            migrationRequired: migrationRequired,
            nexusConnection: .resolve(device: nexusDevice, connected: nexusConnected)
        )
    }

    func start() async throws {
        guard let configuration = ServiceConfiguration.load(from: paths.environment) else {
            throw ValidationError(L10n.text("AgentDock configuration was written, but the final local MCP address could not be read."))
        }
        try validateServiceManagementReadiness()
        try validateBundledServiceDefinition(
            plistName: Self.corePlistName,
            displayName: "AgentDock Core"
        )
        if coreService.status == .enabled,
           launchdPID(label: Self.coreLabel) != nil,
           let healthURL = configuration.healthURL,
           let health = await fetchHealth(url: healthURL),
           health.matches(expectedVersion: AppVersion.current) {
            return
        }
        if coreService.status == .requiresApproval {
            try registerCoreIfNeeded()
        }
        if coreService.status == .enabled {
            try unregister(service: coreService, label: Self.coreLabel)
        }
        try await requireServicePortAvailable(configuration: configuration)
        try registerCoreIfNeeded()
        guard await waitForHealth(configuration: configuration) else {
            throw ValidationError(L10n.text("AgentDock background service is enabled, but the health check did not pass."))
        }
    }

    func stop() async throws {
        let configuration = ServiceConfiguration.load(from: paths.environment)
        let wasLoaded = isLoaded(label: Self.coreLabel)
        try unregister(service: coreService, label: Self.coreLabel)
        if wasLoaded, let configuration {
            try await requireServicePortAvailable(configuration: configuration)
        }
    }

    func unregisterManagedBackgroundServicesForUninstall() throws {
        var failures: [String] = []
        do {
            try unregister(service: tunnelService, label: Self.tunnelLabel)
        } catch {
            failures.append("AgentDock Tunnel: \(error.localizedDescription)")
        }
        do {
            let wasLoaded = isLoaded(label: Self.coreLabel)
            try unregister(service: coreService, label: Self.coreLabel)
            if wasLoaded,
               let configuration = ServiceConfiguration.load(from: paths.environment),
               !waitForServicePortAvailableSynchronously(configuration: configuration, timeout: 5) {
                throw ValidationError("AgentDock service port \(configuration.port) is still in use after stopping Core.")
            }
        } catch {
            failures.append("AgentDock Core: \(error.localizedDescription)")
        }
        if !failures.isEmpty {
            throw ValidationError(failures.joined(separator: "\n"))
        }
    }

    func restart() async throws {
        guard let configuration = ServiceConfiguration.load(from: paths.environment) else {
            throw ValidationError(L10n.text("AgentDock configuration was written, but the final local MCP address could not be read."))
        }
        try validateServiceManagementReadiness()
        try validateBundledServiceDefinition(
            plistName: Self.corePlistName,
            displayName: "AgentDock Core"
        )
        try unregister(service: coreService, label: Self.coreLabel)
        try await requireServicePortAvailable(configuration: configuration)
        try registerCoreIfNeeded()
        guard await waitForHealth(configuration: configuration) else {
            throw ValidationError(L10n.text("AgentDock Core was re-registered, but the health check did not pass."))
        }
    }

    func nexusDeviceStatus() -> NexusDeviceStatus {
        NexusDeviceStatus.load(from: paths.nexusDeviceIdentity)
    }

    func pairNexus(endpoint: String, pairingCode: String) async throws {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairingCode = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty, !pairingCode.isEmpty else {
            throw ValidationError(L10n.text("NexusDock address and one-time pairing code cannot be empty."))
        }
        let result = try await runInBackground {
            try runProcess(
                executable: self.paths.binary.path,
                arguments: ["nexus", "pair", "--endpoint", endpoint, "--code", pairingCode]
            )
        }
        guard result.status == 0 else {
            throw ValidationError(commandError(result.output, action: L10n.text("NexusDock pairing")))
        }
        try await restart()
    }

    func setAutostart(enabled: Bool) async throws {
        if enabled {
            try await start()
        } else {
            try await stop()
        }
    }

    func tunnelEnabled() -> Bool {
        let status = tunnelService.status
        return status == .enabled || status == .requiresApproval
    }

    func configuredTunnelMode() throws -> TunnelMode {
        guard FileManager.default.fileExists(atPath: paths.tunnelEnvironment.path) else {
            return .local
        }
        let environment = try ManagedEnvironment.load(from: paths.tunnelEnvironment)
        let rawMode = environment.values["AGENTDOCK_TUNNEL_MODE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return TunnelMode(rawValue: rawMode) ?? .local
    }

    func reconcileTunnelRegistrationFromConfiguration() throws {
        // 旧结构仍存在时必须先走迁移事务，不能在旁边提前注册第二套 Tunnel。
        guard !LegacyDesktopRuntimeMigration.isPresent(paths: paths) else { return }

        // 这里只收敛“是否应注册”的长期配置，不等待 cloudflared 或公网 ready。
        // 更新 handoff 已负责重新绑定目标 App；普通启动也不应因短暂网络状态重建 SMAppService。
        switch try configuredTunnelMode() {
        case .local:
            try setTunnelEnabled(false)
        case .quick, .named:
            try setTunnelEnabled(true)
        }
    }

    func setTunnelEnabled(_ enabled: Bool) throws {
        if enabled {
            try register(
                service: tunnelService,
                plistName: Self.tunnelPlistName,
                displayName: "AgentDock Tunnel"
            )
        } else {
            try unregister(service: tunnelService, label: Self.tunnelLabel)
        }
    }

    func restoreBackgroundServiceRegistrations(coreEnabled: Bool, tunnelEnabled: Bool) throws {
        if coreEnabled {
            try restoreRegistration(service: coreService, label: Self.coreLabel, displayName: "AgentDock Core")
        } else {
            try unregister(service: coreService, label: Self.coreLabel)
        }
        if tunnelEnabled {
            try restoreRegistration(service: tunnelService, label: Self.tunnelLabel, displayName: "AgentDock Tunnel")
        } else {
            try unregister(service: tunnelService, label: Self.tunnelLabel)
        }
    }

    func restoreBackgroundServiceRegistrationsForUpdate(
        coreEnabled: Bool,
        tunnelEnabled: Bool
    ) throws -> DesktopUpdateRegistrationState {
        let coreState = try restoreRegistrationForUpdate(
            service: coreService,
            label: Self.coreLabel,
            displayName: "AgentDock Core",
            expectedEnabled: coreEnabled
        )
        let tunnelState: String
        do {
            tunnelState = try restoreRegistrationForUpdate(
                service: tunnelService,
                label: Self.tunnelLabel,
                displayName: "AgentDock Tunnel",
                expectedEnabled: tunnelEnabled
            )
        } catch {
            // Tunnel availability depends on ServiceManagement policy plus external/network state.
            // Record the handoff state for diagnostics, but do not turn it into an update gate or
            // completion warning; the control panel owns eventual Tunnel/public readiness.
            NSLog("AgentDock Tunnel registration could not be restored during update handoff: %@", error.localizedDescription)
            tunnelState = "unavailable"
        }
        return DesktopUpdateRegistrationState(core: coreState, tunnel: tunnelState)
    }

    // 仅在换包后的恢复路径调用。常规启动、手动启停和单纯网络超时不触发。
    func rebindStaleAgentsAfterUpdate(_ state: DesktopUpdateServiceState) async throws {
        guard state.rebindAttempted != true,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              Bundle.main.bundleIdentifier == "com.uvwt.agentdock" else { return }
        let installed = [URL(fileURLWithPath: "/Applications/AgentDock.app"),
                         paths.home.appendingPathComponent("Applications/AgentDock.app")]
        guard installed.contains(where: { $0.standardizedFileURL.path == paths.appBundle.standardizedFileURL.path }),
              paths.appBundle.resolvingSymlinksInPath().path == paths.appBundle.path else { return }

        var labels: [String] = []
        if state.coreEnabled && coreService.status == .enabled { labels.append(Self.coreLabel) }
        if state.tunnelEnabled && tunnelService.status == .enabled { labels.append(Self.tunnelLabel) }
        guard !labels.isEmpty else { return }

        // 刚登记的作业可能还未启动。仅观察；不因等候超时、进程不存在或 78 单独采取行动。
        let deadline = Date().addingTimeInterval(10)
        var observed: [String: UpdateAgentRecovery.Status] = [:]
        while true {
            let previous = observed
            for label in labels {
                observed[label] = updateAgentStatus(label, version: version)
            }
            if (observed == previous && observed.values.allSatisfy({ $0 != .unknown })) || Date() >= deadline { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        guard observed.values.contains(where: \.isStale) else { return }
        try await validateUpdateOwner()
        let signature = try runProcess(executable: "/usr/bin/codesign",
                                       arguments: ["--verify", "--deep", "--strict", paths.appBundle.path])
        guard signature.status == 0 else {
            throw ValidationError(L10n.format("AgentDock signature verification failed: %@", signature.output))
        }
        try Task.checkCancellation()
        var claimed = false
        for label in labels {
            guard let before = observed[label], case .stale = before else { continue }
            let isCore = label == Self.coreLabel
            let agent = isCore ? coreService : tunnelService
            let current = updateAgentStatus(label, version: version)
            guard UpdateAgentRecovery.eligible(before, current, allowed: agent.status == .enabled) else { continue }
            if isCore {
                guard let config = ServiceConfiguration.load(from: paths.environment),
                      Self.canBindServicePort(host: config.healthHost, port: config.port) else {
                    throw ValidationError(L10n.text("Core cannot safely reclaim its local port. No automatic re-registration was performed."))
                }
            }
            if !claimed {
                guard try state.claimRebind(at: paths.updateServiceState) else { return }
                claimed = true
            }
            do {
                try rebindFailedAgent(agent, label: label, before: before, version: version)
            } catch {
                if isCore { throw error }
                // Tunnel 仍按原有规则独立处理，不以外网或隧道状态决定 Core 是否提交。
                NSLog("AgentDock Tunnel 更新后重绑失败：%@", error.localizedDescription)
            }
        }
    }

    private func updateAgentStatus(_ label: String, version: String) -> UpdateAgentRecovery.Status {
        guard let description = launchdDescription(label: label) else { return .unknown }
        return UpdateAgentRecovery.inspect(description, target: "\(serviceDomain)/\(label)", version: version)
    }

    private func rebindFailedAgent(_ agent: SMAppService, label: String,
                                   before: UpdateAgentRecovery.Status, version: String) throws {
        let isCore = label == Self.coreLabel
        try Task.checkCancellation()
        guard UpdateAgentRecovery.eligible(before, updateAgentStatus(label, version: version),
                                           allowed: agent.status == .enabled) else { return }
        NSLog("AgentDock %@ 启动失败且签名约束已失效，执行本次更新唯一一次重绑", label)
        try restoreRegistration(service: agent, label: label, displayName: isCore ? "AgentDock Core" : "AgentDock Tunnel")
        let end = Date().addingTimeInterval(6)
        repeat {
            if UpdateAgentRecovery.restored(before, updateAgentStatus(label, version: version)) {
                NSLog("AgentDock %@ 已使用新的后台登记启动，仍需通过原有健康检查", label)
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < end
        throw ValidationError(L10n.format("The background service %@ did not start with a new registration. No further automatic rebind will be attempted.", label))
    }

    func recoverBackgroundServicesAfterUpdate(coreEnabled: Bool, tunnelEnabled: Bool) async -> [String] {
        // Legacy 更新没有 Arbiter 的 Core health/version gate，因此这里只对 Core 做一次有界等待。
        // Tunnel/public readiness 是外部 soft dependency，只由面板和日志展示，不阻塞更新收尾。
        var warnings: [String] = []
        _ = tunnelEnabled
        if coreEnabled,
           coreService.status == .enabled,
           let configuration = ServiceConfiguration.load(from: paths.environment),
           !(await waitForHealth(configuration: configuration, timeout: 10)) {
            warnings.append(L10n.text("AgentDock background service is enabled, but the health check did not pass."))
        }
        return warnings
    }

    func reregisterBackgroundServices(coreEnabled: Bool, tunnelEnabled: Bool) async throws -> [String] {
        try restoreBackgroundServiceRegistrations(coreEnabled: coreEnabled, tunnelEnabled: tunnelEnabled)
        return await recoverBackgroundServicesAfterUpdate(coreEnabled: coreEnabled, tunnelEnabled: tunnelEnabled)
    }

    func openBackgroundItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func isLoaded() -> Bool {
        isLoaded(label: Self.coreLabel)
    }

    func waitForHealth(
        configuration: ServiceConfiguration,
        expectedVersion: String = AppVersion.current,
        timeout: TimeInterval = 30
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: self.waitForHealthSynchronously(
                    configuration: configuration,
                    expectedVersion: expectedVersion,
                    timeout: timeout
                ))
            }
        }
    }

    func checkForUpdates() async throws -> DesktopUpdateCheck {
        try await runInBackground {
            let result = try runProcess(
                executable: self.paths.binary.path,
                arguments: ["update", "--check"],
                environment: ["AGENTDOCK_DESKTOP_APP_PATH": self.paths.appBundle.path]
            )
            guard result.status == 0 else {
                throw ValidationError(self.commandError(result.output, action: L10n.text("Check for updates")))
            }
            return try DesktopUpdateCheck.decode(result.output)
        }
    }

    func applyUpdate(onProgress: @escaping (UpdateProgressEvent) -> Void) async throws -> String {
        // 用户确认之后才检查后台服务写入能力并进入停服/替换阶段。
        // 纯版本检查不应该产生任何服务状态或更新事务副作用。
        try validateServiceManagementReadiness()

        let currentStatus = await status()
        if currentStatus.autostartEnabled && currentStatus.configuration?.healthURL == nil {
            throw ValidationError(L10n.text("The saved service address is invalid. Check the local service configuration before updating."))
        }
        let serviceState = DesktopUpdateServiceState(
            coreEnabled: currentStatus.autostartEnabled,
            tunnelEnabled: tunnelEnabled()
        )
        try serviceState.write(to: paths.updateServiceState)

        let output: String
        do {
            try setTunnelEnabled(false)
            try await stop()
            // 不允许在旧 launchd 作业尚未退出时换包，否则 ad hoc 签名会与旧注册不匹配。
            for label in [Self.coreLabel, Self.tunnelLabel] where isLoaded(label: label) {
                throw ValidationError(L10n.format("The background service %@ is still loaded. No application files have been replaced.", label))
            }
            output = try await runInBackground {
                let result = try runUpdateProcess(
                    executable: self.paths.binary.path,
                    arguments: ["update", "--progress-json"],
                    environment: ["AGENTDOCK_DESKTOP_APP_PATH": self.paths.appBundle.path],
                    outputURL: self.paths.updateLog,
                    onProgress: onProgress
                )
                guard result.status == 0 else {
                    throw ValidationError(self.commandError(result.output, action: L10n.text("Update")))
                }
                return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } catch {
            let updateError = error
            do {
                let recoveryWarnings = try await reregisterBackgroundServices(
                    coreEnabled: serviceState.coreEnabled,
                    tunnelEnabled: serviceState.tunnelEnabled
                )
                if !recoveryWarnings.isEmpty {
                    NSLog("AgentDock 更新失败后后台服务仍在启动：%@", recoveryWarnings.joined(separator: "；"))
                }
                DesktopUpdateServiceState.remove(at: paths.updateServiceState)
            } catch {
                throw ValidationError(L10n.format(
                    "The update was not applied, and restoring background services also failed: %@; %@",
                    updateError.localizedDescription,
                    error.localizedDescription
                ))
            }
            throw updateError
        }

        // 真正的 App 替换会终止旧 GUI，并由新版 App 根据 update-result.json 恢复服务。
        // 能执行到这里说明更新进程正常返回但没有完成 GUI handoff，因此旧 GUI 必须自己收尾。
        do {
            let recoveryWarnings = try await reregisterBackgroundServices(
                coreEnabled: serviceState.coreEnabled,
                tunnelEnabled: serviceState.tunnelEnabled
            )
            if !recoveryWarnings.isEmpty {
                NSLog("AgentDock 更新返回后后台服务仍在启动：%@", recoveryWarnings.joined(separator: "；"))
            }
            DesktopUpdateServiceState.remove(at: paths.updateServiceState)
        } catch {
            throw ValidationError(L10n.format(
                "The update process returned, but restoring background services failed: %@",
                error.localizedDescription
            ))
        }
        return output
    }

    func openLogs() {
        try? FileManager.default.createDirectory(at: paths.logs, withIntermediateDirectories: true)
        NSWorkspace.shared.open(paths.logs)
    }

    func openConfiguration() {
        try? FileManager.default.createDirectory(at: paths.appSupport, withIntermediateDirectories: true)
        NSWorkspace.shared.open(paths.appSupport)
    }

    private var coreService: SMAppService {
        SMAppService.agent(plistName: Self.corePlistName)
    }

    private var tunnelService: SMAppService {
        SMAppService.agent(plistName: Self.tunnelPlistName)
    }

    private func registerCoreIfNeeded() throws {
        try register(
            service: coreService,
            plistName: Self.corePlistName,
            displayName: "AgentDock Core"
        )
    }

    private func register(service: SMAppService, plistName: String, displayName: String) throws {
        try validateServiceManagementReadiness()
        try validateBundledServiceDefinition(plistName: plistName, displayName: displayName)
        switch service.status {
        case .enabled:
            return
        case .requiresApproval:
            throw ValidationError(L10n.format(
                "%@ is registered, but you need to allow it to run in the background in System Settings → General → Login Items & Extensions.",
                displayName
            ))
        case .notRegistered, .notFound:
            // SMAppService 在服务首次 register 前可能返回 .notFound，即使 Bundle 内 plist
            // 已经存在。定义是否完整由上面的 Bundle 文件校验负责，不用 status 猜测。
            try service.register()
        @unknown default:
            throw ValidationError(L10n.format("Unable to determine background service status for %@.", displayName))
        }
        if service.status == .requiresApproval {
            throw ValidationError(L10n.format(
                "%@ requires permission to run in the background in System Settings → General → Login Items & Extensions.",
                displayName
            ))
        }
        guard service.status == .enabled else {
            throw ValidationError(L10n.format(
                "%@ registration completed, but the system did not mark it as runnable.",
                displayName
            ))
        }
    }

    private func unregister(service: SMAppService, label: String) throws {
        switch service.status {
        case .notRegistered, .notFound:
            return
        case .enabled, .requiresApproval:
            try service.unregister()
            guard waitUntilUnregistered(service: service, label: label, timeout: 5) else {
                throw ValidationError(L10n.format(
                    "Background service %@ did not converge to the unregistered state.",
                    label
                ))
            }
        @unknown default:
            return
        }
    }

    private func restoreRegistration(service: SMAppService, label: String, displayName: String) throws {
        try validateServiceManagementReadiness()
        let plistName = label == Self.coreLabel ? Self.corePlistName : Self.tunnelPlistName
        try validateBundledServiceDefinition(plistName: plistName, displayName: displayName)
        try unregister(service: service, label: label)
        if label == Self.coreLabel,
           let configuration = ServiceConfiguration.load(from: paths.environment),
           !waitForServicePortAvailableSynchronously(configuration: configuration, timeout: 5) {
            throw ValidationError("AgentDock service port \(configuration.port) is still in use after stopping Core.")
        }
        try register(service: service, plistName: plistName, displayName: displayName)
    }

    private func restoreRegistrationForUpdate(
        service: SMAppService,
        label: String,
        displayName: String,
        expectedEnabled: Bool
    ) throws -> String {
        guard expectedEnabled else {
            try unregister(service: service, label: label)
            return "disabled"
        }
        do {
            try restoreRegistration(service: service, label: label, displayName: displayName)
        } catch {
            // requiresApproval reflects user/system policy. It is a commit warning, not evidence
            // that the newly installed App Bundle is invalid.
            guard service.status == .requiresApproval else { throw error }
        }
        switch service.status {
        case .enabled:
            return "enabled"
        case .requiresApproval:
            return "requires_approval"
        case .notRegistered, .notFound:
            throw ValidationError(L10n.format(
                "%@ background registration did not become available after the update.",
                displayName
            ))
        @unknown default:
            throw ValidationError(L10n.format(
                "%@ background registration returned an unknown state after the update.",
                displayName
            ))
        }
    }

    private var serviceDomain: String { "gui/\(getuid())" }

    // 只在已存在正式应用时识别冲突，仍允许用户单独安装到自选位置。
    static func conflictingInstallation(current: URL, installed: [URL]) -> URL? {
        let running = current.resolvingSymlinksInPath().standardizedFileURL.path
        guard let preferred = installed.first else { return nil }
        return running == preferred.resolvingSymlinksInPath().standardizedFileURL.path ? nil : preferred
    }

    func validateAppIdentity() throws {
        let locations = [URL(fileURLWithPath: "/Applications/AgentDock.app"),
                         paths.home.appendingPathComponent("Applications/AgentDock.app")]
        let installed = locations.filter {
            Bundle(url: $0)?.bundleIdentifier == "com.uvwt.agentdock" &&
            FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("Contents/MacOS/AgentDock").path)
        }
        if let primary = Self.conflictingInstallation(current: paths.appBundle, installed: installed) {
            throw ValidationError(L10n.format("This copy of AgentDock cannot manage background services. Open the installed app at %@.", primary.path))
        }
    }

    @MainActor func validateUpdateOwner() throws {
        try validateAppIdentity()
        try validateServiceManagementReadiness()
        let current = paths.appBundle.resolvingSymlinksInPath().standardizedFileURL.path
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.uvwt.agentdock")
        for other in running where other.processIdentifier != getpid() && !other.isTerminated {
            let location = other.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path ?? current
            throw ValidationError(L10n.format("Another copy of AgentDock is running at %@. Quit that copy before updating.", location))
        }
    }

    func validatePersistentAppLocation() throws {
        let path = paths.appBundle.resolvingSymlinksInPath().path
        if path == "/Volumes" || path.hasPrefix("/Volumes/") {
            throw ValidationError(L10n.text("Move AgentDock to the Applications folder before enabling the background service."))
        }
    }

    func validateServiceManagementReadiness() throws {
        try validatePersistentAppLocation()
        if LegacyDesktopRuntimeMigration.isPresent(paths: paths) {
            throw ValidationError(L10n.text("A legacy AgentDock background layout was detected. Apply the current settings in the main panel to complete migration first."))
        }
    }

    func validateBundledServiceDefinition(plistName: String, displayName: String) throws {
        let plist = paths.appBundle
            .appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent(plistName)
        guard let values = try? plist.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true else {
            throw ValidationError(L10n.format(
                "AgentDock.app is missing the background service definition for %@. Reinstall the application.",
                displayName
            ))
        }
    }

    private func launchdDescription(label: String) -> String? {
        guard let result = try? runProcess(
            executable: "/bin/launchctl",
            arguments: ["print", "\(serviceDomain)/\(label)"]
        ), result.status == 0 else {
            return nil
        }
        return result.output
    }

    private func isLoaded(label: String) -> Bool {
        launchdDescription(label: label) != nil
    }

    private func launchdPID(label: String) -> Int32? {
        guard let description = launchdDescription(label: label) else { return nil }
        return Self.launchdPID(from: description)
    }

    static func launchdPID(from description: String) -> Int32? {
        for rawLine in description.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("pid = "),
                  let pid = Int32(line.dropFirst("pid = ".count)),
                  pid > 1 else { continue }
            return pid
        }
        return nil
    }

    private func waitUntilUnregistered(service: SMAppService, label: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isLoaded(label: label), Self.isUnregistered(service.status) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return !isLoaded(label: label) && Self.isUnregistered(service.status)
    }

    static func isUnregistered(_ status: SMAppService.Status) -> Bool {
        status == .notRegistered || status == .notFound
    }

    static func canBindServicePort(host: String, port: Int) -> Bool {
        guard ServicePortValidation.allowedRange.contains(port) else { return false }
        var hints = addrinfo(
            ai_flags: AI_NUMERICSERV,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &results) == 0, let results else { return false }
        defer { freeaddrinfo(results) }

        var current: UnsafeMutablePointer<addrinfo>? = results
        var resolved = false
        while let candidate = current?.pointee {
            resolved = true
            let descriptor = Darwin.socket(candidate.ai_family, candidate.ai_socktype, candidate.ai_protocol)
            guard descriptor >= 0 else { return false }
            // 与 Go net.Listen 在 macOS 上的 TCP 选项保持一致。主动关闭的旧连接
            // 可能还在 TIME_WAIT，不代表有服务在监听。不要启用 SO_REUSEPORT。
            var reuse: Int32 = 1
            guard Darwin.setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse,
                                    socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                let code = errno
                Darwin.close(descriptor)
                NSLog("AgentDock TCP 端口检查 setsockopt(SO_REUSEADDR) 失败，errno=%d", code)
                return false
            }
            let bound = Darwin.bind(descriptor, candidate.ai_addr, candidate.ai_addrlen) == 0
            Darwin.close(descriptor)
            guard bound else { return false }
            current = candidate.ai_next
        }
        return resolved
    }

    private func waitForServicePortAvailableSynchronously(
        configuration: ServiceConfiguration,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Self.canBindServicePort(host: configuration.healthHost, port: configuration.port) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return Self.canBindServicePort(host: configuration.healthHost, port: configuration.port)
    }

    private func requireServicePortAvailable(configuration: ServiceConfiguration) async throws {
        let available = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: self.waitForServicePortAvailableSynchronously(
                    configuration: configuration,
                    timeout: 5
                ))
            }
        }
        guard available else {
            throw ValidationError("AgentDock service port \(configuration.port) is still in use after stopping Core.")
        }
    }

    private func waitForHealthSynchronously(
        configuration: ServiceConfiguration,
        expectedVersion: String,
        timeout: TimeInterval
    ) -> Bool {
        guard let url = configuration.healthURL else { return false }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let semaphore = DispatchSemaphore(value: 0)
            var ready = false
            var request = URLRequest(url: url)
            request.timeoutInterval = 1.5
            URLSession.shared.dataTask(with: request) { data, response, _ in
                defer { semaphore.signal() }
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let data,
                      let payload = try? JSONDecoder().decode(HealthPayload.self, from: data) else { return }
                ready = payload.matches(expectedVersion: expectedVersion)
            }.resume()
            _ = semaphore.wait(timeout: .now() + 2)
            if launchdPID(label: Self.coreLabel) != nil, ready { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    private func fetchNexusConnected() async -> Bool {
        do {
            let result = try await runInBackground {
                try runProcess(
                    executable: self.paths.binary.path,
                    arguments: ["service", "status", "--runtime-root", self.paths.appSupport.path]
                )
            }
            guard result.status == 0,
                  let data = result.output.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(DesktopServiceStatusPayload.self, from: data) else {
                return false
            }
            return payload.nexusConnected
        } catch {
            return false
        }
    }

    private func fetchHealth(url: URL) async -> HealthPayload? {
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 2.5
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(HealthPayload.self, from: data)
        } catch {
            return nil
        }
    }

    private func commandError(_ output: String, action: String) -> String {
        let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? L10n.format("AgentDock %@ failed.", action) : message
    }

    func runInBackground<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do { continuation.resume(returning: try operation()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
}
