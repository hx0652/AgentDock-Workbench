import SwiftUI
import Security
import UniformTypeIdentifiers
import UIKit

// 配对令牌只保存在本机解锁可读的钥匙串中，不放入共享目录或用户偏好。
enum DeviceKey {
    static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "AgentDock.Workbench.iOS.Node",
        kSecAttrAccount as String: "pairing"
    ]
    static func load() throws -> Pairing? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        if status == errSecMissingEntitlement {
            throw DockError("当前签名缺少钥匙串权限（-34018）。请用匹配的 App ID 和描述文件重新签名后再配对。")
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw DockError("无法读取设备钥匙串（\(status)）。请确认签名支持钥匙串。")
        }
        return try JSONDecoder().decode(Pairing.self, from: data)
    }
    static func store(_ value: Pairing) throws {
        var q = query
        q[kSecValueData as String] = try JSONEncoder().encode(value)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw DockError("服务器已配对，但钥匙串写入失败（\(status)）。请在 Nexus 撤销该节点后再配对。")
        }
    }
    static func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess else { throw DockError("无法移除本机配对（\(status)）") }
    }
}

@MainActor
final class Phone: ObservableObject {
    @Published var pairing: Pairing?
    @Published var address = ""
    @Published var name = "iPhone"
    @Published var code = ""
    @Published var folder: URL?
    @Published private(set) var keychainReady = false
    @Published var pending = false
    @Published var allowEdits = false
    @Published var online = false
    @Published var active = false
    @Published var message = ""
    @Published var history: [String] = []
    @Published private(set) var unavailableFolder = false
    @Published private(set) var waitingForNetwork = false
    @Published var importing = false
    @Published var incoming: URL?
    @Published var fileMessage = ""
    private var retry: Task<Void,Never>?
    private var retryCount = 0
    private var wasBackgrounded = false
    private var transferTime: UIBackgroundTaskIdentifier = .invalid
    private var finishTransfer: Task<Void,Never>?
    private var rootID: ShareRoot?
    private var connection: Connection?
    private var session: Task<Void, Never>?
    private var generation = UUID()

    init() {
        #if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
        SimulatorKeychain.verify()
        #endif
        do {
            pairing = try DeviceKey.load()
            keychainReady = true
            if let saved = pairing { address = saved.origin }
        } catch { message = error.localizedDescription }
        if let data = UserDefaults.standard.data(forKey:FolderGrant.preference) {
            do { folder = try FolderGrant.resolve(data) }
            catch {
                unavailableFolder = true
                message = "未恢复上次的共享目录，请重新授权或使用本机文稿。\n" + error.localizedDescription
            }
        }
    }
    func pair() async {
        guard !pending, pairing == nil, keychainReady else { return }
        pending = true
        defer { pending = false; code = "" }
        do {
            // 网络配对会消耗一次性配对码，先确认本地凭据仍可访问。
            guard try DeviceKey.load() == nil else { throw DockError("检测到已有配对。请重新打开应用以读取。") }
            let saved = try await Transport.pair(Endpoint(address), code:code, name:name)
            try DeviceKey.store(saved)
            pairing = saved
            address = saved.origin
            message = "已配对。可直接共享 AgentDock 文稿，无需选择文件夹。"
        } catch { message = error.localizedDescription }
    }
    func forget() {
        stop()
        do {
            try DeviceKey.forget()
            pairing = nil
            message = "已清除本机配对。请在 Nexus 管理页撤销旧设备。"
        } catch { message = error.localizedDescription }
    }
    func choose(_ directory: URL) {
        guard !active else { return }
        do {
            let home = try SharedDocuments.local().root
            if directory.standardizedFileURL.path == home.standardizedFileURL.path { useDocuments(); return }
            let bookmark = try FolderGrant.bookmark(directory)
            UserDefaults.standard.set(bookmark,forKey:FolderGrant.preference)
            folder = directory
            unavailableFolder = false
            allowEdits = false
            message = "已记住所选文件夹。"
        } catch { message = error.localizedDescription }
    }

    func useDocuments() {
        guard !active else { return }
        UserDefaults.standard.removeObject(forKey:FolderGrant.preference)
        folder = nil
        unavailableFolder = false
        allowEdits = false
        message = ""
    }

    func importDocument(_ source: URL) {
        guard !importing else { fileMessage = "正在导入另一个文件，请稍后操作。"; return }
        importing = true
        fileMessage = ""
        Task {
            defer { importing = false }
            do {
                let copied = try await Task.detached(priority:.userInitiated) {
                    try SharedDocuments.local().importFile(source)
                }.value
                fileMessage = "已存入「我的 iPhone → AgentDock」\n" + copied.lastPathComponent
                if folder != nil || unavailableFolder { fileMessage += "\n请切换至 AgentDock 文稿后共享该副本。" }
            } catch { fileMessage = error.localizedDescription }
        }
    }

    func enteredBackground() {
        code = ""
        wasBackgrounded = true
        // 仅为已发起的握手或文件调用申请短暂收尾时间，不伪装音频、定位或持续处理任务。
        guard active, let link = connection, (!online || link.hasPendingCalls), transferTime == .invalid else { return }
        transferTime = UIApplication.shared.beginBackgroundTask(withName:"AgentDock 文件操作") { [weak self] in
            Task { @MainActor in self?.endTransferTime() }
        }
        guard transferTime != .invalid else { return }
        finishTransfer = Task { [weak self,weak link] in
            while let self, let link, self.connection === link && (!self.online || link.hasPendingCalls) {
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            }
            self?.endTransferTime()
        }
    }

    private func endTransferTime() {
        finishTransfer?.cancel()
        finishTransfer = nil
        guard transferTime != .invalid else { return }
        let id = transferTime
        transferTime = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    func becameActive() {
        endTransferTime()
        guard wasBackgrounded else { return }
        wasBackgrounded = false
        guard active else { return }
        if let connection {
            if online { connection.checkLiveness() }
        } else {
            retry?.cancel()
            retry = nil
            connect()
        }
    }

    func stop() {
        allowEdits = false
        retry?.cancel()
        retry = nil
        retryCount = 0
        rootID = nil
        waitingForNetwork = false
        endTransferTime()
        guard active else { return }
        generation = UUID()
        session?.cancel()
        connection?.stop()
        session = nil
        connection = nil
        active = false
        online = false
        UIDevice.current.isBatteryMonitoringEnabled = false
        message = "已停止共享。"
    }

    func start() {
        guard pairing != nil, !active, !unavailableFolder else { return }
        active = true
        connect()
    }

    private func lostConnection(_ error: Error, key: UUID) {
        guard generation == key, active else { return }
        connection = nil
        session = nil
        online = false
        endTransferTime()
        guard ShareRoot.isTransportFailure(error) else {
            stop()
            message = "连接已结束 · " + error.localizedDescription
            return
        }
        let delay = min(30, 1 << min(retryCount,5))
        retryCount += 1
        waitingForNetwork = true
        message = "连接中断，\(delay) 秒后重新连接。不会重放文件操作。\n" + error.localizedDescription
        retry = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(delay)) } catch { return }
            guard let self, self.active, self.generation == key, !Task.isCancelled else { return }
            self.retry = nil
            self.connect()
        }
    }

    private func connect() {
        guard let pairing, active, connection == nil else { return }
        waitingForNetwork = false
        let key = UUID()
        generation = key
        do {
            let dir: URL
            if let folder { dir = folder }
            else { dir = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true) }
            let writable = allowEdits
            let originals = writable ? try OriginalStore.local() : nil
            let files = try NodeFiles(folder: dir, picked: folder != nil, writable: originals)
            let currentRoot = try ShareRoot(files:files)
            if let rootID, rootID != currentRoot {
                throw DockError("原共享目录已更换，请检查后手动上线。")
            }
            rootID = currentRoot
            let selected = folder != nil
            let bridge = try Connection(pairing: pairing, files: files, info: {
                let device = UIDevice.current
                var data: Object = ["device":device.model, "os":device.systemName,"os_version":device.systemVersion,
                                    "app_version":NodeProtocol.appVersion,
                                    "scope":selected ? "selected_folder" : "app_documents",
                                    "low_power_mode":ProcessInfo.processInfo.isLowPowerModeEnabled,
                                    "language":Locale.current.identifier,"time_zone":TimeZone.current.identifier]
                if device.batteryLevel >= 0 { data["battery_percent"] = Int((device.batteryLevel * 100).rounded()) }
                do {
                    let disk = try FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
                    data["free_bytes"] = disk[.systemFreeSize]
                    data["total_bytes"] = disk[.systemSize]
                } catch { data["storage_error"] = error.localizedDescription }
                return data
            }, changed: { [weak self] event in
                guard let self, self.generation == key else { return }
                self.history.insert(Date().formatted(date: .omitted,time:.standard) + "  " + event, at: 0)
                self.history = Array(self.history.prefix(20))
            })
            UIDevice.current.isBatteryMonitoringEnabled = true
            message = "正在连接 Nexus…"
            connection = bridge
            session = Task { [weak self] in
                do {
                    try await bridge.run(device:pairing.deviceID) {
                        guard let self, self.generation == key else { return }
                        self.retryCount = 0
                        self.online = true
                        self.message = writable ? "允许电脑在当前目录新建和修改文件，停止共享即撤销。" : "共享已开启，电脑可以只读访问当前目录。"
                    }
                } catch {
                    self?.lostConnection(error,key:key)
                }
            }
        } catch {
            stop()
            message = "共享启动失败 · " + error.localizedDescription
        }
    }
}

@main
struct WorkbenchApp: App {
    @StateObject private var phone = Phone()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            TabView {
                ShareView(phone: phone).tabItem { Label("此 iPhone", systemImage:"iphone") }
                DesktopView(server:phone.address).tabItem { Label("访问电脑",systemImage:"desktopcomputer") }
            }
            .tint(.indigo)
            .overlay { if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() } }
            #if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
            .task {
                do {
                    try await Task.detached(priority:.userInitiated) {
                        try RemoteEditChecks.run()
                        let receipt = CommandLine.arguments.contains("--verify-relaunch") ? "mcp-relaunch-pass" : "remote-edits-pass"
                        let report = FileManager.default.temporaryDirectory.appendingPathComponent(receipt)
                        try Data("PASS".utf8).write(to:report, options:.atomic)
                    }.value
                } catch { preconditionFailure("Simulator file edit tests failed: \(error)") }
            }
            #endif
            .onChange(of: phase) { state in
                if state == .background { phone.enteredBackground() }
                if state == .active { phone.becameActive() }
            }
            .onOpenURL { url in
                guard url.isFileURL else { return }
                phone.incoming = url
            }
            .alert("导入到 AgentDock 文稿？", isPresented:Binding(get:{phone.incoming != nil},set:{ if !$0 { phone.incoming = nil } }),presenting:phone.incoming) { source in
                Button("导入副本") { phone.importDocument(source) }
                Button("取消",role:.cancel) { }
            } message: { source in
                Text(source.lastPathComponent + "\n文稿共享开启时，已授权的电脑可以访问此副本。")
            }
        }
    }
}

struct ShareView: View {
    @ObservedObject var phone: Phone
    @State private var choosing = false
    @State private var pickingFile = false
    @State private var forgetting = false
    @State private var granting = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(phone.online ? (phone.allowEdits ? "在线 · 可新建和修改" : "在线 · 只读共享") : (phone.waitingForNetwork ? "连接中断 · 等待恢复" : (phone.active ? "正在连接" : "本机未共享")),
                          systemImage: phone.online ? "antenna.radiowaves.left.and.right" : "iphone")
                        .font(.headline).foregroundStyle(phone.online ? (phone.allowEdits ? Color.orange : Color.green) : Color.primary)
                    if !phone.message.isEmpty { Text(phone.message).font(.callout).textSelection(.enabled) }
                }
                if let pair = phone.pairing {
                    Section("NexusDock") {
                        Text(pair.origin).textSelection(.enabled)
                        Text(pair.nodeID).font(.caption.monospaced()).textSelection(.enabled)
                        Button("解除本机配对",role:.destructive) { forgetting = true }.disabled(phone.active)
                    }
                } else {
                    Section {
                        TextField("NexusDock 地址（HTTPS）", text:$phone.address)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("设备名称",text:$phone.name)
                        SecureField("一次性配对码（pair_ 开头）",text:$phone.code)
                            .keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("配对这台 iPhone") { Task { await phone.pair() } }
                            .disabled(phone.code.isEmpty || phone.address.isEmpty || phone.pending)
                    } header: { Text("连接 NexusDock") } footer: {
                        Text("在自己的 NexusDock 控制台生成一次性配对码，10 分钟内粘贴完整内容。地址只填 HTTPS 根地址，不含 /mcp。")
                    }.disabled(phone.pending || !phone.keychainReady)
                }
                Section {
                    Label(phone.unavailableFolder ? "上次的文件夹不可用" : (phone.folder?.lastPathComponent ?? "我的 iPhone → AgentDock"),systemImage:"folder")
                    if phone.folder == nil && !phone.unavailableFolder {
                        Button {
                            pickingFile = true
                        } label: {
                            Label("导入文件或小火箭配置",systemImage:"square.and.arrow.down")
                        }.disabled(phone.importing)
                        .fileImporter(isPresented:$pickingFile, allowedContentTypes:[.data]) { result in
                            do { phone.importDocument(try result.get()) }
                            catch { phone.fileMessage = error.localizedDescription }
                        }
                        NavigationLink {
                            DocumentList()
                        } label: { Label("查看与分享文稿",systemImage:"doc.on.doc") }
                    } else {
                        Button("使用 AgentDock 文稿，不再记住其他目录") { phone.useDocuments() }.disabled(phone.active)
                    }
                    if phone.importing { ProgressView("正在导入…") }
                    if !phone.fileMessage.isEmpty { Text(phone.fileMessage).font(.footnote).textSelection(.enabled) }
                    Button("可选 · 选择并记住其他文件夹") { choosing = true }.disabled(phone.active)
                } header: { Text("共享文件") } footer: {
                    Text("默认直接共享 AgentDock 文稿。导入 .conf 后电脑可修改副本，再从「查看与分享文稿」导出。若要共享其他目录，进入文件夹后点右上角「打开」。")
                }
                Section {
                    Picker("共享权限", selection:$phone.allowEdits) {
                        Text("只读").tag(false)
                        Text("允许新建和修改").tag(true)
                    }.pickerStyle(.segmented).disabled(phone.active)
                } header: { Text("本次权限") } footer: {
                    Text(phone.allowEdits
                         ? "允许已授权的 Nexus 客户端写入此目录，覆盖前保留最近一份原件。切到后台仍保留写入授权，点「停止共享」撤销。"
                         : "已授权的 Nexus 客户端可查看设备概况和共享目录内的普通文件。隐藏项和链接不共享。")
                }
                Section {
                    if phone.active { Button("停止共享",role:.destructive) { phone.stop() } }
                    else {
                        Button(phone.allowEdits ? "开启读写共享…" : "上线共享") {
                            if phone.allowEdits { granting = true }
                            else { phone.start() }
                        }.disabled(phone.pairing == nil || phone.unavailableFolder || phone.importing)
                        .confirmationDialog("允许本次远程写入？",isPresented:$granting,titleVisibility:.visible) {
                            Button("允许并上线共享",role:.destructive) { phone.start() }
                            Button("取消",role:.cancel) { phone.allowEdits = false }
                        } message: {
                            Text("已授权的 Nexus 客户端能读取、新建和覆盖「" + (phone.folder?.lastPathComponent ?? "本应用的文稿") + "」及子目录内的普通文件。切到后台后授权仍然有效，不会逐次询问。")
                        }
                    }
                    NavigationLink {
                        OriginalsView()
                    } label: {
                        Label("查看与导出修改前的原件", systemImage:"clock.arrow.circlepath")
                    }.disabled(phone.active)
                } footer: {
                    Text("后台保留共享设置。iOS 挂起应用时可能暂时离线，回到前台会检查连接。若应用被终止，请重新上线。")
                }
                if !phone.history.isEmpty {
                    Section("最近访问 · 仅本次运行") {
                        ForEach(Array(phone.history.enumerated()),id:\.offset) { _, row in Text(row).font(.caption.monospaced()) }
                    }
                }
            }
            .navigationTitle("AgentDock")
            .fileImporter(isPresented:$choosing, allowedContentTypes:[.folder]) { result in
                do { phone.choose(try result.get()) } catch { phone.message = error.localizedDescription }
            }
            .confirmationDialog("移除本机保存的配对凭据？服务器上的节点需要另行撤销。",isPresented:$forgetting,titleVisibility:.visible) {
                Button("解除本机配对",role:.destructive) { phone.forget() }
            }
        }
    }
}
