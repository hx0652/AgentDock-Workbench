import Foundation

struct PermissionItem: Identifiable {
    let id: String
    let request: String
    struct Choice: Identifiable {
        let id: String
        let title: String
    }
    let choices: [Choice]

    init(_ row: Object, session: String) throws {
        guard let id = row["id"] as? String, row["session_id"] as? String == session,
              row["status"] as? String == "pending", row["kind"] as? String == "permission",
              let call = row["tool_call"] as? Object, let options = row["options"] as? [Object] else {
            throw DockError("无法验证电脑的授权请求")
        }
        self.id = id
        request = String(decoding:try JSONSerialization.data(withJSONObject:call,options:[.prettyPrinted,.sortedKeys]),as:UTF8.self)
        choices = try options.map { option in
            guard let value = option["optionId"] as? String, let label = option["name"] as? String,
                  let kind = option["kind"] as? String else { throw DockError("缺少授权选项") }
            return Choice(id:value,title:"\(label) · \(kind)")
        }
    }
}

// 任务身份固定到选中的电脑、Codex profile、会话和运行编号。仅消费公开回答。
struct CodexChannel {
    let client: DesktopClient
    let node: String
    let profile: String

    private func ask(_ tool: String, _ fields: Object) async throws -> Object {
        var input = fields
        input["profile_id"] = profile
        let result = try await client.call(tool,node:node,args:input)
        guard result["profile_id"] as? String == profile else { throw DockError("返回的 Codex 配置与目标不匹配") }
        return result
    }

    func create(cwd: String) async throws -> (String,String) {
        var args: Object = ["action":"new"]
        if !cwd.isEmpty { args["cwd"] = cwd }
        let result = try await ask("acp_session",args)
        guard let record = result["session"] as? Object, let id = record["id"] as? String, !id.isEmpty,
              let path = record["cwd"] as? String else { throw DockError("缺少电脑端会话信息") }
        return (id,path)
    }

    func submit(session: String, prompt: String) async throws -> String {
        let result = try await ask("acp_prompt",["action":"start","session_id":session,"prompt":[["type":"text","text":prompt]]])
        guard let id = result["run_id"] as? String, !id.isEmpty, result["session_id"] as? String == session else {
            throw DockError("未收到匹配的运行编号。请在电脑端核对，避免重复发送。")
        }
        return id
    }

    func poll(run: String, session: String, cursor: Int) async throws -> EventPage {
        let result = try await ask("acp_prompt",["action":"events","run_id":run,"after_seq":cursor,"limit":40,"wait_ms":1500])
        return try EventPage(result,run:run,session:session,cursor:cursor)
    }

    func cancel(run: String) async throws {
        let result = try await ask("acp_prompt",["action":"cancel","run_id":run])
        guard result["cancel_requested"] as? Bool == true else { throw DockError("取消请求未被确认") }
    }

    func pending(session: String) async throws -> [PermissionItem] {
        let result = try await ask("acp_interaction",["action":"list","session_id":session,"pending_only":true])
        guard let items = result["interactions"] as? [Object] else { throw DockError("无法读取待处理的授权") }
        return try items.map { try PermissionItem($0,session:session) }
    }

    func respond(id: String, choice: String) async throws {
        let result = try await ask("acp_interaction",["action":"respond","interaction_id":id,"response":["option_id":choice]])
        guard result["responded"] as? Bool == true else { throw DockError("设备未确认该授权选项") }
    }
}

struct EventPage {
    let next: Int
    let text: String
    let state: String
    let more: Bool
    let incomplete: Bool
    let message: String?
    init(_ payload: Object, run: String, session: String, cursor: Int) throws {
        guard payload["run_id"] as? String == run, payload["session_id"] as? String == session,
              let state = payload["status"] as? String,
              let next = payload["next_seq"] as? Int, next >= cursor,
              let more = payload["has_more"] as? Bool,
              let rows = payload["events"] as? [Object] else { throw DockError("运行事件缺少字段或会话不匹配") }
        var output = ""
        var gap = payload["truncated"] as? Bool == true
        var previous = cursor
        for row in rows {
            guard let seq = row["seq"] as? Int, seq > previous, seq <= next else {
                throw DockError("运行事件顺序错误")
            }
            if seq != previous + 1 || row["update_truncated"] as? Bool == true { gap = true }
            previous = seq
            if row["type"] as? String == "agent_message_chunk" {
                guard let update = row["update"] as? Object, let part = update["content"] as? Object,
                      part["type"] as? String == "text", let s = part["text"] as? String else {
                    gap = true
                    continue
                }
                output += s
            }
        }
        self.next = next
        self.state = state
        self.more = more
        self.text = output
        self.incomplete = gap
        self.message = payload["message"] as? String
    }
}
