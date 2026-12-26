import Foundation
import Security

// 不复用节点的配对令牌。地址与 MCP 凭据作为同一条钥匙串记录更新。
struct DesktopKey {
    private struct Record: Codable {
        let origin: String
        let token: String
    }
    private let account: String
    init(account: String = "desktop") { self.account = account }

    private var query: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:"AgentDock.Workbench.iOS.MCP",
         kSecAttrAccount as String:account]
    }

    func load() throws -> DesktopClient? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        var raw: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &raw)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = raw as? Data else {
            throw DockError("无法读取电脑访问凭据（\(status)），请解锁设备并检查签名。")
        }
        let value = try JSONDecoder().decode(Record.self,from:bytes)
        guard !value.token.isEmpty else { throw DockError("保存的访问令牌为空，请更新凭据。") }
        return DesktopClient(endpoint:try Endpoint(value.origin),token:value.token)
    }

    // 必须在服务器已接受该令牌、设备列表已通过解析后调用。
    func saveVerified(_ client: DesktopClient) throws {
        guard !client.token.isEmpty else { throw DockError("不能保存空令牌") }
        let record = Record(origin:client.endpoint.url.absoluteString,token:client.token)
        let attrs: [String:Any] = [
            kSecValueData as String:try JSONEncoder().encode(record),
            kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary,attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attrs) { _, value in value } as CFDictionary,nil)
        }
        guard status == errSecSuccess else {
            throw DockError("设备列表已读取，但令牌无法保存到本机钥匙串（\(status)）。")
        }
    }

    func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DockError("移除电脑访问凭据失败（\(status)）")
        }
    }
}
