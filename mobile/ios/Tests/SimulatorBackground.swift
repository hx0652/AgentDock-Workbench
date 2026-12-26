#if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
import Foundation
import BackgroundTasks
import UIKit
import UniformTypeIdentifiers

@MainActor
enum SimulatorBackground {
    // 仅供独立模拟器进程排障，正式包不编入测试代码。不记录令牌、文件内容或连接参数。
    nonisolated static func stage(_ name: String) throws {
        let receipt = FileManager.default.temporaryDirectory.appendingPathComponent("simulator-stage")
        try Data((name + "\n").utf8).write(to:receipt,options:.atomic)
    }

    static func verifyDocumentHandoff(_ phone: Phone) async throws {
        try stage("scene connected")
        guard UIApplication.shared.delegate is WorkbenchApp,
              UIApplication.shared.connectedScenes.contains(where:{ $0.delegate is WorkbenchScene }),
              !phone.active, !phone.online, !phone.allowEdits, phone.incoming == nil else {
            throw DockError("invalid scene or initial sharing state")
        }
        let key = "simulator.original.name"
        if CommandLine.arguments.contains("--verify-relaunch") {
            guard let expected = UserDefaults.standard.string(forKey:key),
                  phone.singleFile, phone.folder?.lastPathComponent == expected,
                  !phone.unavailableFolder else { throw DockError("single file bookmark not restored") }
            return
        }

        let file = try SharedDocuments.local().root.appendingPathComponent("sample-" + UUID().uuidString + ".txt")
        try Data("original".utf8).write(to:file,options:.withoutOverwriting)
        let item = IncomingDocument(url:file,openInPlace:true)
        try stage("inspecting an original")
        let original = try await Task.detached { try item.inspect() }.value
        let copy = IncomingDocument(url:file,openInPlace:false)
        try stage("pending and cancelled decisions")
        phone.receiveDocument(copy)
        phone.receiveDocument(item)
        guard phone.incoming?.id == copy.id, !phone.fileMessage.isEmpty, phone.folder == nil else {
            throw DockError("second handoff replaced a pending decision")
        }
        phone.incoming = nil
        do {
            try await phone.confirmOriginal(original)
            throw CancellationError()
        } catch is DockError {
            guard phone.folder == nil, UserDefaults.standard.object(forKey:FolderGrant.preference) == nil else {
                throw DockError("confirmation after cancellation changed saved scope")
            }
        }
        try stage("confirming an original")
        phone.allowEdits = true
        phone.receiveDocument(item)
        guard phone.incoming?.id == item.id, phone.folder == nil else { throw DockError("selected without consent") }
        try await phone.confirmOriginal(original)
        guard phone.folder?.lastPathComponent == file.lastPathComponent, phone.singleFile,
              !phone.allowEdits, !phone.online, !phone.active, phone.incoming == nil else {
            throw DockError("unexpected permissions after selection")
        }
        UserDefaults.standard.set(file.lastPathComponent,forKey:key)
    }

    static func verify(_ service: BackgroundSharing) async throws {
        guard #available(iOS 26.0, *) else { throw DockError("iOS 26 simulator required") }
        let pad = FileDropPad(frame:CGRect(x:0,y:0,width:320,height:116))
        pad.layoutIfNeeded()
        guard let drop = pad.interactions.compactMap({ $0 as? UIDropInteraction }).first,
              drop.delegate === pad, pad.isUserInteractionEnabled,
              pad.hitTest(CGPoint(x:160,y:58),with:nil) === pad else {
            throw DockError("native drop view lost its interaction or hit area")
        }
        guard let custom = UTType(filenameExtension:"kge",conformingTo:.data) else {
            throw DockError("system did not supply a type for the file extension")
        }
        let types = [UTType.fileURL.identifier,custom.identifier]
        guard LocationTransfer.representation(types,copy:false) == custom.identifier,
              LocationTransfer.representation(types,copy:true) == custom.identifier,
              LocationTransfer.representation([UTType.folder.identifier],copy:false) == UTType.folder.identifier,
              LocationTransfer.representation([UTType.folder.identifier],copy:true) == nil,
              LocationTransfer.representation([UTType.fileURL.identifier],copy:true) == nil,
              LocationTransfer.representation([],copy:false) == nil else {
            throw DockError("file representation selection failed")
        }
        guard let bundle = Bundle.main.bundleIdentifier,
              Bundle.main.object(forInfoDictionaryKey:"BGTaskSchedulerPermittedIdentifiers") as? [String] == [bundle + ".sharing"],
              Bundle.main.object(forInfoDictionaryKey:"UIBackgroundModes") as? [String] == ["processing"],
              service.status == "idle" else { throw DockError("background registration failed") }

        // 直接请求系统调度，不伪造系统回调或连接成功。模拟器可能只允许验证拒绝分支。
        var probes = 0
        var aborted = false
        service.request(minutes:15, writable:false, probe:{ probes += 1 }, cancelled:{ aborted = true })
        for _ in 0..<100 where service.pending {
            try await Task.sleep(for:.milliseconds(100))
        }
        let result: String
        switch service.status {
        case "granted":
            guard service.running, service.window?.total == 90, service.window?.confirmed == 0,
                  service.notice.contains("已获准"), !aborted else { throw DockError("invalid task grant") }
            result = "granted by simulator, no unverified connections counted"
        case "denied":
            guard let error = service.rejection as? BGTaskScheduler.Error, error.code == .unavailable,
                  !service.running, service.window == nil, probes == 0, !aborted,
                  service.notice.contains("未获后台执行时间") else {
                throw DockError("unexpected scheduler failure: \(service.notice)")
            }
            result = "simulator unavailable, explicit refusal shown, no task running"
        default: throw DockError("scheduler callback missing: \(service.status), \(service.notice)")
        }
        service.stop()
        guard service.status == "idle", service.window == nil, !service.running, !service.pending,
              service.notice.isEmpty else { throw DockError("background state retained after stop") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("scheduler-result")
        try Data((result + "\n" + "PASS: UIKit drop target hit area, type selection and copy isolation\n").utf8).write(to:file,options:.atomic)
    }
}
#endif
