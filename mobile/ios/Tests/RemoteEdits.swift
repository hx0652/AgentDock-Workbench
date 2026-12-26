import Foundation

// 在云端 macOS 与实际 iOS 模拟器上执行相同的文件系统和协议检查。
enum RemoteEditChecks {
    static func require(_ condition: Bool, _ label: String) throws {
        if !condition { throw DockError("检查未通过 · " + label) }
    }

    static func denied(_ operation: () throws -> Void) throws {
        do { try operation() } catch is DockError { return }
        throw DockError("意外允许了被禁止的写入")
    }

    static func verifyMonitoring() throws {
        let start = ContinuousClock.now
        var plan = SharingWindow(minutes:2,now:start)
        try require(plan.total == 12 && plan.remaining(at:start) == 120,"invalid probe window")
        try require(!plan.confirm(at:start.advanced(by:.seconds(-1))),"early reply")
        try require(plan.confirm(at:start),"initial reply")
        try require(!plan.confirm(at:start.advanced(by:.seconds(9))),"duplicate reply")
        let returned = start.advanced(by:.seconds(75))
        try require(plan.remaining(at:returned) == 45 && plan.confirm(at:returned),"resume after 75 seconds")
        try require(plan.confirmed == 2 && plan.lastReply == returned,"credited suspended interval")
        try require(!plan.confirm(at:plan.end) && plan.remaining(at:plan.end) == 0,"late reply")
        try require(plan.remaining(at:plan.end.advanced(by:.seconds(40))) == 0,"expired session")
        try require(SharingWindow(minutes:120,now:start).total == 720,"maximum window")
        for input in ["", "0", "0.5", "-1", "+1", "1000000", "999999999999999999999", "1e2", "10 0"] {
            try require(SharingWindow.parseMinutes(input) == nil,"accepted invalid custom duration")
        }
        for minutes in [1,7,15,61,120,121,240,1440,999999] {
            try require(SharingWindow.parseMinutes(" \(minutes) ") == minutes,"incorrect custom duration")
            let custom = SharingWindow(minutes:minutes,now:start)
            try require(custom.remaining(at:start) == minutes * 60 && custom.total == Int64(minutes * 6),"duration mismatch")
        }
        print("PASS: custom minutes including over two hours and rejected invalid input")
        print("PASS: timed connection monitoring, duplicates, suspension and deadline")
    }

    static func verifySelectedFile(base: URL) throws {
        let documents = try SharedDocuments.local().root
        let name = "only-" + UUID().uuidString + ".conf"
        let file = documents.appendingPathComponent(name)
        let sibling = documents.appendingPathComponent("sibling-" + UUID().uuidString + ".txt")
        try Data("one=1\n".utf8).write(to:file)
        try Data("private".utf8).write(to:sibling)
        try denied { _ = try FolderGrant.transferred(file,inPlace:false) }
        let transferred = try FolderGrant.transferred(file,inPlace:true)
        let directory = try FolderGrant.transferred(documents,inPlace:true)
        try require(transferred.singleFile && !directory.singleFile,"incorrect external type")
        let fromDrop = try FolderGrant.open(selected:transferred.url,unavailable:false,originals:nil,singleFile:true)
        let source = try ShareRoot(files:NodeFiles(folder:file,picked:false,singleFile:true))
        try require(try ShareRoot(files:fromDrop) == source,"transferred grant changed file identity")
        print("PASS: original location coordination for file and folder, rejected temporary representation")
        let selected = try FolderGrant.validate(file,singleFile:true)
        let restored = try FolderGrant.Selection.restore(selected.storedValue)
        try require(restored.singleFile,"file bookmark became a directory")
        try denied { _ = try FolderGrant.Selection.restore(["invalid":Data()]) }
        try denied { _ = try FolderGrant.open(selected:nil,unavailable:false,originals:nil,singleFile:true) }
        try denied { _ = try FolderGrant.validate(documents,singleFile:true) }
        try denied { _ = try FolderGrant.validate(file,singleFile:false) }
        let store = OriginalStore(directory:base.appendingPathComponent("single-originals"))
        let readOnly = try FolderGrant.open(selected:restored.url,unavailable:false,originals:nil,singleFile:true)
        let rw = try FolderGrant.open(selected:restored.url,unavailable:false,originals:store,singleFile:true)
        let listing = try rw.list(".",offset:0)
        let rows = listing["entries"] as? [Object]
        try require(rows?.count == 1 && rows?.first?["name"] as? String == name,"sibling visible")
        try denied { _ = try rw.list("..",offset:0) }
        try denied { _ = try rw.openRelative(".",directory:true) }
        for foreign in [sibling.lastPathComponent, "../"+name, "./"+name, file.path, name+"/other"] {
            try denied { _ = try rw.read(foreign,offset:0,revision:nil,binary:false) }
            try denied { _ = try rw.edit(foreign,change:.create(Data("other".utf8))) }
        }
        let first = try rw.read(name,offset:0,revision:nil,binary:false)
        guard let revision = first["source_revision"] as? String else { throw DockError("missing revision") }
        let patch = FileEdit.patch(Data("1".utf8), Data("2".utf8), revision)
        try denied { _ = try readOnly.edit(name,change:patch) }
        try denied { _ = try rw.edit(name,change:.create(Data("new".utf8))) }
        let result = try rw.edit(name,change:patch)
        try require(result["verified"] as? Bool == true && result["backed_up"] as? Bool == true,"unverified file write")
        try require(try Data(contentsOf:file) == Data("one=2\n".utf8),"edited a copy")
        let backups = try store.entries()
        try require(backups.count == 1,"missing single-file backup")
        try require(try Data(contentsOf:backups[0].url) == Data("one=1\n".utf8),"incorrect backup")
        try denied { _ = try rw.edit(name,change:patch) }
        let second = try rw.read(name,offset:0,revision:nil,binary:false)
        guard let next = second["source_revision"] as? String else { throw DockError("missing updated revision") }
        _ = try rw.edit(name,change:.replace(Data("two".utf8),next))
        try require(try Data(contentsOf:file) == Data("two".utf8),"replacement failed")
        try require(try Data(contentsOf:sibling) == Data("private".utf8),"sibling modified")
        try Data("external".utf8).write(to:file,options:.atomic)
        try denied { _ = try rw.read(name,offset:0,revision:nil,binary:false) }
        rw.revoke()
        try denied { _ = try rw.edit(name,change:patch) }
        print("PASS: in-place single file, private siblings, restricted paths, revision, backup, revocation and substitution")
    }

    static func verifyIncomingOriginal(base: URL) throws {
        let docs = try SharedDocuments.local().root
        let fm = FileManager.default
        let chosen = docs.appendingPathComponent("handoff-" + UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:chosen,withIntermediateDirectories:true)
        let file = chosen.appendingPathComponent("规则.ini")
        let sibling = chosen.appendingPathComponent("other.txt")
        let name = file.lastPathComponent
        let initial = Data("mode=alpha\n".utf8)
        try initial.write(to:file,options:.withoutOverwriting)
        try initial.write(to:sibling,options:.withoutOverwriting)
        try denied { _ = try IncomingDocument(url:file,openInPlace:false).inspect() }
        try denied { _ = try IncomingDocument(url:chosen,openInPlace:true).inspect() }
        try denied { _ = try IncomingDocument(url:URL(string:"https://example.org/item")!,openInPlace:true).inspect() }
        let temp = base.appendingPathComponent("temporary.txt")
        try initial.write(to:temp,options:.withoutOverwriting)
        try denied { _ = try IncomingDocument(url:temp,openInPlace:true).inspect() }

        let incoming = IncomingDocument(url:file,openInPlace:true)
        #if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
        try SimulatorBackground.stage("inspecting test document for tool call")
        #endif
        let checked = try incoming.inspect()
        let selected = try checked.confirmed()
        try require(selected.singleFile && checked.document.id == incoming.id,"lost single document identity")
        let store = OriginalStore(directory:base.appendingPathComponent("received-originals"))
        let ro = try FolderGrant.open(selected:selected.url,unavailable:false,originals:nil,singleFile:selected.singleFile)
        let rw = try FolderGrant.open(selected:selected.url,unavailable:false,originals:store,singleFile:selected.singleFile)
        func call(_ files: NodeFiles, _ tool: String, _ arguments: Object) throws -> Object {
            let payload: Object = ["operation":"tool.call","arguments":["tool":tool,"arguments":arguments] as Object]
            return try NodeProtocol.run(payload,files:files,info:[:])
        }
        let items = try call(ro,"ios_list_dir",["path":"."])["entries"] as? [Object]
        try require(items?.count == 1 && items?.first?["name"] as? String == name,"disclosed a sibling")
        try denied { _ = try call(rw,"ios_read_file",["path":sibling.lastPathComponent]) }
        try denied { _ = try call(rw,"ios_write_file",["path":name,"mode":"create","content":"other"]) }
        let read = try call(ro,"ios_read_file",["path":name])
        guard let revision = read["source_revision"] as? String else { throw DockError("missing incoming revision") }
        let patch: Object = ["path":name,"old_text":"alpha","new_text":"beta","source_revision":revision]
        try denied { _ = try call(ro,"ios_apply_patch",patch) }
        #if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
        try SimulatorBackground.stage("writing test original and verifying backup")
        #endif
        let result = try call(rw,"ios_apply_patch",patch)
        try require(result["verified"] as? Bool == true && result["backed_up"] as? Bool == true,"missing verification")
        try require(try Data(contentsOf:file) == Data("mode=beta\n".utf8),"did not edit original")
        try require(try Data(contentsOf:sibling) == initial,"edited neighboring file")
        let copies = try store.entries()
        try require(copies.count == 1,"missing backup")
        try require(try Data(contentsOf:copies[0].url) == initial,"incorrect original")
        try denied { _ = try call(rw,"ios_apply_patch",patch) }
        // 拒绝的原因必须是原件身份发生变化，不能靠文件提供方碰巧拒绝旧书签来通过。
        #if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
        try SimulatorBackground.stage("checking identity before resolving a replaced file bookmark")
        #endif
        try require(try ShareRoot(files:rw) != checked.identity,"fixture did not replace the original inode")
        do {
            _ = try checked.confirmed()
            throw CheckFailure.changedIdentityAccepted
        } catch let error as DockError {
            try require(error.message == IncomingDocument.Original.changed.message,"wrong reason for rejected identity")
        }
        print("PASS: document handoff, copy rejection, single original protocol edit, backup, revision and stale selection")
    }

    private enum CheckFailure: Error { case changedIdentityAccepted }

    static func verifyInbox() throws {
        let docs = try SharedDocuments.local().root
        let inbox = docs.appendingPathComponent("Inbox",isDirectory:true)
        try FileManager.default.createDirectory(at:inbox,withIntermediateDirectories:true)
        let name = "pending-" + UUID().uuidString + ".txt"
        let pending = inbox.appendingPathComponent(name)
        let bytes = Data("pending".utf8)
        try bytes.write(to:pending,options:.withoutOverwriting)
        try denied { _ = try IncomingDocument(url:pending,openInPlace:true).inspect() }
        try denied { _ = try FolderGrant.open(selected:pending,unavailable:false,originals:nil,singleFile:true) }
        let root = try FolderGrant.open(selected:nil,unavailable:false,originals:nil)
        let listing = try root.list(".",offset:0)
        guard let rows = listing["entries"] as? [Object] else { throw DockError("missing Documents listing") }
        try require(!rows.contains { ($0["name"] as? String)?.lowercased() == "inbox" },"Inbox disclosed")
        try denied { _ = try root.list("Inbox",offset:0) }
        try denied { _ = try root.read("inbox/" + name,offset:0,revision:nil,binary:false) }
        let imported = try SharedDocuments.local().importFile(pending)
        try require(try Data(contentsOf:imported) == bytes,"explicit copy import failed")
        _ = try root.read(name,offset:0,revision:nil,binary:false)
        print("PASS: pending Inbox copies stay private until explicit import")
    }

    static func verifyDocumentAccess(base:URL) throws {
        let fm = FileManager.default
        let folder = base.appendingPathComponent("documents",isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let docs = SharedDocuments(root:folder)
        let input = base.appendingPathComponent("手机规则.conf")
        let original = Data("[General]\r\nsetting = previous\r\n".utf8)
        try original.write(to:input)
        let copy = try docs.importFile(input)
        try require(try Data(contentsOf:copy) == original,"import changed bytes")
        let exports = try docs.exportedFiles()
        try require(exports.map(\.lastPathComponent) == ["手机规则.conf"],"export choices")
        try Data("other".utf8).write(to:input)
        try denied { _ = try docs.importFile(input) }
        try require(try Data(contentsOf:copy) == original,"overwrote name collision")
        let bookmark = try folder.bookmarkData(options:.minimalBookmark,includingResourceValuesForKeys:nil,relativeTo:nil)
        let resolved = try FolderGrant.resolve(bookmark)
        let first = try ShareRoot(files:NodeFiles(folder:folder,picked:false))
        let reopened = try ShareRoot(files:NodeFiles(folder:resolved,picked:false))
        let different = try ShareRoot(files:NodeFiles(folder:base,picked:false))
        try require(first == reopened && first != different,"root changed during resume")
        try require(ShareRoot.isTransportFailure(URLError(.networkConnectionLost)),"network break")
        try require(!ShareRoot.isTransportFailure(URLError(.serverCertificateUntrusted)),"TLS failure must not retry")
        try require(!ShareRoot.isTransportFailure(DockError("contract")),"invalid protocol must not retry")
        print("PASS .conf import/export, collision refusal, scoped folder identity and reconnect policy")
    }

    // 不打开系统选择器，不执行导入。在同一授权位置先由远端创建，再修改已有原件。
    static func verifyDirectSharing(base: URL) throws {
        let backup = OriginalStore(directory:base.appendingPathComponent("direct-backups",isDirectory:true))
        try denied { _ = try FolderGrant.open(selected:nil,unavailable:true,originals:backup) }
        let editable = try FolderGrant.open(selected:nil,unavailable:false,originals:backup)
        let readOnly = try FolderGrant.open(selected:nil,unavailable:false,originals:nil)
        let docs = try SharedDocuments.local()
        // 系统选择器返回文稿子目录后，重开书签且只将这一层作为根目录。
        let chosen = docs.root.appendingPathComponent("chosen-" + UUID().uuidString, isDirectory:true)
        let child = chosen.appendingPathComponent("child", isDirectory:true)
        try FileManager.default.createDirectory(at:child,withIntermediateDirectories:true)
        let saved = try FolderGrant.bookmark(chosen)
        let selected = try FolderGrant.open(selected:FolderGrant.resolve(saved),unavailable:false,originals:nil)
        let identity = try ShareRoot(files:selected)
        let expected = try ShareRoot(files:NodeFiles(folder:chosen,picked:false))
        let sub = try ShareRoot(files:NodeFiles(folder:child,picked:false))
        try require(identity == expected && identity != sub && !selected.canWrite,"incorrect picked directory")
        try require(try ShareRoot(files:readOnly) != identity,"unexpectedly authorized parent")
        print("PASS: selected folder bookmark restored without granting parent or choosing child")
        let name = "direct-" + UUID().uuidString + ".txt"
        let target = docs.root.appendingPathComponent(name)
        func call(_ scope:NodeFiles,_ tool:String,_ args:Object) throws -> Object {
            let payload:Object = ["operation":"tool.call","arguments":["tool":tool,"arguments":args] as Object]
            return try NodeProtocol.run(payload,files:scope,info:[:])
        }
        let create:Object = ["path":name,"mode":"create","content":"one\r\n"]
        try denied { _ = try call(readOnly,"ios_write_file",create) }
        _ = try call(editable,"ios_write_file",create)
        try require(try Data(contentsOf:target) == Data("one\r\n".utf8),"direct create in Documents")
        let read = try call(readOnly,"ios_read_file",["path":name])
        guard let revision = read["source_revision"] as? String else { throw DockError("no shared revision") }
        let patch:Object = ["path":name,"source_revision":revision,"old_text":"one","new_text":"two"]
        try denied { _ = try call(readOnly,"ios_apply_patch",patch) }
        _ = try call(editable,"ios_apply_patch",patch)
        try require(try Data(contentsOf:target) == Data("two\r\n".utf8),"direct edit of original")
        let records = try backup.entries()
        try require(records.count == 1,"direct edit backup count")
        try require(try Data(contentsOf:records[0].url) == Data("one\r\n".utf8),"original backup mismatch")
        print("PASS direct Documents access without picking or importing, read-only denial and in-place patch")
    }

    static func run() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        try verifyMonitoring()
        try verifyDocumentAccess(base:base)
        try verifyDirectSharing(base:base)
        try verifySelectedFile(base:base)
        #if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
        try SimulatorBackground.stage("checking document handoff inputs")
        #endif
        try verifyIncomingOriginal(base:base)
        #if os(iOS)
        #if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
        try SimulatorBackground.stage("checking pending Inbox visibility")
        #endif
        try verifyInbox()
        #endif
        let shared = base.appendingPathComponent("shared", isDirectory:true)
        let storage = OriginalStore(directory:base.appendingPathComponent("private",isDirectory:true))
        let group = shared.appendingPathComponent("配置", isDirectory:true)
        try fm.createDirectory(at:group,withIntermediateDirectories:true)
        let path = "配置/规则.conf"
        let file = group.appendingPathComponent("规则.conf")
        let initial = "第一行\r\nrouting=auto\r\n最后一行\r\n"
        let first = initial.replacingOccurrences(of:"routing=auto",with:"routing=direct")
        let ro = try NodeFiles(folder:shared,picked:false)
        let rw = try NodeFiles(folder:shared,picked:false,writable:storage)
        let create: Object = ["path":path,"mode":"create","content":initial]
        func call(_ files: NodeFiles, _ name: String, _ args: Object) throws -> Object {
            let req: Object = ["operation":"tool.call","arguments":["tool":name,"arguments":args] as Object]
            let input = try decodeObject(encodeObject(req))
            let value = try NodeProtocol.run(input,files:files,info:[:])
            let response = try NodeProtocol.response(id:"edit-check",value:value)
            let encoded = try decodeObject(encodeObject(response))
            guard let result = encoded["result"] as? Object, let out = result["structuredContent"] as? Object
                else { throw DockError("返回结果缺少 structuredContent") }
            return out
        }
        func version(_ target: String) throws -> String {
            let read = try call(rw,"ios_read_file",["path":target])
            guard let rev = read["source_revision"] as? String else { throw DockError("缺少版本") }
            return rev
        }
        let hello = try NodeProtocol.hello(device:"ios-edit-check",writable:rw.canWrite)
        let desc = hello["hello"] as! Object
        let specs = desc["tools"] as! [Object]
        let mutations = specs.filter { ($0["annotations"] as? Object)?["readOnlyHint"] as? Bool == false }
        try require(mutations.compactMap{$0["name"] as? String} == ["ios_write_file","ios_apply_patch"],"tool annotations")
        try require(try call(ro,"ios_device_info",[:])["read_only"] as? Bool == true,"read-only info")
        try require(try call(rw,"ios_device_info",[:])["read_only"] as? Bool == false,"editable info")
        try denied { _ = try call(ro,"ios_write_file",create) }
        try require(!fm.fileExists(atPath:file.path),"read-only wrote a file")
        let made = try call(rw,"ios_write_file",create)
        try require(made["created"] as? Bool == true && made["verified"] as? Bool == true,"create")
        try require(try Data(contentsOf:file) == Data(initial.utf8),"create readback")
        try denied { _ = try call(rw,"ios_write_file",create) }
        let v1 = try version(path)
        let patch: Object = ["path":path,"source_revision":v1,"old_text":"routing=auto","new_text":"routing=direct"]
        try denied { _ = try call(ro,"ios_apply_patch",patch) }
        try denied { _ = try call(rw,"ios_write_file",["path":path,"mode":"replace","content":"no revision"]) }
        try denied { _ = try call(rw,"ios_apply_patch",["path":path,"source_revision":v1,"old_text":"行","new_text":"x"]) }
        try denied { _ = try call(rw,"ios_apply_patch",["path":path,"source_revision":v1,"old_text":"absent","new_text":"x"]) }
        let updated = try call(rw,"ios_apply_patch",patch)
        try require(updated["backed_up"] as? Bool == true,"backup result")
        try require(try Data(contentsOf:file) == Data(first.utf8),"literal CRLF patch")
        let entries = try storage.entries()
        try require(entries.count == 1,"backup count")
        try require(try Data(contentsOf:entries[0].url) == Data(initial.utf8),"backup bytes")
        try denied { _ = try call(rw,"ios_apply_patch",patch) }
        try denied { _ = try call(rw,"ios_write_file",["path":path,"mode":"replace","source_revision":v1,"content":"stale"]) }
        let v2 = try version(path)
        try require(v2 != v1,"revision did not advance")
        try denied { _ = try call(rw,"ios_write_file",["path":path,"mode":"replace","source_revision":v2,"content":""]) }
        try denied { _ = try call(rw,"ios_apply_patch",["path":path,"source_revision":v2,"old_text":first,"new_text":""]) }
        try denied { _ = try call(rw,"ios_delete_file",["path":path]) }
        try denied { _ = try call(rw,"ios_write_file",["path":"other","mode":"create","content":"x","force":true]) }
        try denied { _ = try call(rw,"ios_write_file",["path":"big","mode":"create","content":String(repeating:"x",count:262145)]) }
        try denied { _ = try call(rw,"ios_write_file",["path":"raw","mode":"create","encoding":"base64","content":"%%%"]) }
        try require(try Data(contentsOf:file) == Data(first.utf8),"rejections changed contents")
        let replaced = try call(rw,"ios_write_file",["path":path,"mode":"replace","source_revision":v2,"content":"new"])
        try require(replaced["verified"] as? Bool == true,"replace result")
        try require(try Data(contentsOf:file) == Data("new".utf8),"write readback")
        try require(try Data(contentsOf:entries[0].url) == Data(first.utf8),"most recent original")
        let binary = try call(rw,"ios_write_file",["path":"image.bin","mode":"create","encoding":"base64","content":"AAH/"])
        try require(binary["size_bytes"] as? Int == 3,"base64 input")
        try require(try Data(contentsOf:shared.appendingPathComponent("image.bin")) == Data([0,1,255]),"base64 bytes")
        let outside = base.appendingPathComponent("owner.txt")
        try Data("untouched".utf8).write(to:outside)
        try fm.createSymbolicLink(at:shared.appendingPathComponent("link"),withDestinationURL:outside)
        try fm.createSymbolicLink(at:shared.appendingPathComponent("escape"),withDestinationURL:base)
        try fm.linkItem(at:outside,to:shared.appendingPathComponent("hard"))
        for name in ["../owner.txt","/outside",".secret","./a","配置/../s","配置//a","bad\\path","x\0y",
                     "link","escape/unwanted","hard","配置","配置/.\u{301}x","missing/b"] {
            try denied { _ = try call(rw,"ios_write_file",["path":name,"mode":"create","content":"x"]) }
            try denied { _ = try call(rw,"ios_write_file",["path":name,"mode":"replace","source_revision":v2,"content":"x"]) }
        }
        try require(try Data(contentsOf:outside) == Data("untouched".utf8),"external file modified")
        try require(!fm.fileExists(atPath:base.appendingPathComponent("unwanted").path),"escaped root")
        // 真实的不可写备份位置，验证备份失败时绝不替换原文件。
        let broken = OriginalStore(directory:outside.appendingPathComponent("invalid"))
        let noBackup = try NodeFiles(folder:shared,picked:false,writable:broken)
        let current = try version(path)
        var backupFailed = false
        do { _ = try call(noBackup,"ios_write_file",["path":path,"mode":"replace","source_revision":current,"content":"must fail"]) }
        catch { backupFailed = true }
        try require(backupFailed,"backup failure not detected")
        try require(try Data(contentsOf:file) == Data("new".utf8),"original damaged by backup failure")
        let siblings = try fm.contentsOfDirectory(atPath:group.path)
        try require(!siblings.contains(where:{$0.hasPrefix(".agentdock-")}),"staged file left behind")
        rw.revoke()
        try denied { _ = try call(rw,"ios_write_file",["path":"blocked","mode":"create","content":"x"]) }
        try require(!fm.fileExists(atPath:shared.appendingPathComponent("blocked").path),"write after stop")
        print("PASS: real remote create, replace, UTF-8 patch, backup and readback, stale versions, boundaries and revocation")
    }
}
