import Foundation

struct DesktopNode: Identifiable {
    let id: String
    let name: String
    let os: String
    let online: Bool
    let capabilities: Set<String>
    let version: String
    let codexProfiles: [String]
    init(_ row: Object) throws {
        guard let id = row["node_id"] as? String, let name = row["name"] as? String,
              let online = row["online"] as? Bool, let caps = row["capabilities"] as? [String] else {
            throw DockError("节点缺少身份、在线状态或工具列表")
        }
        self.id = id
        self.name = name
        self.os = row["os"] as? String ?? "未上报"
        self.online = online
        self.capabilities = Set(caps)
        if let context = row["context"] as? Object, let acp = context["acp"] as? Object,
           acp["enabled"] as? Bool == true, let profiles = acp["profiles"] as? [Object],
           Set(["acp_session","acp_prompt","acp_interaction"]).isSubset(of:Set(caps)) {
            codexProfiles = profiles.compactMap { profile in
                guard profile["kind"] as? String == "codex", let profileID = profile["id"] as? String, !profileID.isEmpty else { return nil }
                return profileID
            }
        } else { codexProfiles = [] }
        self.version = row["version"] as? String ?? "未上报"
    }
}

struct DocumentSnapshot {
    let path: String
    let text: String
    let revision: String

    init(_ result: Object) throws {
        guard let path = result["path"] as? String, let content = result["content"] as? String,
              let revision = result["source_revision"] as? String, !revision.isEmpty,
              result["source_complete"] as? Bool == true, result["truncated"] as? Bool == false,
              result["size_bytes"] as? Int == content.utf8.count, !content.contains("\0") else {
            throw DockError("需要完整、含版本的 UTF-8 文本。请在电脑端检查文件大小或内容截断情况。")
        }
        self.path = path
        self.text = content
        self.revision = revision
    }

    // 单一文件、单个完整区块。拒绝任何可能变成额外补丁操作的路径。
    func normalizedDraft(_ draft: String) throws -> String {
        let originalLF = text.replacingOccurrences(of: "\r\n", with: "\n")
        let nextLF = draft.replacingOccurrences(of: "\r\n", with: "\n")
        guard !originalLF.contains("\r"), !nextLF.contains("\r"),
              originalLF.hasSuffix("\n") == nextLF.hasSuffix("\n") else {
            throw DockError("请保留文件原有的末尾换行，不支持单独的 CR 换行符")
        }
        if text.contains("\r\n") {
            guard !text.replacingOccurrences(of:"\r\n",with:"").contains("\n") else {
                throw DockError("文件存在混合行尾，请在电脑端编辑")
            }
            return nextLF.replacingOccurrences(of: "\n", with: "\r\n")
        }
        return nextLF
    }

    func patch(to draft: String) throws -> String {
        let next = try normalizedDraft(draft)
        guard !path.isEmpty, path == path.trimmingCharacters(in: .whitespacesAndNewlines),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { throw DockError("文件路径不可用于补丁") }
        guard !text.isEmpty, !next.isEmpty, !next.contains("\0"), next.utf8.count <= 32768,
              !text.utf8.elementsEqual(next.utf8) else { throw DockError("需要有修改的非空文本，最多 32 KiB") }
        func lines(_ input: String) throws -> [String] {
            let s = input.replacingOccurrences(of: "\r\n", with: "\n")
            guard !s.contains("\r") else { throw DockError("不支持单独的 CR 换行符") }
            return (s.hasSuffix("\n") ? String(s.dropLast()) : s).components(separatedBy: "\n")
        }
        guard !text.hasPrefix("\u{feff}"), !next.hasPrefix("\u{feff}") else {
            throw DockError("保留原有的末尾换行。带 BOM 的文本请在电脑上编辑。")
        }
        let old = try lines(text)
        let new = try lines(next)
        guard old != new else { throw DockError("不单独修改行尾格式") }
        var result = ["*** Begin Patch","*** Update File: " + path,"@@"]
        result.append(contentsOf: old.map { "-" + $0 })
        result.append(contentsOf: new.map { "+" + $0 })
        result += ["*** End of File", "*** End Patch"]
        return result.joined(separator: "\n")
    }
}

struct DesktopClient {
    let endpoint: Endpoint
    let token: String

    func call(_ name: String, node: String? = nil, args: Object = [:]) async throws -> Object {
        var arguments = args
        if let node { arguments["node_id"] = node }
        let requestID = UUID().uuidString
        let rpc: Object = ["jsonrpc":"2.0","method":"tools/call","id":requestID,
                           "params":["name":name,"arguments":arguments] as Object]
        let response = try await Transport.post(endpoint.url.appendingPathComponent("mcp"),
                                                body: rpc, token: token, status: 200)
        if let error = response["error"] as? Object {
            throw DockError(error["message"] as? String ?? "MCP RPC 请求失败")
        }
        guard response["id"] as? String == requestID, let result = response["result"] as? Object else {
            throw DockError("Nexus 响应编号或格式不匹配")
        }
        let value = result["structuredContent"] as? Object
        if result["isError"] as? Bool == true {
            let errorText = (result["content"] as? [Object])?.first?["text"] as? String
            throw DockError(value?["message"] as? String ?? value?["error"] as? String ?? errorText ?? "节点拒绝请求")
        }
        guard let value else { throw DockError("缺少结构化响应") }
        return value
    }

    func nodes() async throws -> [DesktopNode] {
        let result = try await call("agentdock_context")
        guard let rows = result["nodes"] as? [Object] else { throw DockError("Nexus 未返回设备列表") }
        return try rows.map(DesktopNode.init)
    }

    func read(node: String, path: String) async throws -> DocumentSnapshot {
        try DocumentSnapshot(await call("read_file", node: node, args: ["path":path, "max_bytes":32768]))
    }

    func save(node: String, snapshot: DocumentSnapshot, draft: String) async throws -> DocumentSnapshot {
        let expected = try snapshot.normalizedDraft(draft)
        let patch = try snapshot.patch(to: expected)
        let check = try await read(node: node, path: snapshot.path)
        guard check.revision == snapshot.revision, check.text.utf8.elementsEqual(snapshot.text.utf8),
              check.path == snapshot.path else { throw DockError("电脑文件已变化，请重新读取并核对更改。") }
        try Task.checkCancellation()
        _ = try await call("apply_patch", node: node, args: ["patch":patch])
        let saved = try await read(node: node, path: snapshot.path)
        guard saved.text.utf8.elementsEqual(expected.utf8) else {
            throw DockError("已发送补丁，但回读与编辑内容不一致。请在电脑核对行尾及内容，不要重复提交。")
        }
        return saved
    }
}
