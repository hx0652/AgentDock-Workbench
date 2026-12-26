import Foundation
import ServiceManagement

final class MenuLoginAgentController {
    private let menuAgentPlistName = "com.uvwt.agentdock.menu-login.plist"
    private let legacyHelperIdentifier = "com.uvwt.agentdock.login-helper"
    private let preferenceKey = "menuLoginEnabled"
    private let preferenceInitializedKey = "menuLoginPreferenceInitialized"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private var menuAgent: SMAppService {
        SMAppService.agent(plistName: menuAgentPlistName)
    }

    func configureOnLaunch() throws {
        guard !isRunningFromTransientVolume else { return }
        initializePreferenceIfNeeded()
        if defaults.bool(forKey: preferenceKey) {
            try register()
        } else {
            try unregister()
        }
        migrateLegacyRegistrationsIfSafe()
    }

    // 暂停不改动登录偏好。等待系统完成注销，避免新旧签名共用同一登记。
    func suspendForUpdate() async throws {
        let agent = menuAgent
        switch agent.status {
        case .enabled:
            try await agent.unregister()
            guard Self.isDetached(agent.status) else {
                throw ValidationError(L10n.format("The background service %@ is still loaded. No application files have been replaced.", "com.uvwt.agentdock.menu-login"))
            }
        case .requiresApproval:
            throw ValidationError(L10n.text("The menu bar login item requires approval in System Settings."))
        case .notFound, .notRegistered:
            return
        @unknown default:
            throw ValidationError(L10n.format("Unable to determine background service status for %@.", "com.uvwt.agentdock.menu-login"))
        }
    }

    static func isDetached(_ status: SMAppService.Status) -> Bool {
        status == .notRegistered || status == .notFound
    }

    func restoreAfterUpdate() async throws {
        guard !isRunningFromTransientVolume else { return }
        initializePreferenceIfNeeded()
        guard defaults.bool(forKey: preferenceKey) else {
            try unregister()
            migrateLegacyRegistrationsIfSafe()
            return
        }

        try validateBundledAgent()
        try await suspendForUpdate()
        let agent = menuAgent
        try agent.register()
        if agent.status == .requiresApproval {
            throw ValidationError(L10n.text("The menu bar login item requires approval in System Settings."))
        }
        guard agent.status == .enabled else {
            throw ValidationError(L10n.format("%@ registration completed, but the system did not mark it as runnable.", "com.uvwt.agentdock.menu-login"))
        }
        migrateLegacyRegistrationsIfSafe()
    }

    var isEnabled: Bool {
        menuAgent.status == .enabled || menuAgent.status == .requiresApproval
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try register()
        } else {
            try unregister()
        }
        defaults.set(true, forKey: preferenceInitializedKey)
        defaults.set(enabled, forKey: preferenceKey)
        migrateLegacyRegistrationsIfSafe()
    }

    func register() throws {
        guard !isRunningFromTransientVolume else {
            throw ValidationError(L10n.text("Move AgentDock to the Applications folder before enabling launch at sign-in."))
        }
        try validateBundledAgent()
        switch menuAgent.status {
        case .enabled, .requiresApproval:
            return
        case .notFound, .notRegistered:
            try menuAgent.register()
        @unknown default:
            try menuAgent.register()
        }
    }

    func unregister() throws {
        if menuAgent.status == .enabled || menuAgent.status == .requiresApproval {
            try menuAgent.unregister()
        }
    }

    func unregisterForUninstall() throws {
        var failures: [String] = []
        do {
            try unregister()
        } catch {
            failures.append("AgentDock menu login item: \(error.localizedDescription)")
        }

        let obsoleteMainApp = SMAppService.mainApp
        if obsoleteMainApp.status == .enabled || obsoleteMainApp.status == .requiresApproval {
            do {
                try obsoleteMainApp.unregister()
            } catch {
                failures.append("legacy AgentDock main app: \(error.localizedDescription)")
            }
        }

        let legacyLoginItem = SMAppService.loginItem(identifier: legacyHelperIdentifier)
        if legacyLoginItem.status == .enabled || legacyLoginItem.status == .requiresApproval {
            do {
                try legacyLoginItem.unregister()
            } catch {
                failures.append("legacy AgentDock login item: \(error.localizedDescription)")
            }
        }

        if !failures.isEmpty {
            throw ValidationError(failures.joined(separator: "\n"))
        }
    }

    private func initializePreferenceIfNeeded() {
        guard !defaults.bool(forKey: preferenceInitializedKey) else { return }
        defaults.set(true, forKey: preferenceInitializedKey)
        defaults.set(true, forKey: preferenceKey)
    }

    private func migrateLegacyRegistrationsIfSafe() {
        // 用户希望保留登录启动时，只有新 agent 已真正启用才清理旧注册。
        // 若系统仍要求批准，先保留旧登录项，避免迁移过程中出现自动启动空窗。
        if defaults.bool(forKey: preferenceKey), menuAgent.status != .enabled {
            return
        }

        let obsoleteMainApp = SMAppService.mainApp
        if obsoleteMainApp.status == .enabled || obsoleteMainApp.status == .requiresApproval {
            try? obsoleteMainApp.unregister()
        }

        let legacyLoginItem = SMAppService.loginItem(identifier: legacyHelperIdentifier)
        if legacyLoginItem.status == .enabled || legacyLoginItem.status == .requiresApproval {
            try? legacyLoginItem.unregister()
        }
    }

    private func validateBundledAgent() throws {
        let appBundle = Bundle.main.bundleURL
        let plist = appBundle.appendingPathComponent("Contents/Library/LaunchAgents/\(menuAgentPlistName)")
        let helper = appBundle.appendingPathComponent("Contents/Helpers/AgentDockLoginHelper")
        let fileManager = FileManager.default

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: plist.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw ValidationError(L10n.text("AgentDock app bundle is missing the menu bar login service definition."))
        }
        guard fileManager.fileExists(atPath: helper.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              fileManager.isExecutableFile(atPath: helper.path) else {
            throw ValidationError(L10n.text("AgentDock app bundle is missing an executable menu bar login component."))
        }
    }

    private var isRunningFromTransientVolume: Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        return path == "/Volumes" || path.hasPrefix("/Volumes/")
    }
}
