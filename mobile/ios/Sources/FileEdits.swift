import Foundation
import Darwin

enum FileEdit {
    case create(Data)
    case replace(Data, String)
    case patch(Data, Data, String)

    static let maxUpload = 256 * 1024
    static let maxDocument = 1024 * 1024

    init(tool: String, args: Object) throws {
        func revision() throws -> String {
            guard let value = args["source_revision"] as? String, value.utf8.count == 71,
                  value.hasPrefix("sha256:") else { throw DockError("请先读取文件并附上 source_revision") }
            return value
        }
        switch tool {
        case "ios_write_file":
            guard let content = args["content"] as? String, !content.isEmpty,
                  let mode = args["mode"] as? String else { throw DockError("请提供非空内容和写入模式") }
            let bytes: Data
            if args["encoding"] == nil || args["encoding"] as? String == "utf-8" {
                guard !content.utf8.contains(0) else { throw DockError("二进制文件请使用 base64") }
                bytes = Data(content.utf8)
            } else if args["encoding"] as? String == "base64", let data = Data(base64Encoded: content),
                      data.base64EncodedString() == content {
                bytes = data
            } else { throw DockError("编码无效，需为 UTF-8 或标准 base64") }
            guard !bytes.isEmpty, bytes.count <= Self.maxUpload else { throw DockError("单次写入需为 1 至 262144 字节") }
            switch mode {
            case "create":
                guard args["source_revision"] == nil else { throw DockError("新建时不接受已有版本") }
                self = .create(bytes)
            case "replace": self = .replace(bytes, try revision())
            default: throw DockError("mode 仅允许 create 或 replace")
            }
        case "ios_apply_patch":
            guard let old = args["old_text"] as? String, let new = args["new_text"] as? String,
                  !old.isEmpty, !old.utf8.contains(0), !new.utf8.contains(0),
                  old.utf8.count <= Self.maxUpload, new.utf8.count <= Self.maxUpload else {
                throw DockError("请提供唯一匹配的原文与替换文本，每段最多 256 KiB")
            }
            self = .patch(Data(old.utf8), Data(new.utf8), try revision())
        default: throw DockError("未知写入操作")
        }
    }

    var expected: String? {
        switch self {
        case .create: return nil
        case .replace(_, let revision), .patch(_, _, let revision): return revision
        }
    }

    func edited(_ original: Data?) throws -> Data {
        let bytes: Data
        switch self {
        case .create(let data):
            guard original == nil else { throw DockError("文件已存在，拒绝覆盖") }
            bytes = data
        case .replace(let data, _):
            guard original != nil else { throw DockError("待修改的文件不存在") }
            bytes = data
        case .patch(let old, let new, _):
            guard var source = original, !source.contains(0), String(data: source, encoding: .utf8) != nil else {
                throw DockError("局部修改仅支持有效的 UTF-8 文本")
            }
            guard let match = source.range(of: old) else { throw DockError("未匹配到原文，请重新读取") }
            let rest = (match.lowerBound + 1)..<source.endIndex
            guard source.range(of: old, options: [], in: rest) == nil else {
                throw DockError("原文不唯一，请增加上下文")
            }
            source.replaceSubrange(match, with: new)
            bytes = source
        }
        guard !bytes.isEmpty, bytes.count <= Self.maxDocument else {
            throw DockError("不允许清空文件，修改后文件不能超过 1 MiB")
        }
        guard bytes != original else { throw DockError("内容未变化") }
        return bytes
    }
}

extension NodeFiles {
    // 只有持有本次读写授权的连接能进入。串行化同一连接的写入，避免并发丢失更新。
    func edit(_ path: String, change: FileEdit) throws -> Object {
        guard let originals, canWrite else { throw DockError("本次共享未授权写入") }
        let parts = try Self.components(path)
        guard let leaf = parts.last else { throw DockError("缺少文件名") }
        let parent = parts.count == 1 ? "." : parts.dropLast().joined(separator: "/")
        writeLock.lock()
        defer { writeLock.unlock() }
        try Task.checkCancellation()
        guard canWrite else { throw DockError("共享已关闭") }
        if singleFile { return try editSingle(path,change:change,store:originals) }
        try checkInbox(parts)
        let dir = try openRelative(parent, directory: true)
        defer { Darwin.close(dir) }
        let url = parts.reduce(folder) { $0.appendingPathComponent($1, isDirectory: false) }
        // WQFiles 增强位置：写前先申请父目录与目标文件的沙盒扩展。
        if enhanced != nil {
            ensureGranted(parent == "." ? leaf : parent + "/" + leaf)
            ensureGranted(parent)
        }
        try verifyTarget(dir, leaf: leaf, expected: change.expected)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var outcome: Result<Object, Error>?
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { current in
            outcome = Result {
                guard current.standardizedFileURL == url.standardizedFileURL else {
                    throw DockError("文件提供方改变了目标路径，请重新选择")
                }
                try self.verifyParent(dir, relative: parent)
                return try self.writeCoordinated(dir: dir, parent: parent, leaf: leaf,
                                                 path: path, change: change, store: originals)
            }
        }
        if let error = coordinationError { throw DockError("文件协调失败 · " + error.localizedDescription) }
        guard let outcome else { throw DockError("文件提供方没有执行写入") }
        return try outcome.get()
    }

    private func verifyParent(_ fd: Int32, relative: String) throws {
        let checked = try openRelative(relative, directory: true)
        defer { Darwin.close(checked) }
        var before = stat(), after = stat(), base = stat(), rootNow = stat()
        guard fstat(fd, &before) == 0, fstat(checked, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              fstat(root, &base) == 0, lstat(folder.path, &rootNow) == 0,
              base.st_dev == rootNow.st_dev, base.st_ino == rootNow.st_ino else {
            throw DockError("共享目录已变化，请停止后重新选择")
        }
    }

    private func verifyTarget(_ dir: Int32, leaf: String, expected: String?) throws {
        var st = stat()
        if fstatat(dir, leaf, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT && expected == nil { return }
            throw Self.failure("无法检查写入目标")
        }
        guard let expected else { throw DockError("目标已存在，不能使用新建模式") }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_mode & 0o222 != 0 else {
            throw DockError("只允许修改可写的普通文件，不允许链接或目录")
        }
        guard Self.revision(st) == expected else { throw DockError("文件版本已变化，请重新读取并核对") }
    }

    private func snapshot(_ dir: Int32, _ leaf: String, _ path: String) throws -> (Data, stat) {
        var fd = openat(dir, leaf, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, enhanced != nil, errno == EPERM || errno == EACCES {
            ensureGranted(path)
            fd = openat(dir, leaf, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { throw Self.failure("无法读取待核对文件") }
        defer { Darwin.close(fd) }
        return try snapshotOpened(fd)
    }

    func snapshotOpened(_ fd: Int32) throws -> (Data, stat) {
        var st = stat(), after = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              st.st_size >= 0, st.st_size <= FileEdit.maxDocument else {
            throw DockError("仅支持不超过 1 MiB 的普通文件")
        }
        var data = Data(count: Int(st.st_size))
        if !data.isEmpty {
            let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
            guard count == data.count else { throw DockError("文件未完整读取") }
        }
        guard fstat(fd, &after) == 0, after.st_nlink == 1, Self.revision(st) == Self.revision(after) else {
            throw DockError("核对时文件已变动")
        }
        return (data, st)
    }

    private func writeCoordinated(dir: Int32, parent: String, leaf: String, path: String,
                                  change: FileEdit, store: OriginalStore) throws -> Object {
        try Task.checkCancellation()
        guard canWrite else { throw DockError("共享已关闭") }
        try verifyTarget(dir, leaf: leaf, expected: change.expected)
        var before: Data?
        var mode: mode_t = 0o600
        if let expected = change.expected {
            let (bytes, st) = try snapshot(dir, leaf, path)
            guard Self.revision(st) == expected else { throw DockError("原文件已变动") }
            before = bytes
            mode = st.st_mode & 0o777
        }
        let next = try change.edited(before)
        let temporary = ".agentdock-" + UUID().uuidString
        var fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd < 0, let enhanced, errno == EPERM || errno == EACCES {
            ensureGranted(parent)
            _ = enhanced.grant(folder.appendingPathComponent(parent, isDirectory: true).path)
            fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else { throw Self.failure("无法创建临时文件") }
        defer { Darwin.close(fd) }
        do {
            let written = next.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard written >= 0 else { throw Self.failure("写入暂存文件失败") }
            guard written == next.count else { throw DockError("暂存写入不完整") }
            guard fchmod(fd, mode) == 0, fsync(fd) == 0 else { throw Self.failure("无法同步暂存文件") }
            try Task.checkCancellation()
            if let before {
                var base = stat()
                guard fstat(root, &base) == 0 else { throw Self.failure("共享目录不可用") }
                try store.save(before, scope: "\(base.st_dev)-\(base.st_ino)", path: path)
            }
            try verifyParent(dir, relative: parent)
            try verifyTarget(dir, leaf: leaf, expected: change.expected)
            var work = stat(), staged = stat()
            guard fstat(fd, &work) == 0, work.st_nlink == 1,
                  fstatat(dir, temporary, &staged, AT_SYMLINK_NOFOLLOW) == 0,
                  work.st_ino == staged.st_ino, work.st_dev == staged.st_dev else {
                throw DockError("暂存文件发生变化")
            }
            try commit {
                // 新建使用独占改名，绝不覆盖并发创建的文件。更新始终使用同一目录内的原子替换。
                var status: Int32
                if before == nil {
                    status = renameatx_np(dir, temporary, dir, leaf, UInt32(RENAME_EXCL))
                } else {
                    status = renameat(dir, temporary, dir, leaf)
                }
                if status != 0, let enhanced, errno == EPERM || errno == EACCES {
                    // WQFiles 增强位置：改名被拒绝时再申请目标目录，然后只重试一次。
                    ensureGranted(parent)
                    _ = enhanced.grant(folder.appendingPathComponent(parent, isDirectory: true).path)
                    status = before == nil
                        ? renameatx_np(dir, temporary, dir, leaf, UInt32(RENAME_EXCL))
                        : renameat(dir, temporary, dir, leaf)
                }
                guard status == 0 else { throw Self.failure("无法提交修改") }
            }
        } catch {
            // 仅移除本次由 O_EXCL 创建且身份未变的私有暂存项。
            var mine = stat(), found = stat()
            guard fstat(fd, &mine) == 0, fstatat(dir, temporary, &found, AT_SYMLINK_NOFOLLOW) == 0,
                  mine.st_ino == found.st_ino, mine.st_dev == found.st_dev,
                  unlinkat(dir, temporary, 0) == 0 else {
                throw DockError(error.localizedDescription + "。无法确认暂存文件清理结果")
            }
            throw error
        }
        do {
            let (saved, st) = try snapshot(dir, leaf, path)
            guard saved == next else { throw DockError("回读内容不一致") }
            return ["path":path, "source_revision":Self.revision(st), "size_bytes":saved.count,
                    "created":before == nil, "backed_up":before != nil, "verified":true, "sha256":digest(saved)]
        } catch {
            throw DockError("写入已提交但核对失败，请重新读取，勿直接重试。 " + error.localizedDescription)
        }
    }
}
