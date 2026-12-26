#if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
import Foundation
import Security

// 仅在独立的模拟器构建验证真实钥匙串。每次检查使用独立的随机条目。
enum SimulatorKeychain {
    // 分两次真实启动测试 MCP 地址与令牌的持久化、替换和遗忘。测试账号独立于用户账号。
    static func verifyDesktop() throws {
        let key = DesktopKey(account:"simulator-persistence-test")
        let check = "test.digest"
        let defaults = UserDefaults.standard
        if CommandLine.arguments.contains("--verify-relaunch") {
            guard let stored = try key.load(), stored.endpoint.url.host == "saved.example.org",
                  digest(Data(stored.token.utf8)) == defaults.string(forKey:check) else {
                throw DockError("MCP record not restored")
            }
            try key.forget()
            guard try key.load() == nil else { throw DockError("MCP record not forgotten") }
            defaults.removeObject(forKey:check)
        } else {
            let original = DesktopClient(endpoint:try Endpoint("https://first.example.org"),token:UUID().uuidString)
            let updated = DesktopClient(endpoint:try Endpoint("https://saved.example.org"),token:UUID().uuidString)
            try key.saveVerified(original)
            guard try key.load()?.token == original.token else { throw DockError("MCP record missing") }
            try key.saveVerified(updated)
            defaults.set(digest(Data(updated.token.utf8)),forKey:check)
        }
        guard try DeviceKey.load() == nil else { throw DockError("pairing and MCP credentials mixed") }
    }

    static func verify() {
        do { try verifyDesktop() }
        catch { preconditionFailure("Desktop keychain checks failed: \(error.localizedDescription)") }
        do { _ = try DeviceKey.load() }
        catch { preconditionFailure("Keychain initial read failed: \(error.localizedDescription)") }

        var lookup = DeviceKey.query
        lookup[kSecAttrAccount as String] = "ci-" + UUID().uuidString
        let blob = Data(UUID().uuidString.utf8)
        var insert = lookup
        insert[kSecValueData as String] = blob
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(insert as CFDictionary, nil)
        precondition(added == errSecSuccess, "Keychain insert failed: \(added)")
        var read = lookup
        read[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &item)
        precondition(status == errSecSuccess && (item as? Data) == blob, "Keychain read failed: \(status)")
        let removed = SecItemDelete(lookup as CFDictionary)
        precondition(removed == errSecSuccess, "Keychain probe cleanup failed: \(removed)")
    }
}
#endif
