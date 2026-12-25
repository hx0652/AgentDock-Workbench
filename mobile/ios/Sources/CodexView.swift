import SwiftUI

struct CodexView: View {
    let channel: CodexChannel
    let name: String

    @State private var cwd = ""
    @State private var session = ""
    @State private var runID = ""
    @State private var prompt = ""
    @State private var answer = ""
    @State private var state = ""
    @State private var cursor = 0
    @State private var more = false
    @State private var incomplete = false
    @State private var alert = ""
    @State private var submitting = false
    @State private var permissions: [PermissionItem] = []
    @State private var decision: Decision?
    @State private var busy = false
    @State private var work: Task<Void,Never>?
    struct Decision: Identifiable {
        let id: String
        let option: PermissionItem.Choice
    }

    var running: Bool { state == "running" }
    var bookmark: String {
        let key = [channel.client.endpoint.url.absoluteString,channel.node,channel.profile].joined(separator:"\n")
        return "agentdock.acp." + digest(Data(key.utf8))
    }

    var body: some View {
        Form {
            Section {
                Text(name).font(.headline)
                Text("Codex · " + channel.profile).font(.caption.monospaced())
                if session.isEmpty {
                    TextField("工作目录（留空使用电脑配置）",text:$cwd,axis:.vertical)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button("新建 Codex 会话") {
                        perform {
                            (session,cwd) = try await channel.create(cwd:cwd)
                            remember()
                        }
                    }
                    if let saved = UserDefaults.standard.stringArray(forKey:bookmark), saved.count == 3 {
                        Button("继续上次会话") {
                            session = saved[0]; cwd = saved[1]; runID = saved[2]
                            if !runID.isEmpty { state = "running"; perform { try await readPage() } }
                        }
                    }
                } else {
                    Text(cwd).font(.caption).textSelection(.enabled)
                    Text(session).font(.caption.monospaced()).textSelection(.enabled)
                }
            } header: { Text("电脑端执行") } footer: {
                Text("指令发送至选定电脑的 Codex，沿用该电脑的权限与额度。离开页面不会自动取消电脑上的任务。本机只记录上次会话编号、目录和运行编号。")
            }.disabled(busy)
            if !session.isEmpty {
                Section("指令") {
                    TextField("例如，查看项目配置并说明当前版本",text:$prompt,axis:.vertical)
                        .lineLimit(2...8).disabled(busy)
                    Button("发送给 Codex") { submitting = true }
                        .disabled(busy || running || more || prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
            }
            if busy { ProgressView("等待电脑响应") }
            if !alert.isEmpty { Text(alert).foregroundStyle(.red).textSelection(.enabled) }
            if !runID.isEmpty {
                Section("运行 · " + state) {
                    Text(runID).font(.caption.monospaced()).textSelection(.enabled)
                    if incomplete { Text("事件有缺失或截断，请在电脑端核对完整结果。").foregroundStyle(.orange) }
                    if !answer.isEmpty { Text(answer).textSelection(.enabled) }
                    if more || running {
                        Button(more ? "读取后续内容" : "刷新回复与授权") { perform { try await readPage() } }
                    }
                    if running {
                        Button("请求取消任务",role:.destructive) {
                            perform { try await channel.cancel(run:runID); try await readPage() }
                        }
                    }
                }.disabled(busy)
            }
            ForEach(permissions) { item in
                Section("电脑请求授权") {
                    Text(item.request).font(.caption.monospaced()).textSelection(.enabled)
                    ForEach(item.choices) { choice in
                        Button(choice.title) { decision = Decision(id:item.id,option:choice) }
                    }
                }.disabled(busy)
            }
        }
        .navigationTitle("Codex")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("发送到 \(name) 的 Codex？",isPresented:$submitting,titleVisibility:.visible) {
            Button("发送一次") {
                perform {
                    let id = try await channel.submit(session:session,prompt:prompt)
                    runID = id
                    remember()
                    prompt = ""; answer = ""; cursor = 0; more = false; incomplete = false
                    state = "running"
                    try await readPage()
                }
            }
        } message: { Text(cwd + "\n" + prompt) }
        .alert("确认回应 \(name) 的授权请求",isPresented:Binding(get:{ decision != nil },set:{ if !$0 { decision = nil } }),presenting:decision) { d in
            Button("确认") {
                perform {
                    try await channel.respond(id:d.id,choice:d.option.id)
                    permissions = []
                    try await readPage()
                }
            }
            Button("返回",role:.cancel) {}
        } message: { d in Text(d.option.title) }
        .onDisappear { work?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didEnterBackgroundNotification)) { _ in work?.cancel() }
    }

    private func remember() {
        UserDefaults.standard.set([session,cwd,runID],forKey:bookmark)
    }
    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        alert = ""
        busy = true
        work = Task { @MainActor in
            defer { busy = false }
            do { try await action() } catch { alert = error.localizedDescription }
        }
    }
    @MainActor private func readPage() async throws {
        let page = try await channel.poll(run:runID,session:session,cursor:cursor)
        try Task.checkCancellation()
        guard answer.utf8.count + page.text.utf8.count <= 512 * 1024 else { throw DockError("已达到手机显示上限，请在电脑上查看完整回复") }
        answer += page.text
        cursor = page.next
        more = page.more
        incomplete = incomplete || page.incomplete
        state = page.state
        alert = page.message ?? ""
        permissions = []
        if running { permissions = try await channel.pending(session:session) }
    }
}
