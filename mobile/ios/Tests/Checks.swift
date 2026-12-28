import Foundation

@main
enum Checks {
    static func rejects(_ operation: () throws -> Void) throws {
        do { try operation() } catch is DockError { return }
        throw DockError("未拒绝无效输入")
    }
    static func main() throws {
        let pairingCode = "pair_" + String(repeating: "Z9-_", count: 8)
        precondition(Transport.validPairingCode(pairingCode))
        for invalid in ["123456", String(pairingCode.dropLast()), pairingCode + "=", "pair_" + String(repeating: "/", count: 32)] {
            precondition(!Transport.validPairingCode(invalid))
        }
        try RemoteEditChecks.run()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        let shared = folder.appendingPathComponent("shared")
        try fm.createDirectory(at:shared,withIntermediateDirectories:false)
        let outside = folder.appendingPathComponent("private.txt")
        try Data("outside".utf8).write(to:outside)
        try fm.createSymbolicLink(at:shared.appendingPathComponent("link"),withDestinationURL:outside)
        try fm.createSymbolicLink(at:shared.appendingPathComponent("escape"),withDestinationURL:folder)
        try fm.linkItem(at:outside, to:shared.appendingPathComponent("hard"))
        let name = "研究.txt"
        let file = shared.appendingPathComponent(name)
        let text = String(repeating:"a",count:NodeFiles.chunk-1) + "你好吗"
        try Data(text.utf8).write(to:file)
        let files = try NodeFiles(folder:shared,picked:false)
        let listing = try files.list(".",offset:0)
        let entries = listing["entries"] as! [Object]
        precondition(entries.count == 1 && entries.first?["name"] as? String == name)
        for path in ["../private.txt","/etc/hosts","escape/private.txt","link","hard","x/../x",".env","a\0b"] {
            try rejects { _ = try files.read(path,offset:0,revision:nil,binary:false) }
        }
        let page = try files.read(name,offset:0,revision:nil,binary:false)
        let offset = page["next_offset"] as! Int
        let rev = page["source_revision"] as! String
        precondition(offset == NodeFiles.chunk-1)
        let end = try files.read(name,offset:offset,revision:rev,binary:false)
        precondition((page["content"] as! String) + (end["content"] as! String) == text)
        try rejects { _ = try files.read(name,offset:offset,revision:nil,binary:false) }
        try Data([0,1,255]).write(to:file)
        try rejects { _ = try files.read(name,offset:1,revision:rev,binary:false) }
        let bin = try files.read(name,offset:0,revision:nil,binary:true)
        precondition(bin["content"] as? String == "AAH/")
        let hello = try NodeProtocol.hello(device:"ios-test-1234")
        let data = hello["hello"] as! Object
        precondition(data["capabilities"] as? [String] == ["agentdock_context","ios_device_info","ios_list_dir","ios_read_file"])
        let context = try NodeProtocol.run(["operation":"context.local"],files:files,info:[:])
        let reply = try NodeProtocol.response(id:"req_test",value:context)
        precondition(reply["request_id"] as? String == "req_test")
        for tool in ["exec_command","apply_patch","ios_write_file"] {
            try rejects {
                _ = try NodeProtocol.run(["operation":"tool.call","arguments":["tool":tool,"arguments":Object()] as Object],files:files,info:[:])
            }
        }
        for url in ["http://example.org","https://user@example.org","https://example.org/mcp","https://example.org/?token=1"] {
            try rejects { _ = try Endpoint(url) }
        }
        let ws = try Endpoint("https://example.org/").socket()
        precondition(ws.absoluteString == "wss://example.org/v1/nodes/connect")
        let doc = try DocumentSnapshot(["path":"note.txt","size_bytes":4,"content":"old\n","truncated":false,"source_complete":true,"source_revision":"r1"])
        let patch = try doc.patch(to:"new\n*** Delete File: other\n")
        precondition(patch.contains("\n+*** Delete File: other\n"))
        try rejects { _ = try doc.patch(to:"") }
        try rejects { _ = try DocumentSnapshot(["content":"part","truncated":true]) }
        let windows = try DocumentSnapshot(["path":"settings.ini","size_bytes":5,"content":"old\r\n","truncated":false,"source_complete":true,"source_revision":"r1"])
        let normalized = try windows.normalizedDraft("new\n")
        precondition(normalized.utf8.elementsEqual("new\r\n".utf8))
        try rejects { _ = try windows.patch(to:"ends differently") }
        let desktop = try DesktopNode(["node_id":"n","name":"test","online":true,"capabilities":["acp_session","acp_interaction","acp_prompt"],
                                       "context":["acp":["enabled":true,"profiles":[["id":"work","kind":"codex"],["id":"x","kind":"other"]]] as Object]])
        precondition(desktop.codexProfiles == ["work"])
        let events: [Object] = [["seq":1,"type":"agent_message_chunk","update":["content":["type":"text","text":"Hello"]]],
                                ["seq":2,"type":"completed"]]
        let eventData: Object = ["run_id":"r","session_id":"s","next_seq":2,"events":events,"status":"completed","has_more":false]
        let eventPage = try EventPage(eventData,run:"r",session:"s",cursor:0)
        precondition(eventPage.text == "Hello" && eventPage.next == 2 && !eventPage.incomplete)
        try rejects { _ = try EventPage(eventData,run:"other",session:"s",cursor:0) }
        try rejects { _ = try PermissionItem(["status":"pending","session_id":"different"],session:"s") }
        try enhancedChecks(folder: folder, fm: fm)
        print("PASS: Codex profile, event identity, permission isolation")
        print("PASS: endpoint, hello, context, unavailable operations, links, offsets, revisions, UTF-8, binary, patch boundaries")
        print("PASS: WQFiles enhanced scope, app listing, gated tool and edits")
    }

    // 增强位置：用临时目录和假的 grant 闭包验证协议层；真实沙盒扩展只在设备上生效。
    static func enhancedChecks(folder: URL, fm: FileManager) throws {
        func appending(_ base: URL, _ parts: [String]) -> URL {
            parts.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
        }
        let root = folder.appendingPathComponent("wq-root")
        let container = appending(root, ["Containers", "Data", "Application", "ABC"])
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        try Data("cfg-v1".utf8).write(to: container.appendingPathComponent("config.plist"))

        precondition(EnhancedRoot.canonical("/var/mobile/Containers/Data/Application/ABC")
                     == "/private/var/mobile/Containers/Data/Application/ABC")
        precondition(EnhancedRoot.canonical("/private/var/mobile") == "/private/var/mobile")
        for bad in ["", "/private/var/mobile/../etc", "/private/var/mobile/Library/../../db",
                    "/private/var/containers/Bundle/Application/X", "/Applications", "relative/path",
                    "/private/var/mobileX/foo"] {
            precondition(EnhancedRoot.canonical(bad) == nil, "accepted \(bad)")
        }
        precondition(EnhancedRoot.label("/private/var/mobile/Containers") == "App 数据（容器）")
        precondition(EnhancedRoot.label("/private/var/mobile") == "组合共享（App 数据 + 媒体 + Library）")
        precondition(EnhancedRoot.compositeChildren == ["Containers", "Media", "Library"])

        let access = EnhancedAccess(root: root.path,
                                    grant: { _ in false },
                                    route: { "test-route" },
                                    apps: { [["bundle_id": "com.example.demo", "name": "Demo", "kind": "app", "path": container.path]] })
        let files = try NodeFiles(enhancedTestFolder: root, access: access)

        let hello = try NodeProtocol.hello(device: "ios-enhanced", enhanced: true)
        let descriptor = hello["hello"] as! Object
        let capabilities = descriptor["capabilities"] as? [String] ?? []
        precondition(capabilities.contains("ios_list_apps"))
        precondition((descriptor["tools"] as? [Object])?.contains(where: { $0["name"] as? String == "ios_list_apps" }) == true)
        // 普通共享的 tool 清单保持不变，也不能调用增强工具。
        let plain = try NodeProtocol.hello(device: "ios-plain")
        precondition((plain["hello"] as? Object)?["capabilities"] as? [String]
                     == ["agentdock_context","ios_device_info","ios_list_dir","ios_read_file"])
        let plainFiles = try NodeFiles(folder: folder, picked: false)
        do {
            _ = try NodeProtocol.run(["operation":"tool.call","arguments":["tool":"ios_list_apps","arguments":Object()] as Object],
                                     files: plainFiles, info: [:])
            throw DockError("普通共享不应允许 ios_list_apps")
        } catch is DockError {}

        let apps = try NodeProtocol.run(["operation":"tool.call","arguments":["tool":"ios_list_apps","arguments":Object()] as Object],
                                        files: files, info: [:])
        let rows = apps["apps"] as! [Object]
        precondition(rows.count == 1 && rows[0]["bundle_id"] as? String == "com.example.demo"
                     && rows[0]["path"] as? String == "Containers/Data/Application/ABC")

        let info = try NodeProtocol.run(["operation":"tool.call","arguments":["tool":"ios_device_info","arguments":Object()] as Object],
                                        files: files, info: [:])
        precondition((info["enhanced"] as? Object)?["provider"] as? String == "WQFiles")

        let listing = try files.list("Containers/Data/Application/ABC", offset: 0)
        precondition((listing["entries"] as? [Object])?.first?["name"] as? String == "config.plist")
        let read = try files.read("Containers/Data/Application/ABC/config.plist", offset: 0, revision: nil, binary: false)
        precondition(read["content"] as? String == "cfg-v1")

        let store = OriginalStore(directory: folder.appendingPathComponent("wq-originals"))
        let editable = try NodeFiles(enhancedTestFolder: root, access: access, writable: store)
        let created = try NodeProtocol.run(["operation":"tool.call",
            "arguments":["tool":"ios_write_file","arguments":["path":"Containers/Data/Application/ABC/new.cfg",
                                                               "mode":"create","content":"line=1\n"]] as Object] as Object,
            files: editable, info: [:])
        precondition(created["created"] as? Bool == true && created["verified"] as? Bool == true)
        let replaced = try NodeProtocol.run(["operation":"tool.call",
            "arguments":["tool":"ios_write_file","arguments":["path":"Containers/Data/Application/ABC/new.cfg",
                                                               "mode":"replace","source_revision":created["source_revision"]!,
                                                               "content":"line=2\n"]] as Object] as Object,
            files: editable, info: [:])
        precondition(replaced["verified"] as? Bool == true && replaced["backed_up"] as? Bool == true)
        let after = try files.read("Containers/Data/Application/ABC/new.cfg", offset: 0, revision: nil, binary: false)
        precondition(after["content"] as? String == "line=2\n")
        // 主机上的目录本来可读写，不触发授权重试；grant 闭包只作为真实设备的注入点。
    }
}
