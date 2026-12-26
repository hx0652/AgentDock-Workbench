import Foundation

/// 只接受 launchctl print 返回的目标作业顶层字段。缺字段、重复字段、未知格式均不能触发重绑。
enum UpdateAgentRecovery {
    enum Status: Equatable {
        case running(UUID)
        case stale(UUID)
        case unknown

        var isStale: Bool {
            if case .stale = self { return true }
            return false
        }
    }

    static func inspect(_ text: String, target: String, version: String) -> Status {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == Substring(target + " = {"), lines.contains("}"), !version.isEmpty else { return .unknown }
        let names: Set<String> = ["parent bundle identifier", "parent bundle version", "program identifier",
                                  "BTM uuid", "pid", "state", "job state", "last exit code", "properties"]
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            if line == "}" { break }
            guard line.hasPrefix("\t"), !line.hasPrefix("\t\t"),
                  let delimiter = line.range(of: " = ") else { continue }
            let name = String(line[line.index(after: line.startIndex)..<delimiter.lowerBound])
            guard names.contains(name) else { continue }
            guard fields[name] == nil else { return .unknown }
            fields[name] = String(line[delimiter.upperBound...])
        }
        guard fields["parent bundle identifier"] == "com.uvwt.agentdock",
              fields["parent bundle version"] == version,
              fields["program identifier"] == "Contents/Helpers/agentdock (mode: 2)",
              let rawID = fields["BTM uuid"], let id = UUID(uuidString: rawID) else { return .unknown }
        if let rawPID = fields["pid"] {
            guard let pid = Int32(rawPID), pid > 1, fields["state"] == "running",
                  fields["job state"] == "running" else { return .unknown }
            return .running(id)
        }
        guard fields["state"] == "spawn scheduled",
              fields["job state"] == "spawn failed",
              fields["last exit code"] == "78: EX_CONFIG",
              let flags = fields["properties"]?.components(separatedBy: " | "),
              flags.contains("has LWCR"), flags.contains("needs LWCR update") else { return .unknown }
        return .stale(id)
    }

    // 初次读到失败和实际操作前必须仍是同一份旧登记。健康的另一个作业不参与。
    static func eligible(_ before: Status, _ current: Status, allowed: Bool) -> Bool {
        guard allowed, case .stale(let id) = before else { return false }
        return current == .stale(id)
    }

    static func restored(_ before: Status, _ current: Status) -> Bool {
        guard case .stale(let old) = before, case .running(let new) = current else { return false }
        return old != new
    }
}
