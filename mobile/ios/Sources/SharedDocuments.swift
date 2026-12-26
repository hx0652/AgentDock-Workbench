import Foundation
import Darwin

/// 不持久化在线状态或编辑授权，只记住用户主动选过的文件或目录。
enum FolderGrant {
    static let preference = "AgentDock.iOS.SharedDirectory"

    // 自己文稿中的子目录已有沙盒权限，系统未必会返回额外的安全作用域。
    private static func localDirectory(_ url: URL) throws -> Bool {
        guard url.isFileURL else { return false }
        let home = try SharedDocuments.local().root.resolvingSymlinksInPath().pathComponents
        let path = url.resolvingSymlinksInPath().pathComponents
        return path.count >= home.count && path.starts(with:home)
    }
    // 默认共享本机文稿，只有用户明确授权其他位置时才改用已保存的书签。
    // 原授权失效时保持关闭，避免将另一个目录意外暴露给设备。
    static func open(selected: URL?, unavailable: Bool, originals: OriginalStore?, singleFile: Bool = false) throws -> NodeFiles {
        guard !unavailable, !singleFile || selected != nil else { throw DockError("文件授权已失效，请检查文件访问权限。") }
        if let selected {
            return try NodeFiles(folder:selected, picked:!localDirectory(selected), writable:originals, singleFile:singleFile)
        }
        return try NodeFiles(folder:SharedDocuments.local().root, picked:false, writable:originals)
    }

    static func bookmark(_ url: URL, singleFile: Bool = false) throws -> Data {
        guard url.isFileURL else { throw DockError("请选择「文件」中的目录。") }
        let scoped = try !localDirectory(url)
        guard !scoped || url.startAccessingSecurityScopedResource() else {
            throw DockError("提供方未授予访问权。请选具体的文件夹或已经下载的原文件。")
        }
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let keys = try url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey,.isRegularFileKey])
        guard keys.isSymbolicLink != true, (singleFile ? keys.isRegularFile : keys.isDirectory) == true else {
            throw DockError(singleFile ? "请选择单个普通文件。" : "请选择普通文件夹。")
        }
        return try url.bookmarkData(options:.minimalBookmark,includingResourceValuesForKeys:nil,relativeTo:nil)
    }

    struct Selection: Sendable {
        let url: URL
        let data: Data
        let singleFile: Bool
        var storedValue: Any {
            if singleFile { return ["single":data] }
            return data
        }

        static func restore(_ value: Any) throws -> Selection {
            if let data = value as? Data {
                return Selection(url:try FolderGrant.resolve(data),data:data,singleFile:false)
            }
            guard let record = value as? [String:Data], let data = record["single"] else {
                throw DockError("保存的位置数据不可用，请重新选择。")
            }
            return Selection(url:try FolderGrant.resolve(data),data:data,singleFile:true)
        }
    }

    static func validate(_ url: URL, singleFile: Bool) throws -> Selection {
        let data = try bookmark(url,singleFile:singleFile)
        return try checkBookmark(data,singleFile:singleFile)
    }

    // 拖放或粘贴的提供方有时只交付一个临时副本，绝不能将其显示为原件。
    static func transferred(_ url: URL, inPlace: Bool) throws -> Selection {
        guard inPlace, url.isFileURL else {
            throw DockError("来源没有交付原位置。未导入副本，也没有更改原授权。")
        }
        let coordinator = NSFileCoordinator(filePresenter:nil)
        var error: NSError?
        var result: Result<(Data,Bool),Error>?
        coordinator.coordinate(readingItemAt:url,options:[],error:&error) { current in
            result = Result {
                guard current.standardizedFileURL == url.standardizedFileURL else {
                    throw DockError("文件提供方返回了另一个位置，请重新选择。")
                }
                let scoped = current.startAccessingSecurityScopedResource()
                defer { if scoped { current.stopAccessingSecurityScopedResource() } }
                let keys = try current.resourceValues(forKeys:[.isDirectoryKey,.isRegularFileKey,.isSymbolicLinkKey])
                guard keys.isSymbolicLink == false, keys.isDirectory == true || keys.isRegularFile == true else {
                    throw DockError("请选择一个文件夹或普通文件。")
                }
                let single = keys.isRegularFile == true
                return (try bookmark(current,singleFile:single),single)
            }
        }
        if let error { throw error }
        guard let result else { throw DockError("文件提供方没有响应原址访问请求。") }
        let (data,single) = try result.get()
        return try checkBookmark(data,singleFile:single)
    }

    private static func checkBookmark(_ data: Data, singleFile: Bool) throws -> Selection {
        let saved = try resolve(data)
        let reopened = try open(selected:saved,unavailable:false,originals:nil,singleFile:singleFile)
        if singleFile {
            _ = try reopened.list(".",offset:0)
        } else {
            let fd = try reopened.openRelative(".",directory:true)
            Darwin.close(fd)
        }
        return Selection(url:saved,data:data,singleFile:singleFile)
    }

    static func resolve(_ bookmark: Data) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData:bookmark,bookmarkDataIsStale:&stale)
        guard !stale, url.isFileURL else { throw DockError("保存的文件授权已失效，请重新选择。") }
        return url
    }
}

// openInPlace 只能来自系统交接上下文。收到 URL 本身不代表允许访问原位置。
struct IncomingDocument: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let openInPlace: Bool

    func inspect() throws -> Original {
        guard openInPlace else { throw DockError("来源只发送了副本，没有开放原位置。") }
        guard url.isFileURL else { throw DockError("需要一个文件地址。") }
        let path = url.resolvingSymlinksInPath().pathComponents
        guard !(try NodeFiles.documentLocation(url)).inbox,
              !path.starts(with:FileManager.default.temporaryDirectory.resolvingSymlinksInPath().pathComponents) else {
            throw DockError("iOS 交付的是临时文件，无法确认原位置。")
        }
        try Task.checkCancellation()
        let source = try FolderGrant.open(selected:url,unavailable:false,originals:nil,singleFile:true)
        let identity = try ShareRoot(files:source)
        let grant = try FolderGrant.validate(url,singleFile:true)
        let original = Original(document:self, bookmark:grant.data, identity:identity)
        _ = try original.confirmed()
        return original
    }

    struct Original: Sendable {
        let document: IncomingDocument
        let bookmark: Data
        let identity: ShareRoot

        static let changed = DockError("文件位置或原件已变动，请从来源重新打开。")

        // 同名文件原子替换后，iOS 可能无法解析指向旧文件项的书签。
        // 先核对最初 URL 的文件身份，再独立验证书签，两个位置都必须指向原件。
        func confirmed() throws -> FolderGrant.Selection {
            try Task.checkCancellation()
            let current = try FolderGrant.open(selected:document.url,unavailable:false,originals:nil,singleFile:true)
            guard try ShareRoot(files:current) == identity else { throw Self.changed }
            let saved = try FolderGrant.Selection.restore(["single":bookmark])
            let files = try FolderGrant.open(selected:saved.url,unavailable:false,originals:nil,singleFile:true)
            guard saved.singleFile, try ShareRoot(files:files) == identity,
                  saved.url.resolvingSymlinksInPath().path == document.url.resolvingSymlinksInPath().path else {
                throw Self.changed
            }
            return saved
        }
    }
}

struct SharedDocuments: Sendable {
    let root: URL

    static func local() throws -> SharedDocuments {
        let target = try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        return SharedDocuments(root:target)
    }

    // 已有文件不覆盖。用户可导入其他 App 导出的配置副本，无需授予整个目录权限。
    func importFile(_ source: URL) throws -> URL {
        guard source.isFileURL else { throw DockError("只支持导入本地文件或文件提供方送来的文件。") }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let name = source.lastPathComponent
        guard try NodeFiles.components(name).count == 1 else { throw DockError("文件名无效。") }
        let destination = root.appendingPathComponent(name,isDirectory:false)
        let coordinator = NSFileCoordinator(filePresenter:nil)
        var failure: NSError?
        var imported: Result<URL,Error>?
        coordinator.coordinate(readingItemAt:source,options:[],error:&failure) { readable in
            imported = Result {
                try Task.checkCancellation()
                let fd = Darwin.open(readable.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw NodeFiles.failure("无法打开需要导入的文件") }
                defer { Darwin.close(fd) }
                var st = stat(), after = stat()
                guard fstat(fd,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
                      st.st_size >= 0, st.st_size <= 16 * 1024 * 1024 else {
                    throw DockError("请导入 16 MiB 以内的普通文件。更大的文件可从「文件」拷贝到 AgentDock。")
                }
                if readable.standardizedFileURL == destination.standardizedFileURL { return destination }
                var contents = Data(count:Int(st.st_size))
                if !contents.isEmpty {
                    let count = contents.withUnsafeMutableBytes { pread(fd,$0.baseAddress,$0.count,0) }
                    guard count == contents.count else { throw DockError("导入未能完整读取文件。") }
                }
                guard fstat(fd,&after) == 0, NodeFiles.revision(st) == NodeFiles.revision(after) else {
                    throw DockError("读取期间原文件已变动，请核对后重新导入。")
                }
                try Task.checkCancellation()
                do {
                    try contents.write(to:destination,options:.withoutOverwriting)
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    throw DockError("AgentDock 已有同名文件。请先更名，原有文件未覆盖。")
                }
                guard try Data(contentsOf:destination) == contents else { throw DockError("副本核对失败，请在「文件」检查导入结果。") }
                return destination
            }
        }
        if let failure { throw failure }
        guard let imported else { throw DockError("文件提供方没有返回文件。") }
        return try imported.get()
    }

    func exportedFiles() throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey,.isSymbolicLinkKey,.linkCountKey]
        let items = try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:Array(keys),options:.skipsHiddenFiles)
        return try items.filter { url in
            try Task.checkCancellation()
            let v = try url.resourceValues(forKeys:keys)
            return v.isRegularFile == true && v.isSymbolicLink == false && v.linkCount == 1
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

// 连接恢复只能访问原目录。系统更换了目录、凭据失效、TLS 或协议出错时要求用户处理。
struct ShareRoot: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(files: NodeFiles) throws {
        var identity = stat()
        guard fstat(files.root,&identity) == 0 else { throw NodeFiles.failure("无法确认共享目录") }
        device = identity.st_dev
        inode = identity.st_ino
    }

    static func isTransportFailure(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSURLErrorDomain {
            return [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                    NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorCannotConnectToHost,
                    NSURLErrorDataNotAllowed].contains(e.code)
        }
        if e.domain == NSPOSIXErrorDomain {
            return [ECONNRESET,ENOTCONN,ETIMEDOUT,ENETDOWN,ENETUNREACH,EPIPE,ECONNABORTED,ECONNREFUSED].contains(Int32(e.code))
        }
        return false
    }
}
