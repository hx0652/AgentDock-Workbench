#if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
import Foundation
import Security

// 仅在独立的模拟器构建验证真实钥匙串。每次检查使用独立的随机条目。
enum SimulatorKeychain {
    static func verify() {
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
