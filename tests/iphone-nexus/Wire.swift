import Foundation

@main
struct Wire {
    @MainActor static func main() async throws {
        let server = try Endpoint(CommandLine.arguments[1])
        let pairing = try await Transport.pair(server, code:CommandLine.arguments[2], name:"iOS integration")
        let client = DesktopClient(endpoint:server, token:CommandLine.arguments[3])
        let base = URL(fileURLWithPath:FileManager.default.currentDirectoryPath,isDirectory:true)
        let root = base.appendingPathComponent("shared",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        let originals = OriginalStore(directory:base.appendingPathComponent("originals",isDirectory:true))
        let file = "sample.conf"
        let disk = root.appendingPathComponent(file)

        func invoke(_ name: String, _ input: Object = [:]) async throws -> Object {
            try await client.call(name,node:pairing.nodeID,args:input)
        }
        func catalog() async throws -> Set<String> {
            let answer = try await Transport.post(server.url.appendingPathComponent("mcp"),
                body:["jsonrpc":"2.0","id":"catalogue","method":"tools/list","params":Object()],
                token:client.token,status:200)
            guard let result = answer["result"] as? Object, let specs = result["tools"] as? [Object] else {
                throw DockError("invalid tools/list")
            }
            return Set(specs.compactMap { $0["name"] as? String })
        }

        // 同一设备从只读切到读写，再切回只读，检查 Nexus 实际发布的工具目录与拒绝行为。
        for phase in 0...3 {
            let single = phase == 3
            let writable = phase == 1 || single
            let files = try NodeFiles(folder:single ? disk : root,picked:false,writable:writable ? originals : nil,singleFile:single)
            let link = try Connection(pairing:pairing,files:files,info:{ ["os":"iOS"] },changed:{ print($0) })
            var ready = false
            let running = Task { try await link.run(device:pairing.deviceID) { ready = true } }
            defer { link.stop(); running.cancel() }
            for _ in 0..<100 where !ready { try await Task.sleep(for:.milliseconds(50)) }
            guard ready else {
                link.stop()
                try await running.value
                throw DockError("node not ready")
            }
            var responses = 0
            link.checkLiveness { responses += 1 }
            link.checkLiveness { responses += 100 }
            for _ in 0..<80 where link.isVerifying { try await Task.sleep(for:.milliseconds(50)) }
            guard responses == 1 && !link.isVerifying && files.canWrite == writable else { throw DockError("resume ping failed") }
            print("PASS live WebSocket resume probe")
            let nodes = try await client.nodes()
            guard let node = nodes.first(where:{ $0.id == pairing.nodeID }), node.online, node.os == "ios",
                  node.capabilities.contains("ios_write_file") == writable else { throw DockError("context mismatch") }
            let tools = try await catalog()
            let edits: Set<String> = ["ios_write_file","ios_apply_patch"]
            let published = edits.intersection(tools)
            guard tools.contains("ios_read_file"), published == (writable ? edits : []) else {
                throw DockError("Nexus published unexpected edit tools in phase \(phase): \(published)")
            }
            let info = try await invoke("ios_device_info")
            guard info["read_only"] as? Bool == !writable else { throw DockError("permission mismatch") }
            if single {
                let sibling = root.appendingPathComponent("other.txt")
                try Data("private".utf8).write(to:sibling)
                let listing = try await invoke("ios_list_dir",["path":"."])
                let rows = listing["entries"] as? [Object]
                guard rows?.count == 1, rows?.first?["path"] as? String == file else { throw DockError("single-file catalog leaked siblings") }
                var rejected = false
                do { _ = try await invoke("ios_read_file",["path":"other.txt"]) } catch is DockError { rejected = true }
                guard rejected else { throw DockError("read unselected sibling") }
                let current = try await invoke("ios_read_file",["path":file])
                guard let version = current["source_revision"] as? String else { throw DockError("unknown version") }
                let changed = try await invoke("ios_apply_patch",["path":file,"source_revision":version,"old_text":"saved","new_text":"edited"])
                guard changed["verified"] as? Bool == true, try Data(contentsOf:disk) == Data("edited".utf8),
                      try Data(contentsOf:sibling) == Data("private".utf8) else { throw DockError("single document edit failed") }
                print("PASS real MCP edit of the selected original and denied sibling access")
            } else if !writable {
                var rejected = false
                do { _ = try await invoke("ios_write_file",["path":"denied","content":"no","mode":"create"]) }
                catch is DockError { rejected = true }
                guard rejected, !FileManager.default.fileExists(atPath:root.appendingPathComponent("denied").path)
                    else { throw DockError("unauthorized create") }
                print("PASS read-only catalog and denied remote write, phase \(phase)")
            } else {
                let start = "mode=auto\r\n备注=保持\r\n"
                let created = try await invoke("ios_write_file",["path":file,"mode":"create","content":start])
                let list = try await invoke("ios_list_dir",["path":"."])
                let first = try await invoke("ios_read_file",["path":file])
                guard created["verified"] as? Bool == true, list["total"] as? Int == 1,
                      let rev = first["source_revision"] as? String, first["content"] as? String == start
                    else { throw DockError("create verification failed") }
                // 使用实际服务端和当前已授权的连接，跨越旧版实测的离线时段。
                // 验证网络协议与回包，iOS 是否批准后台运行只能在设备上另外确认。
                let clock = ContinuousClock()
                let began = clock.now
                var checks = SharingWindow(minutes:2,now:began)
                for second in stride(from:0,through:70,by:10) {
                    try await clock.sleep(until:began.advanced(by:.seconds(second)))
                    link.checkLiveness { checks.confirm(at:clock.now) }
                    for _ in 0..<80 where link.isVerifying { try await Task.sleep(for:.milliseconds(50)) }
                    guard !link.isVerifying, checks.confirmed == Int64(second/10+1) else {
                        throw DockError("unconfirmed connection check at \(second)")
                    }
                    let latest = try await invoke("ios_device_info")
                    guard latest["read_only"] as? Bool == false else { throw DockError("lost write grant") }
                }
                try await clock.sleep(until:began.advanced(by:.seconds(75)))
                let retained = try await invoke("ios_read_file",["path":file])
                guard retained["content"] as? String == start, retained["source_revision"] as? String == rev
                    else { throw DockError("unexpected state after 75 seconds") }
                print("PASS 75s live Nexus session, eight confirmed pongs, retained access and revision")
                let patch: Object = ["path":file,"source_revision":rev,"old_text":"auto","new_text":"direct"]
                let patched = try await invoke("ios_apply_patch",patch)
                let expected = "mode=direct\r\n备注=保持\r\n"
                guard patched["backed_up"] as? Bool == true,
                      try Data(contentsOf:disk) == Data(expected.utf8) else { throw DockError("patch mismatch") }
                var stale = false
                do { _ = try await invoke("ios_write_file",["path":file,"source_revision":rev,"mode":"replace","content":"stale"]) }
                catch let error as DockError {
                    guard error.message.contains("版本已变化") else { throw error }
                    stale = true
                }
                let read = try await invoke("ios_read_file",["path":file])
                guard stale, let current = read["source_revision"] as? String, read["content"] as? String == expected else {
                    throw DockError("stale revision accepted")
                }
                let saved = try await invoke("ios_write_file",["path":file,"source_revision":current,"mode":"replace","content":"saved"])
                let after = try await invoke("ios_read_file",["path":file])
                let backups = try originals.entries()
                guard saved["verified"] as? Bool == true, after["content"] as? String == "saved",
                      backups.count == 1, try Data(contentsOf:backups[0].url) == Data(expected.utf8) else {
                    throw DockError("replace mismatch")
                }
                print("PASS MCP create, list, read, patch, stale rejection, replacement, backup and readback")
            }
            link.stop()
            running.cancel()
            try await Task.sleep(for:.milliseconds(400))
        }
        print("PASS NexusDock pairing and authenticated WebSocket, read-only -> writable -> read-only")
    }
}
