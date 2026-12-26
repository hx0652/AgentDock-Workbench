import Darwin
import Foundation

struct DesktopUpdateServiceState: Codable, Equatable {
    static let schemaVersion = 1

    let schemaVersion: Int
    let coreEnabled: Bool
    let tunnelEnabled: Bool
    private(set) var rebindAttempted: Bool?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case coreEnabled = "core_enabled"
        case tunnelEnabled = "tunnel_enabled"
        case rebindAttempted = "stale_rebind_attempted"
    }

    init(coreEnabled: Bool, tunnelEnabled: Bool) {
        schemaVersion = Self.schemaVersion
        self.coreEnabled = coreEnabled
        self.tunnelEnabled = tunnelEnabled
    }

    static func load(from path: URL) throws -> DesktopUpdateServiceState? {
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        let data = try Data(contentsOf: path)
        let state = try JSONDecoder().decode(DesktopUpdateServiceState.self, from: data)
        guard state.schemaVersion == Self.schemaVersion else {
            throw ValidationError(L10n.text("The AgentDock update service state version is not supported."))
        }
        return state
    }

    // 手动换包时仅接受当前用户私有的普通文件。只读同一描述符，避免检查后被换成链接。
    static func loadForManualRestore(from path: URL) throws -> DesktopUpdateServiceState {
        let fd = Darwin.open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd) }
        return try decodePrivateState(fd: fd)
    }

    private static func decodePrivateState(fd: Int32) throws -> DesktopUpdateServiceState {
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard (metadata.st_mode & S_IFMT) == S_IFREG, metadata.st_uid == getuid(),
              metadata.st_mode & 0o077 == 0, metadata.st_nlink == 1,
              metadata.st_size > 0, metadata.st_size <= 4096,
              let data = try file.read(upToCount: 4097), data.count == Int(metadata.st_size) else {
            throw ValidationError(L10n.text("AgentDock update is missing background service recovery state."))
        }
        let state = try JSONDecoder().decode(Self.self, from: data)
        guard state.schemaVersion == schemaVersion else {
            throw ValidationError(L10n.text("The AgentDock update service state version is not supported."))
        }
        return state
    }

    // 快照随本次更新创建和消费。在注销前原子记录尝试，GUI 异常退出也不允许第二轮。
    func claimRebind(at path: URL) throws -> Bool {
        guard rebindAttempted != true else { return false }
        let fd = Darwin.open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EXLOCK)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd) }
        guard try Self.decodePrivateState(fd: fd) == self else { return false }
        var marked = self
        marked.rebindAttempted = true
        try marked.write(to: path)
        return true
    }

    func write(to path: URL) throws {
        let fileManager = FileManager.default
        let directory = path.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        var data = try JSONEncoder().encode(self)
        data.append(0x0a)
        let temporary = directory.appendingPathComponent(".\(path.lastPathComponent).tmp.\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: temporary) }
        guard fileManager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw ValidationError(L10n.text("Unable to create AgentDock update service state."))
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if Darwin.rename(temporary.path, path.path) != 0 {
            throw ValidationError(L10n.format(
                "Unable to save AgentDock update service state: %@",
                String(cString: strerror(errno))
            ))
        }
    }

    static func remove(at path: URL) {
        try? FileManager.default.removeItem(at: path)
    }
}
