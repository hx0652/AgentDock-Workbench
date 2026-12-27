import SwiftUI
import Security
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
    @Published private(set) var folder: URL?
    @Published private(set) var enhancedRoot: String?
    @Published private(set) var singleFile = false
    static let enhancedRootKey = "AgentDock.iOS.EnhancedRoot"
    @Published var authorizing = false
    @Published var accessNotice = ""
    @Published var accessFailed = false
    var locationName: String {
        if let enhancedRoot { return "WQFiles · " + EnhancedRoot.label(enhancedRoot) }
        if unavailableFolder { return "上次的授权不可用" }
        if singleFile, let folder { return "原文件 · " + folder.lastPathComponent }
        return folder?.lastPathComponent ?? "我的 iPhone → AgentDock"
    }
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
    @Published var incoming: IncomingDocument?
    @Published var tab = 0
    @Published var sharePath = NavigationPath()
    @Published var sceneActive = false
    @Published var fileMessage = ""
    let background = BackgroundSharing()
    @Published var sharingMinutes = 60 {
        didSet { UserDefaults.standard.set(sharingMinutes,forKey:SharingWindow.preference) }
    }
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
        if let saved = UserDefaults.standard.object(forKey:SharingWindow.preference) as? Int,
           saved == 0 || SharingWindow.minuteRange.contains(saved) { sharingMinutes = saved }
        if let value = UserDefaults.standard.object(forKey:FolderGrant.preference) {
            do {
                let saved = try FolderGrant.Selection.restore(value)
                folder = saved.url
                singleFile = saved.singleFile
            } catch {
                unavailableFolder = true
                message = "请在「文件访问权限」中重新授权或改用本机文稿。\n" + error.localizedDescription
            }
        }
        if let saved = UserDefaults.standard.string(forKey:Self.enhancedRootKey) {
            if var canonical = EnhancedRoot.canonical(saved) {
                // 旧版本默认把共享根设成 mobile 根目录；iOS 27.2.1 上两条路线都拒绝根目录授权。
                if canonical == "/private/var/mobile" {
                    canonical = "/private/var/mobile/Containers"
                    UserDefaults.standard.set(canonical, forKey:Self.enhancedRootKey)
                }
                enhancedRoot = canonical
                folder = nil
                singleFile = false
                unavailableFolder = false
            } else {
                UserDefaults.standard.removeObject(forKey:Self.enhancedRootKey)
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
            message = "已配对，选择权限后即可上线。"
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
    func choose(_ url: URL, single: Bool) {
        guard !active, !authorizing, incoming == nil else { return }
        authorizing = true
        accessNotice = "系统已返回所选位置，正在核对权限。"
        accessFailed = false
        Task {
            let selection = await Task.detached(priority:.userInitiated) {
                Result { try FolderGrant.validate(url,singleFile:single) }
            }.value
            completeSelection(selection)
        }
    }

    func completeSelection(_ result: Result<FolderGrant.Selection,Error>, verifiedRoot: ShareRoot? = nil) {
        defer { authorizing = false }
        do {
            guard !active else { throw DockError("请先停止本次共享。") }
            let selection = try result.get()
            let home = try SharedDocuments.local().root
            if !selection.singleFile, selection.url.standardizedFileURL.path == home.standardizedFileURL.path {
                useDocuments()
                return
            }
            UserDefaults.standard.set(selection.storedValue,forKey:FolderGrant.preference)
            UserDefaults.standard.removeObject(forKey:Self.enhancedRootKey)
            enhancedRoot = nil
            rootID = verifiedRoot
            folder = selection.url
            singleFile = selection.singleFile
            unavailableFolder = false
            allowEdits = false
            message = "已选中「\(locationName)」，请选择权限并上线。"
            accessFailed = false
            accessNotice = message
        } catch {
            accessFailed = true
            accessNotice = "未更改共享位置 · " + error.localizedDescription
            message = accessNotice
        }
    }

    // WQFiles 增强位置：先验证确实能列出目录，再替换共享位置。
    // 位置与权限都不在对话里猜测；每次上线前由用户在此确认。
    func useEnhanced(root: String) {
        guard !active, !authorizing else {
            accessFailed = true
            accessNotice = "请先停止当前共享并等待文件操作完成。"
            return
        }
        guard let canonical = EnhancedRoot.canonical(root) else {
            accessFailed = true
            accessNotice = "WQFiles 只能选择 /private/var/mobile 下的位置。"
            return
        }
        authorizing = true
        accessFailed = false
        accessNotice = "正在通过 WQFiles 验证「\(EnhancedRoot.label(canonical))」…"
        Task {
            let probe = await Task.detached(priority:.userInitiated) { WQSandbox.probe(canonical) }.value
            authorizing = false
            guard !active else {
                accessFailed = true
                accessNotice = "验证期间已开始共享，位置未更改。请停止后重试。"
                return
            }
            guard probe.ok else {
                accessFailed = true
                accessNotice = "无法访问「\(EnhancedRoot.label(canonical))」· " + probe.message
                return
            }
            UserDefaults.standard.set(canonical,forKey:Self.enhancedRootKey)
            UserDefaults.standard.removeObject(forKey:FolderGrant.preference)
            rootID = nil
            enhancedRoot = canonical
            folder = nil
            singleFile = false
            unavailableFolder = false
            allowEdits = false
            message = "已选中 WQFiles 位置「\(locationName)」，请选择权限并上线。"
            accessFailed = false
            accessNotice = message
        }
    }

    func clearEnhanced() {
        guard !active else { return }
        UserDefaults.standard.removeObject(forKey:Self.enhancedRootKey)
        enhancedRoot = nil
        message = "已退出 WQFiles 增强位置。"
        accessNotice = message
    }

    func useDocuments() {
        guard !active else { return }
        UserDefaults.standard.removeObject(forKey:FolderGrant.preference)
        UserDefaults.standard.removeObject(forKey:Self.enhancedRootKey)
        enhancedRoot = nil
        rootID = nil
        folder = nil
        singleFile = false
        unavailableFolder = false
        allowEdits = false
        message = "已选中「我的 iPhone → AgentDock」。"
        accessFailed = false
        accessNotice = message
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
        // 已获批时继续当前会话。普通模式仅为已发起的握手和操作申请收尾时间。
        guard active, !background.running, let link = connection, (!online || link.hasPendingCalls), transferTime == .invalid else { return }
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
        background.stop()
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
        guard pairing != nil, !active, !authorizing, !unavailableFolder, incoming == nil else { return }
        active = true
        connect()
        beginMonitoring()
    }

    func beginMonitoring() {
        guard active else { return }
        background.request(minutes:sharingMinutes, writable:allowEdits, probe:{ [weak self] in
            guard let self, self.active, self.online else { return }
            self.connection?.checkLiveness { [weak self] in self?.background.confirmed() }
        }, cancelled:{ [weak self] in
            self?.stop()
            self?.message = "后台任务已被取消或由系统提前结束，共享已停止。请重新上线。"
        })
    }

    private func lostConnection(_ error: Error, key: UUID) {
        guard generation == key, active else { return }
        // 原子替换后文件身份会变化。只接受当前连接已核验并固定的描述符。
        if let files = connection?.files, files.singleFile {
            do { rootID = try ShareRoot(files:files) }
            catch {
                stop()
                message = "无法确认原文件身份 · " + error.localizedDescription
                return
            }
        }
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
            let writable = allowEdits
            let originals = writable ? try OriginalStore.local() : nil
            let files: NodeFiles
            if let enhancedRoot {
                let access = EnhancedAccess(root: enhancedRoot,
                                            grant: { WQSandbox.grant($0) },
                                            route: { WQSandbox.routeDescription() },
                                            apps: { WQSandbox.installedApps() })
                files = try NodeFiles(enhanced: access, writable: originals)
            } else {
                files = try FolderGrant.open(selected:folder, unavailable:unavailableFolder, originals:originals, singleFile:singleFile)
            }
            let currentRoot = try ShareRoot(files:files)
            if let rootID, rootID != currentRoot {
                throw DockError("原共享位置已更换，请检查后手动上线。")
            }
            rootID = currentRoot
            let selection = singleFile ? "selected_file" : (folder != nil ? "selected_folder" : (enhancedRoot != nil ? "wqfiles" : "app_documents"))
            let bridge = try Connection(pairing: pairing, files: files, info: { [weak self] in
                let device = UIDevice.current
                var data: Object = ["device":device.model, "os":device.systemName,"os_version":device.systemVersion,
                                    "app_version":NodeProtocol.appVersion,
                                    "scope":selection,
                                    "low_power_mode":ProcessInfo.processInfo.isLowPowerModeEnabled,
                                    "language":Locale.current.identifier,"time_zone":TimeZone.current.identifier]
                if let self {
                    data["in_background"] = self.wasBackgrounded
                    data["background_status"] = self.background.status
                    if let root = self.enhancedRoot {
                        data["enhanced_access"] = ["provider": "WQFiles", "root": root,
                                                   "route": WQSandbox.routeDescription()] as Object
                    }
                    if let plan = self.background.window {
                        data["background_remaining_seconds"] = plan.remaining(at:.now)
                        data["background_probes_confirmed"] = plan.confirmed
                    }
                }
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
                        if self.background.running {
                            bridge.checkLiveness { [weak self] in self?.background.confirmed() }
                        }
                        if self.singleFile {
                            self.message = writable ? "仅允许修改所选原文件，不能访问同级文件或新建文件。" : "电脑仅可读取所选原文件。"
                        } else {
                            self.message = writable ? "允许电脑在当前目录新建和修改文件，停止共享即撤销。" : "共享已开启，电脑可以只读访问当前目录。"
                        }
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

@MainActor
struct WorkbenchRoot: View {
    @ObservedObject var phone: Phone
    var body: some View {
        TabView(selection:$phone.tab) {
            ShareView(phone:phone).tabItem { Label("此 iPhone", systemImage:"iphone") }.tag(0)
            DesktopView(server:phone.address).tabItem { Label("访问电脑",systemImage:"desktopcomputer") }.tag(1)
        }
        .tint(.indigo)
        .overlay { if !phone.sceneActive { Color(uiColor:.systemBackground).ignoresSafeArea() } }
        #if AGENTDOCK_SIMULATOR_CHECK && targetEnvironment(simulator)
        .task {
            do {
                try await SimulatorBackground.verifyDocumentHandoff(phone)
                if CommandLine.arguments.contains("--verify-relaunch") {
                    guard phone.sharingMinutes == 245 else { throw DockError("custom duration was not restored") }
                    try await SimulatorBackground.verify(phone.background)
                } else { phone.sharingMinutes = 245 }
                try SimulatorBackground.stage("file edits and handoff checks")
                try await Task.detached(priority:.userInitiated) {
                    try RemoteEditChecks.run()
                    let receipt = CommandLine.arguments.contains("--verify-relaunch") ? "mcp-relaunch-pass" : "remote-edits-pass"
                    let report = FileManager.default.temporaryDirectory.appendingPathComponent(receipt)
                    try Data("PASS".utf8).write(to:report, options:.atomic)
                }.value
            } catch {
                let cause = String(describing:error)
                FileHandle.standardError.write(Data(("Simulator test failure: " + cause + "\n").utf8))
                preconditionFailure("Simulator file edit tests failed: \(error)")
            }
        }
        #endif
        .sheet(item:$phone.incoming) { item in
            IncomingDocumentView(phone:phone, item:item)
                .overlay { if !phone.sceneActive { Color(uiColor:.systemBackground).ignoresSafeArea() } }
        }
    }
}

struct ShareView: View {
    @ObservedObject var phone: Phone
    @State private var forgetting = false
    @State private var granting = false
    var body: some View {
        NavigationStack(path:$phone.sharePath) {
            Form {
                Section {
                    Label(phone.online ? (phone.allowEdits ? (phone.singleFile ? "在线 · 可修改原文件" : "在线 · 可新建和修改") : "在线 · 只读共享") : (phone.waitingForNetwork ? "连接中断 · 等待恢复" : (phone.active ? "正在连接" : "本机未共享")),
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
                    HStack {
                        Label("共享位置",systemImage:"folder")
                        Spacer()
                        Text(phone.locationName).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                    Picker("共享权限", selection:$phone.allowEdits) {
                        Text("只读").tag(false)
                        Text(phone.singleFile ? "允许修改原文件" : "允许新建和修改").tag(true)
                    }.pickerStyle(.segmented).disabled(phone.active)
                } header: { Text("文件共享") } footer: {
                    if phone.singleFile {
                        Text("仅共享这个原文件。其他文件不可见，修改前会备份，部分文件提供方只允许读取。")
                    } else { Text(phone.allowEdits
                         ? "电脑可直接新建和修改这里的文件，覆盖前保留最近一份原件。切到后台仍保留写入授权。"
                         : "电脑可读取这里的普通文件。要直接编辑原件，请选「允许新建和修改」。") }
                }
                Section {
                    SharingControls(phone:phone, background:phone.background)
                    if phone.active { Button("停止共享",role:.destructive) { phone.stop() } }
                    else {
                        Button(phone.allowEdits ? "开启读写共享…" : "上线共享") {
                            if phone.allowEdits { granting = true }
                            else { phone.start() }
                        }.disabled(phone.pairing == nil || phone.unavailableFolder || phone.authorizing || phone.importing)
                        .confirmationDialog("允许本次远程写入？",isPresented:$granting,titleVisibility:.visible) {
                            Button("允许并上线共享",role:.destructive) { phone.start() }
                            Button("取消",role:.cancel) { phone.allowEdits = false }
                        } message: {
                            Text(phone.singleFile ? "已授权的 Nexus 客户端可以读取和覆盖「" + phone.locationName + "」。后台授权仍然有效，不会逐次询问。" :
                                 "已授权的 Nexus 客户端能读取、新建和覆盖「" + phone.locationName + "」及子目录内的普通文件。切到后台后授权仍然有效，不会逐次询问。")
                        }
                    }
                } footer: {
                    Text("普通共享可能在后台暂停，恢复时会核对原位置和连接。停止共享或退出进程后需重新上线。")
                }
                Section {
                    NavigationLink {
                        EnhancedAccessView(phone:phone)
                    } label: {
                        Label("WQFiles 增强文件访问", systemImage:"wrench.and.screwdriver")
                    }
                } header: { Text("探索模式 · 实验性") } footer: {
                    Text("通过 WQFiles 的 worse_query / hotd0g 沙盒逃逸访问其他 App 的容器，无需越狱。仅在本人设备上使用；Keychain、TCC 隐私数据与实时健康数据不可访问。")
                }
                Section {
                    NavigationLink {
                        FileAccessView(phone:phone)
                    } label: {
                        Label("文件访问权限", systemImage:"folder.badge.gearshape")
                    }
                    NavigationLink {
                        DocumentList(phone:phone)
                    } label: { Label("我的文稿",systemImage:"doc.on.doc") }
                    NavigationLink {
                        OriginalsView()
                    } label: {
                        Label("修改前的原件", systemImage:"clock.arrow.circlepath")
                    }.disabled(phone.active)
                    if phone.importing { ProgressView("正在导入…") }
                    if !phone.fileMessage.isEmpty { Text(phone.fileMessage).font(.footnote).textSelection(.enabled) }
                }
                Section {
                    Link(destination:URL(string:"https://github.com/hx0652/AgentDock-Workbench/releases/latest")!) {
                        Label("查看最新版本与 IPA 下载",systemImage:"arrow.up.right.square")
                    }
                } footer: {
                    Text("当前版本 \(NodeProtocol.appVersion) · Build \(NodeProtocol.build)。下载后请自行签名安装。")
                }
                if !phone.history.isEmpty {
                    Section("最近访问 · 仅本次运行") {
                        ForEach(Array(phone.history.enumerated()),id:\.offset) { _, row in Text(row).font(.caption.monospaced()) }
                    }
                }
            }
            .navigationTitle("AgentDock")
            .confirmationDialog("移除本机保存的配对凭据？服务器上的节点需要另行撤销。",isPresented:$forgetting,titleVisibility:.visible) {
                Button("解除本机配对",role:.destructive) { phone.forget() }
            }
        }
    }
}
