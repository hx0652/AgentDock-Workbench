import Foundation

// 备份置于应用私有目录。共享目录里没有备份文件，也没有读取备份的远程工具。
struct OriginalStore: Sendable {
    let directory: URL

    static func local() throws -> OriginalStore {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        return OriginalStore(directory: base.appendingPathComponent("AgentDockOriginals", isDirectory: true))
    }

    // 每个共享根和相对路径保留最近一次覆盖前的原件。绝不使用远端提供的绝对路径。
    func save(_ bytes: Data, scope: String, path: String) throws {
        let parts = try NodeFiles.components(path)
        guard let leaf = parts.last else { throw DockError("缺少原件文件名") }
        let key = String(digest(Data((scope + "\n" + path).utf8)).dropFirst("sha256:".count))
        var parent = directory.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try parent.setResourceValues(flags)
        let destination = parent.appendingPathComponent(leaf, isDirectory: false)
        #if os(iOS)
        try bytes.write(to: destination, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: destination, options: .atomic)
        #endif
        guard try Data(contentsOf: destination) == bytes else { throw DockError("原件备份核对失败，已中止修改") }
    }

    struct Entry: Identifiable {
        let url: URL
        let date: Date
        var id: URL { url }
    }

    func entries() throws -> [Entry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [] }
        let parents = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var result = [Entry]()
        for parent in parents {
            try Task.checkCancellation()
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .isSymbolicLinkKey]
            for file in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles) {
                let values = try file.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let date = values.contentModificationDate else { throw DockError("无法识别备份项") }
                result.append(Entry(url:file, date:date))
            }
        }
        return result.sorted { $0.date > $1.date }
    }
}
