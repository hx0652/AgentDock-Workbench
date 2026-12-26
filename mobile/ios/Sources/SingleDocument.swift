import Foundation
import Darwin

// 单文件模式只持有用户点选的 URL 和文件描述符。远程名称只作比对，绝不拼接父目录。
extension NodeFiles {
    func checkSinglePath(_ path: String) throws {
        guard singleFile, path.utf8.elementsEqual(folder.lastPathComponent.utf8) else {
            throw DockError("只能访问已授权的原文件。请先列举 . 获取准确文件名。")
        }
    }

    private func verifySingle(_ current: URL) throws -> stat {
        var opened = stat(), named = stat()
        guard singleFile, current.standardizedFileURL == folder.standardizedFileURL,
              fstat(root,&opened) == 0, lstat(current.path,&named) == 0,
              named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1,
              named.st_dev == opened.st_dev, named.st_ino == opened.st_ino else {
            throw DockError("授权的文件已移动或被替换，请重新确认原文件。")
        }
        return named
    }

    func coordinateRead(_ body: (Int32) throws -> Object) throws -> Object {
        writeLock.lock()
        defer { writeLock.unlock() }
        try Task.checkCancellation()
        let coordinator = NSFileCoordinator(filePresenter:nil)
        var failure: NSError?
        var answer: Result<Object,Error>?
        coordinator.coordinate(readingItemAt:folder, options:[], error:&failure) { current in
            answer = Result {
                let before = try self.verifySingle(current)
                let result = try body(self.root)
                let after = try self.verifySingle(current)
                guard Self.revision(before) == Self.revision(after) else { throw DockError("读取期间文件发生变化") }
                return result
            }
        }
        if let failure { throw failure }
        guard let answer else { throw DockError("文件提供方未返回原文件。") }
        return try answer.get()
    }

    // 已持有 writeLock。保留版本检查、原件备份、撤销检查和提交后回读。
    func editSingle(_ path: String, change: FileEdit, store: OriginalStore) throws -> Object {
        try checkSinglePath(path)
        guard let expected = change.expected else { throw DockError("单文件授权不允许新建文件") }
        let coordinator = NSFileCoordinator(filePresenter:nil)
        var failure: NSError?
        var outcome: Result<Object,Error>?
        coordinator.coordinate(writingItemAt:folder, options:.forReplacing, error:&failure) { current in
            outcome = Result {
                try Task.checkCancellation()
                let original = try self.verifySingle(current)
                guard original.st_mode & 0o222 != 0 else { throw DockError("文件只读，无法修改") }
                let (data, state) = try self.snapshotOpened(self.root)
                guard Self.revision(state) == expected else { throw DockError("文件版本已变化，请重新读取并核对") }
                let next = try change.edited(data)
                try store.save(data, scope:digest(Data(self.folder.absoluteString.utf8)), path:path)
                try self.commit {
                    guard try Self.revision(self.verifySingle(current)) == expected else {
                        throw DockError("备份期间文件已变动，未写入")
                    }
                    // 仅允许文件提供方接受的原子替换。失败时不改成截断原件。
                    try next.write(to:current, options:.atomic)
                }
                do {
                    let fd = Darwin.open(current.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                    guard fd >= 0 else { throw Self.failure("重新打开失败") }
                    defer { Darwin.close(fd) }
                    let (saved, state) = try self.snapshotOpened(fd)
                    guard saved == next, dup2(fd,self.root) == self.root,
                          fcntl(self.root, F_SETFD, FD_CLOEXEC) == 0,
                          try Self.revision(self.verifySingle(current)) == Self.revision(state) else {
                        throw DockError("回读文件或文件身份不一致")
                    }
                    return ["path":path, "source_revision":Self.revision(state), "size_bytes":saved.count,
                            "created":false, "backed_up":true, "verified":true, "sha256":digest(saved)]
                } catch {
                    throw DockError("已提交但回读失败，请检查原件，勿重复写入。 " + error.localizedDescription)
                }
            }
        }
        if let failure { throw failure }
        guard let outcome else { throw DockError("提供方未执行写入。请确认该位置支持修改原文件。") }
        return try outcome.get()
    }
}
