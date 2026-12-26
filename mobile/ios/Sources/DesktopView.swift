import SwiftUI

struct DesktopView: View {
    let server: String
    @State private var address = ""
    @State private var token = ""
    @State private var client: DesktopClient?
    @State private var savedOrigin = ""
    @State private var restored = false
    @State private var needsRefresh = false
    @State private var forgetRequested = false
    @State private var nodes: [DesktopNode] = []
    @State private var busy = false
    @State private var error = ""
    @State private var refreshTask: Task<Void, Never>?
    private let key = DesktopKey()

    var body: some View {
        NavigationStack {
            Form {
                if let client {
                    Section {
                        Label(client.endpoint.url.absoluteString,systemImage:"lock.shield")
                            .font(.callout).textSelection(.enabled)
                        Button("刷新设备") { refresh(client, saving:false) }
                        Button("更换地址或令牌") {
                            nodes = []
                            self.client = nil
                            token = ""
                            error = ""
                        }
                    } header: { Text("已保存到本机钥匙串") } footer: {
                        Text("下次打开自动连接。更换地址时请重新输入令牌。")
                    }.disabled(busy)
                    Section("设备") {
                        if nodes.isEmpty && !busy && error.isEmpty { Text("尚无可用设备") }
                        ForEach(nodes) { node in
                            NavigationLink {
                                RemoteFiles(node:node,client:client)
                            } label: {
                                VStack(alignment:.leading,spacing:5) {
                                    Label(node.name,systemImage:node.os == "ios" ? "iphone" : "desktopcomputer")
                                    Text("\(node.online ? "在线" : "离线") · \(node.os) · \(node.version)")
                                        .foregroundStyle(.secondary).font(.caption)
                                }
                            }.disabled(!node.online || !node.capabilities.contains("read_file"))
                        }
                    }
                } else {
                    if !savedOrigin.isEmpty {
                        Section("保留的连接") {
                            Text(savedOrigin).textSelection(.enabled)
                            Button("使用已保存的凭据") { restore() }
                        }.disabled(busy)
                    }
                    Section {
                        TextField("NexusDock 地址（HTTPS）",text:$address)
                            .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                            .onChange(of:address) { _ in token = "" }
                        SecureField("Nexus MCP Access Token",text:$token)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("连接并保存到钥匙串") {
                            do {
                                let endpoint = try Endpoint(address)
                                refresh(DesktopClient(endpoint:endpoint,token:token.trimmingCharacters(in:.whitespacesAndNewlines)),saving:true)
                            } catch { self.error = error.localizedDescription }
                        }.disabled(token.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || address.isEmpty)
                    } header: { Text("访问电脑") } footer: {
                        Text("填写你信任的 NexusDock 根地址和「MCP 接入」中的访问令牌。连接成功后仅保存在此 iPhone 的钥匙串中，令牌不会显示在页面上。")
                    }.disabled(busy)
                }
                if busy { ProgressView("正在读取设备…") }
                if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                if !savedOrigin.isEmpty {
                    Button("断开并忘记电脑访问凭据",role:.destructive) { forgetRequested = true }.disabled(busy)
                }
            }
            .navigationTitle("访问电脑")
            .onAppear {
                if !restored { restored = true; restore() }
                else if address.isEmpty { address = server }
            }
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.didEnterBackgroundNotification)) { _ in
                needsRefresh = client != nil
            }
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.didBecomeActiveNotification)) { _ in
                guard needsRefresh, let current = client else { return }
                needsRefresh = false
                if !busy { refresh(current,saving:false) }
            }
            .confirmationDialog("忘记这台 iPhone 保存的 MCP 令牌？不会解除手机节点配对。",isPresented:$forgetRequested,titleVisibility:.visible) {
                Button("忘记凭据",role:.destructive) {
                    do {
                        try key.forget()
                        refreshTask?.cancel()
                        refreshTask = nil
                        savedOrigin = ""; client = nil; nodes = []
                        token = ""; error = ""; needsRefresh = false
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
    }

    private func restore() {
        do {
            guard let saved = try key.load() else { address = server; return }
            address = saved.endpoint.url.absoluteString
            savedOrigin = address
            token = ""
            client = saved
            refresh(saved,saving:false)
        } catch { self.error = error.localizedDescription }
    }

    private func refresh(_ connection: DesktopClient, saving: Bool) {
        guard !busy else { return }
        busy = true
        error = ""
        refreshTask = Task { @MainActor in
            defer { busy = false; refreshTask = nil }
            do {
                let result = try await connection.nodes()
                try Task.checkCancellation()
                if saving { try key.saveVerified(connection) }
                savedOrigin = connection.endpoint.url.absoluteString
                address = savedOrigin
                nodes = result
                client = connection
                token = ""
            } catch {
                self.error = error.localizedDescription
                if !nodes.isEmpty { self.error += "\n当前仍显示上次读取的设备列表。" }
            }
        }
    }
}

struct RemoteEntry: Identifiable {
    let id: String
    let directory: Bool
}

struct RemoteFiles: View {
    let node: DesktopNode
    let client: DesktopClient
    @State private var path = "."
    @State private var rows: [RemoteEntry] = []
    @State private var folder = ""
    @State private var snapshot: DocumentSnapshot?
    @State private var draft = ""
    @State private var message = ""
    @State private var busy = false
    @State private var confirming = false
    @State private var operation: Task<Void,Never>?
    var body: some View {
        Form {
            if snapshot == nil && !node.codexProfiles.isEmpty {
                Section("电脑上的 Codex") {
                    ForEach(node.codexProfiles,id:\.self) { profile in
                        NavigationLink {
                            CodexView(channel:CodexChannel(client:client,node:node.id,profile:profile),name:node.name)
                        } label: { Label("向 Codex 发送指令 · " + profile,systemImage:"bubble.left.and.bubble.right") }
                    }
                }
            }
            Section {
                Text("\(node.os) · AgentDock \(node.version)").font(.caption)
                Text(node.id).font(.caption.monospaced()).textSelection(.enabled)
                if snapshot == nil {
                    TextField("目录或文本文件路径",text:$path,axis:.vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    HStack {
                        Button("列出目录") { list() }.disabled(!node.capabilities.contains("list_dir"))
                        Spacer()
                        Button("读取文件") { openFile(path) }
                    }.buttonStyle(.borderless).disabled(path.isEmpty)
                }
            }.disabled(busy)
            if busy { ProgressView("正在访问 \(node.name)…") }
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
            if let snapshot {
                Section {
                    Text(snapshot.path).font(.caption.monospaced()).textSelection(.enabled)
                    TextEditor(text:$draft).font(.system(.body, design:.monospaced))
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .frame(minHeight:280).disabled(busy || !node.capabilities.contains("apply_patch"))
                    Button("确认修改…") { confirming = true }
                        .disabled(!node.capabilities.contains("apply_patch") || busy || draft.isEmpty || draft == snapshot.text)
                    Button("返回文件列表") { self.snapshot = nil; draft = ""; message = "" }
                        .disabled(busy || draft != snapshot.text)
                    if draft != snapshot.text {
                        Button("放弃本次编辑",role:.destructive) { draft = snapshot.text }.disabled(busy)
                    }
                } header: { Text("UTF-8 · 最多 32 KiB") } footer: {
                    Text("保存前会再次检查文件版本。离开编辑页或应用被系统终止时，未提交的草稿会丢失。")
                }
            } else if !folder.isEmpty {
                Section(folder) {
                    ForEach(rows) { row in
                        Button {
                            let child = folder.hasSuffix("/") || folder.hasSuffix("\\") ? folder + row.id : folder + "/" + row.id
                            if row.directory { path = child; list() }
                            else { openFile(child) }
                        } label: { Label(row.id,systemImage:row.directory ? "folder" : "doc.text") }
                    }
                }.disabled(busy)
            }
        }
        .navigationTitle(node.name)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { operation?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didEnterBackgroundNotification)) { _ in operation?.cancel() }
        .confirmationDialog("将更改写入 \(node.name)？",isPresented:$confirming,titleVisibility:.visible) {
            Button("写入并回读核对",role:.destructive) { save() }
        } message: {
            Text("\(snapshot?.path ?? "")\n\(snapshot?.text.utf8.count ?? 0) → \(draft.utf8.count) 字节")
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        message = ""
        busy = true
        operation = Task { @MainActor in
            defer { busy = false }
            do { try await action() } catch { message = error.localizedDescription }
        }
    }
    private func list() {
        let requested = path
        run {
            folder = ""
            rows = []
            let result = try await client.call("list_dir",node:node.id,args:["path":requested,"max_depth":1,"max_entries":100,"include_hidden":true])
            guard let entries = result["entries"] as? [Object], let base = result["path"] as? String,
                  let truncated = result["truncated"] as? Bool, let partial = result["partial"] as? Bool else {
                throw DockError("目录响应不完整")
            }
            rows = try entries.map { row in
                guard let name = row["name"] as? String, let type = row["type"] as? String else { throw DockError("无效目录项") }
                return RemoteEntry(id:name,directory:type == "directory")
            }
            folder = base
            path = base
            message = "返回 \(rows.count) 项" + (truncated || partial ? "，仅为部分结果。可直接输入完整路径。" : "")
        }
    }
    private func openFile(_ target: String) {
        run {
            let file = try await client.read(node:node.id,path:target)
            snapshot = file
            draft = file.text
        }
    }
    private func save() {
        guard let original = snapshot else { return }
        let proposed = draft
        run {
            do {
                let file = try await client.save(node:node.id,snapshot:original,draft:proposed)
                snapshot = file
                draft = file.text
                message = "已保存且回读一致"
            } catch {
                throw DockError(error.localizedDescription + "\n未确认写入成功，请重新读取核对后再编辑。")
            }
        }
    }
}
