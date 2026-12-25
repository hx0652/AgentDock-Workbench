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
        print("PASS: Codex profile, event identity, permission isolation")
        print("PASS: endpoint, hello, context, unavailable operations, links, offsets, revisions, UTF-8, binary, patch boundaries")
    }
}
