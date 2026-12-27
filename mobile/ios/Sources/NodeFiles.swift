import Foundation
import Darwin
import CryptoKit

typealias Object = [String: Any]

struct DockError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func encodeObject(_ object: Object) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
}

func decodeObject(_ data: Data) throws -> Object {
    guard let value = try JSONSerialization.jsonObject(with: data) as? Object else {
        throw DockError("服务器返回的 JSON 不是对象")
    }
    return value
}

func digest(_ bytes: Data) -> String {
    "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

// WQFiles 沙盒逃逸（worse_query / hotd0g）授予的共享根。
// grant 在系统以 EPERM/EACCES 拒绝时按绝对路径申请沙盒扩展；
// apps 返回 LaunchServices 数据库里的 App / 扩展容器。
struct EnhancedAccess: @unchecked Sendable {
    let root: String
    let grant: @Sendable (String) -> Bool
    let route: @Sendable () -> String
    let apps: @Sendable () -> [[String: Any]]
}

// 只允许 WQFiles 能到达的 mobile 树；拒绝越界、相对路径和 ..
enum EnhancedRoot {
    static let prefixes = ["/private/var/mobile", "/private/var/mobile/Containers",
                           "/private/var/mobile/Media", "/private/var/mobile/Library"]

    static func canonical(_ path: String) -> String? {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, p.utf8.count <= 1024, !p.contains("\0") else { return nil }
        if p.hasPrefix("/var/") { p = "/private" + p }
        let parts = p.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3, parts[0] == "private", parts[1] == "var", parts[2] == "mobile",
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let canonical = "/" + parts.joined(separator: "/")
        guard prefixes.contains(where: { canonical == $0 || canonical.hasPrefix($0 + "/") }) else { return nil }
        return canonical
    }

    static func label(_ path: String) -> String {
        switch path {
        case "/private/var/mobile": return "mobile 根目录"
        case "/private/var/mobile/Containers": return "App 数据（容器）"
        case "/private/var/mobile/Media": return "媒体与相册"
        case "/private/var/mobile/Library": return "Library"
        default: return path.replacingOccurrences(of: "/private/var/mobile/", with: "")
        }
    }
}

// 一次共享固定在同一目录描述符。即使目录被替换，也不跟随符号链接。
final class NodeFiles: @unchecked Sendable {
    let root: Int32
    let folder: URL
    let singleFile: Bool
    let originals: OriginalStore?
    let enhanced: EnhancedAccess?
    let writeLock = NSLock()
    private let accessLock = NSLock()
    private var revoked = false
    private let scope: URL?
    static let chunk = 48 * 1024
    private let isLocalDocuments: Bool

    // iOS 可在用户确认导入前把副本放进本应用的 Documents/Inbox。
    // 仅保留本机这个收件箱，不限制用户在其他授权位置创建的同名文件夹。
    static func documentLocation(_ url: URL) throws -> (root: Bool, inbox: Bool) {
        let docs = try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:false)
        let home = docs.resolvingSymlinksInPath().pathComponents
        let path = url.resolvingSymlinksInPath().pathComponents
        guard path.starts(with:home) else { return (false,false) }
        return (path.count == home.count, path.dropFirst(home.count).first?.lowercased() == "inbox")
    }

    func checkInbox(_ parts: [String]) throws {
        if isLocalDocuments && parts.first?.lowercased() == "inbox" {
            throw DockError("系统收件箱不共享。请先在 AgentDock 中明确导入副本。")
        }
    }

    // 仅本次上线持有写权限。只读会话不创建备份库，也不能在连接中途升级权限。
    init(folder: URL, picked: Bool, writable: OriginalStore? = nil, singleFile: Bool = false) throws {
        self.singleFile = singleFile
        self.folder = folder
        self.originals = writable
        self.enhanced = nil
        guard folder.isFileURL else { throw DockError("请选择可读取的位置") }
        let location = try Self.documentLocation(folder)
        guard !location.inbox else { throw DockError("系统收件箱中的文件是临时副本，不能共享原件。") }
        isLocalDocuments = location.root
        if singleFile, try Self.components(folder.lastPathComponent).count != 1 { throw DockError("文件名无效") }
        if picked && !folder.startAccessingSecurityScopedResource() {
            throw DockError("未获得所选位置的访问权限，请重新选择。")
        }
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (singleFile ? O_NONBLOCK : O_DIRECTORY)
        let fd = Darwin.open(folder.path, flags)
        guard fd >= 0 else {
            let error = Self.failure(singleFile ? "文件尚未下载或无法打开" : "无法打开共享目录")
            if picked { folder.stopAccessingSecurityScopedResource() }
            throw error
        }
        if singleFile {
            var info = stat()
            guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                Darwin.close(fd)
                if picked { folder.stopAccessingSecurityScopedResource() }
                throw DockError("仅能授权普通文件，不允许链接、目录或特殊文件。")
            }
        }
        root = fd
        scope = picked ? folder : nil
    }

    // WQFiles 增强根：先用沙盒逃逸为根目录申请扩展，再固定目录描述符。
    // 后续每个被拒绝的 openat 都会按绝对路径重试申请（见 openComponent）。
    init(enhanced: EnhancedAccess, writable: OriginalStore? = nil) throws {
        guard let canonical = EnhancedRoot.canonical(enhanced.root) else {
            throw DockError("WQFiles 增强位置必须是 /private/var/mobile 下的目录")
        }
        self.singleFile = false
        self.folder = URL(fileURLWithPath: canonical, isDirectory: true)
        self.originals = writable
        self.enhanced = enhanced
        self.isLocalDocuments = false
        self.scope = nil
        var fd = Self.openEnhancedDirectory(canonical, grant: enhanced.grant)
        if fd < 0, errno == EPERM || errno == EACCES {
            fd = Self.openEnhancedDirectory(canonical, grant: enhanced.grant)
        }
        guard fd >= 0 else { throw Self.failure("WQFiles 无法打开「\(EnhancedRoot.label(canonical))」") }
        root = fd
    }

    private static func openEnhancedDirectory(_ path: String, grant: (String) -> Bool) -> Int32 {
        var fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd < 0, errno == EPERM || errno == EACCES, grant(path) {
            fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        return fd
    }

#if AGENTDOCK_HOST_CHECKS
    // 仅主机检查使用：在临时目录上验证增强位置的协议与写入逻辑，
    // 不要求真实的 /private/var/mobile，也不会申请任何系统扩展。
    init(enhancedTestFolder: URL, access: EnhancedAccess, writable: OriginalStore? = nil) throws {
        self.singleFile = false
        self.folder = enhancedTestFolder
        self.originals = writable
        self.enhanced = access
        self.isLocalDocuments = false
        self.scope = nil
        let fd = Darwin.open(enhancedTestFolder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.failure("无法打开测试位置") }
        root = fd
    }
#endif

    // 相对路径对应的绝对路径；提升权限与容器目录授权都只围绕这个真实路径。
    private func absolute(_ relative: String) -> String {
        if relative.isEmpty || relative == "." { return folder.path }
        return folder.path + "/" + relative
    }

    func ensureGranted(_ relative: String) {
        guard let enhanced else { return }
        _ = enhanced.grant(absolute(relative))
        _ = enhanced.grant(absolute((relative as NSString).deletingLastPathComponent))
    }

    // 打开一级路径。沙盒以 EPERM/EACCES 拒绝时，先申请该目录/文件自身的扩展，
    // 再尝试它的父目录（worse_query 的写入要求父目录自身的扩展）。
    private func openComponent(_ dirfd: Int32, part: String, flags: Int32, relative: String) -> Int32 {
        var next = openat(dirfd, part, flags)
        guard next < 0, let enhanced, errno == EPERM || errno == EACCES else { return next }
        let original = errno
        if enhanced.grant(absolute(relative)) {
            next = openat(dirfd, part, flags)
            if next >= 0 { return next }
        }
        if enhanced.grant(absolute((relative as NSString).deletingLastPathComponent)) {
            next = openat(dirfd, part, flags)
            if next >= 0 { return next }
        }
        errno = original
        return -1
    }

    deinit {
        Darwin.close(root)
        scope?.stopAccessingSecurityScopedResource()
    }

    var canWrite: Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        return originals != nil && !revoked
    }

    func revoke() {
        accessLock.lock()
        revoked = true
        accessLock.unlock()
    }

    // 撤销和最终的原子改名互斥。文件读取、校验和备份不占用这个锁。
    func commit(_ action: () throws -> Void) throws {
        accessLock.lock()
        defer { accessLock.unlock() }
        try Task.checkCancellation()
        guard originals != nil && !revoked else { throw DockError("写入已停用") }
        try action()
    }

    static func failure(_ action: String) -> DockError {
        DockError(action + " · " + String(cString: strerror(errno)))
    }

    // 按文件系统使用的 UTF-8 分隔符检查路径，避免组合字符影响边界。
    static func components(_ path: String) throws -> [String] {
        let raw = path.utf8
        guard !raw.isEmpty, raw.count <= 1024, !raw.contains(92),
              !raw.contains(where: { $0 < 32 || $0 == 127 }) else {
            throw DockError("只接受共享目录内的相对路径")
        }
        return try raw.split(separator: 47, omittingEmptySubsequences: false).map { part in
            guard !part.isEmpty, part.first != 46 else {
                throw DockError("不允许空路径、隐藏路径或跨目录访问")
            }
            return String(decoding: part, as: UTF8.self)
        }
    }

    static func revision(_ st: stat) -> String {
        let mark = "\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):\(st.st_ctimespec.tv_sec):\(st.st_ctimespec.tv_nsec)"
        return digest(Data(mark.utf8))
    }

    func openRelative(_ path: String, directory: Bool) throws -> Int32 {
        guard !singleFile else { throw DockError("单文件授权不允许遍历目录") }
        let parts = directory && path == "." ? [] : try Self.components(path)
        try checkInbox(parts)
        var fd = openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd < 0, let enhanced, errno == EPERM || errno == EACCES {
            _ = enhanced.grant(folder.path)
            fd = openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard fd >= 0 else { throw Self.failure("无法访问共享目录") }
        for (i, part) in parts.enumerated() {
            let isDir = directory || i < parts.count - 1
            let flags = O_CLOEXEC | O_RDONLY | O_NOFOLLOW | O_NONBLOCK | (isDir ? O_DIRECTORY : 0)
            let relative = parts.prefix(i + 1).joined(separator: "/")
            let next = openComponent(fd, part: part, flags: flags, relative: relative)
            if next < 0 {
                let error = Self.failure("无法打开路径")
                Darwin.close(fd)
                throw error
            }
            Darwin.close(fd)
            fd = next
        }
        return fd
    }

    func list(_ path: String, offset: Int) throws -> Object {
        if singleFile {
            guard path == ".", offset == 0 || offset == 1 else { throw DockError("仅可列举获授权的单个文件") }
            return try coordinateRead { fd in
                var st = stat()
                guard fstat(fd,&st) == 0 else { throw Self.failure("无法获取文件大小") }
                let name = self.folder.lastPathComponent
                let row: Object = ["name":name, "path":name, "type":"file", "size_bytes":st.st_size]
                return ["entries":offset == 0 ? [row] : [], "total":1, "next_offset":1, "has_more":false]
            }
        }
        let fd = try openRelative(path, directory: true)
        guard let dir = fdopendir(fd) else {
            let error = Self.failure("无法列出目录")
            Darwin.close(fd)
            throw error
        }
        defer { closedir(dir) }
        var entries: [(String, String, Int64)] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(dir) else {
                if errno != 0 { throw Self.failure("目录读取失败") }
                break
            }
            var rawName = item.pointee.d_name
            let name = withUnsafeBytes(of: &rawName) { buf in
                String(decoding: buf.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
            }
            if name.hasPrefix(".") || name.contains("\\") { continue }
            if isLocalDocuments && path == "." && name.lowercased() == "inbox" { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.failure("目录项已变动") }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1) else { continue }
            guard entries.count < 10000 else { throw DockError("文件夹过大，请缩小共享范围") }
            entries.append((name, kind == S_IFDIR ? "directory" : "file", info.st_size))
        }
        guard offset >= 0, offset <= entries.count else { throw DockError("目录偏移超出范围") }
        entries.sort { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        let end = min(entries.count, offset + 100)
        let rows: [Object] = entries[offset..<end].map { name, type, size in
            ["name": name, "path": path == "." ? name : path + "/" + name, "type": type, "size_bytes": size]
        }
        return ["entries": rows, "has_more": end < entries.count, "next_offset": end, "total": entries.count]
    }

    func read(_ path: String, offset: Int, revision: String?, binary: Bool) throws -> Object {
        if singleFile {
            try checkSinglePath(path)
            return try coordinateRead { fd in
                try self.readOpened(fd, path:path, offset:offset, revision:revision, binary:binary)
            }
        }
        let fd = try openRelative(path, directory: false)
        defer { Darwin.close(fd) }
        return try readOpened(fd, path:path, offset:offset, revision:revision, binary:binary)
    }

    private func readOpened(_ fd: Int32, path: String, offset: Int, revision: String?, binary: Bool) throws -> Object {
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw Self.failure("无法读取文件信息") }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { throw DockError("只开放普通文件") }
        let rev = Self.revision(st)
        guard (offset == 0 && revision == nil) || revision == rev else {
            throw DockError("文件已变动或缺少续读版本，请从头读取")
        }
        guard offset >= 0, offset <= st.st_size else { throw DockError("文件偏移超出范围") }
        var data = Data(count: min(Self.chunk, Int(st.st_size) - offset))
        if !data.isEmpty {
            let n = data.withUnsafeMutableBytes { buf in pread(fd, buf.baseAddress, buf.count, off_t(offset)) }
            guard n >= 0 else { throw Self.failure("文件读取失败") }
            guard n == data.count else { throw DockError("文件读取不完整") }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_nlink == 1, Self.revision(after) == rev else {
            throw DockError("读取期间文件发生变化")
        }
        var content: String
        if binary { content = data.base64EncodedString() }
        else {
            if offset + data.count < st.st_size {
                for _ in 0..<3 where String(data: data, encoding: .utf8) == nil { data.removeLast() }
            }
            guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                throw DockError("无法按 UTF-8 读取，请使用 base64 编码或检查偏移")
            }
            content = text
        }
        let next = offset + data.count
        return ["path": path, "content": content, "encoding": binary ? "base64" : "utf-8",
                "source_revision": rev, "next_offset": next, "has_more": next < st.st_size, "size_bytes": st.st_size]
    }
}
