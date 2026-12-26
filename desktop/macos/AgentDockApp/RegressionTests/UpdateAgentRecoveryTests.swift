import Foundation
import XCTest
@testable import WorkbenchKit

final class UpdateAgentRecoveryTests: XCTestCase {
    private let target = "gui/501/com.uvwt.agentdock.core"
    private let version = "1.1.12"

    // 来自 macOS 26 实际失败作业的字段结构。仅保留判定所需字段，登记编号每次生成。
    private func failed(_ id: UUID) -> String {
        """
        \(target) = {
        \tstate = spawn scheduled
        \tprogram identifier = Contents/Helpers/agentdock (mode: 2)
        \tparent bundle identifier = com.uvwt.agentdock
        \tparent bundle version = \(version)
        \tBTM uuid = \(id.uuidString)
        \tlast exit code = 78: EX_CONFIG
        \tjob state = spawn failed
        \tproperties = partial import | keepalive | runatload | resolve program | needs LWCR update | has LWCR
        }
        """
    }

    private func inspect(_ text: String) -> UpdateAgentRecovery.Status {
        UpdateAgentRecovery.inspect(text, target: target, version: version)
    }

    func testOnlyConfirmedStaleRegistrationCanBeRebound() {
        let old = UUID(), new = UUID()
        let original = failed(old)
        let before = inspect(original)
        XCTAssertEqual(before, .stale(old))
        XCTAssertTrue(UpdateAgentRecovery.eligible(before, inspect(original), allowed: true))
        XCTAssertFalse(UpdateAgentRecovery.eligible(before, inspect(original), allowed: false))
        XCTAssertFalse(UpdateAgentRecovery.eligible(before, inspect(failed(new)), allowed: true))
        XCTAssertFalse(UpdateAgentRecovery.eligible(.unknown, .unknown, allowed: true))
        let tunnel = target.replacingOccurrences(of: ".core", with: ".tunnel")
        XCTAssertEqual(UpdateAgentRecovery.inspect(original.replacingOccurrences(of: target, with: tunnel),
                                                    target: tunnel, version: version), .stale(old))
        let running = failed(new)
            .replacingOccurrences(of: "spawn scheduled", with: "running")
            .replacingOccurrences(of: "spawn failed", with: "running")
            .replacingOccurrences(of: "needs LWCR update | ", with: "")
            .replacingOccurrences(of: "last exit code = 78: EX_CONFIG", with: "pid = 42\n\tlast exit code = (never exited)")
        let healthy = inspect(running)
        XCTAssertEqual(healthy, .running(new))
        XCTAssertFalse(UpdateAgentRecovery.eligible(before, healthy, allowed: true))
        XCTAssertTrue(UpdateAgentRecovery.restored(before, healthy))
        XCTAssertFalse(UpdateAgentRecovery.restored(before, .running(old)))
        XCTAssertFalse(UpdateAgentRecovery.restored(before, .stale(new)))
        XCTAssertFalse(UpdateAgentRecovery.restored(before, .unknown))
    }

    func testNormalFailuresAndAmbiguousJobOutputAreNotStale() {
        let id = UUID()
        for (field, replacement) in [
            ("needs LWCR update | ", ""), (" | has LWCR", ""),
            ("spawn scheduled", "running"), ("spawn failed", "waiting"),
            ("78: EX_CONFIG", "1"), ("78: EX_CONFIG", "78: EX_CONFIG\n\tpid = 98"),
            ("78: EX_CONFIG", "78: EX_CONFIG\n\tpid = invalid"),
            ("78: EX_CONFIG", "78: EX_CONFIG\n\tlast exit code = 78: EX_CONFIG"),
            ("parent bundle identifier = com.uvwt.agentdock", "parent bundle identifier = other"),
            ("Contents/Helpers/agentdock", "Contents/Helpers/other"), ("1.1.12", "1.1.11"),
            ("\tproperties =", "\t\tproperties ="), (id.uuidString, "unknown"),
            (target, "gui/501/com.uvwt.agentdock.tunnel"), ("\n}", "")
        ] {
            let modified = failed(id).replacingOccurrences(of: field, with: replacement)
            XCTAssertEqual(inspect(modified), .unknown, field)
        }
    }

    func testOneDurableClaimForTheWholeUpdateIncludingAfterReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = dir.appendingPathComponent("update-services.json")
        let snapshot = DesktopUpdateServiceState(coreEnabled: true, tunnelEnabled: false)
        try snapshot.write(to: url)
        defer { try? FileManager.default.removeItem(at: dir) }
        let unrelated = DesktopUpdateServiceState(coreEnabled: true, tunnelEnabled: true)
        XCTAssertFalse(try unrelated.claimRebind(at: url))
        XCTAssertTrue(try snapshot.claimRebind(at: url))
        XCTAssertFalse(try snapshot.claimRebind(at: url))
        let reopened = try DesktopUpdateServiceState.loadForManualRestore(from: url)
        XCTAssertTrue(reopened.coreEnabled)
        XCTAssertFalse(reopened.tunnelEnabled)
        XCTAssertEqual(reopened.rebindAttempted, true)
        XCTAssertFalse(try reopened.claimRebind(at: url))
        XCTAssertEqual(try DesktopUpdateServiceState.load(from: url), reopened)
    }

    func testUntrustedSnapshotsCannotClaimAutomaticRecovery() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = dir.appendingPathComponent("update-services.json")
        let snapshot = DesktopUpdateServiceState(coreEnabled: true, tunnelEnabled: true)
        XCTAssertThrowsError(try snapshot.claimRebind(at: url))
        try snapshot.write(to: url)
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertThrowsError(try snapshot.claimRebind(at: link))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertThrowsError(try snapshot.claimRebind(at: url))
        XCTAssertEqual(try DesktopUpdateServiceState.load(from: url), snapshot)
    }
}
