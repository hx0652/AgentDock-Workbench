import SwiftUI
import BackgroundTasks

// 每次上线只接受用户发起的一次申请。普通文件访问、断线恢复仍归 Phone 管理。
@MainActor
final class BackgroundSharing: ObservableObject {
    @Published private(set) var status = "idle"
    @Published private(set) var notice = ""
    private(set) var window: SharingWindow?
    private(set) var rejection: Error?
    private var task: BGTask?
    private var ticker: Task<Void, Never>?
    private var registered = false
    private var requestID: String?
    private var minutes = 0
    private var sessionTitle = ""
    private var probe: (() -> Void)?
    private var cancelled: (() -> Void)?
    var running: Bool { task != nil }
    var pending: Bool { status == "requested" }

    // 每个标识仅注册一次。优先用与当前 Bundle ID 一致的任务标识；
    // 全能签等工具改写了 Bundle ID 却没有改 Info.plist 时，仍复用 plist 里
    // 已登记的 ".sharing" 标识（系统只要求它在 BGTaskSchedulerPermittedIdentifiers 中），
    // 避免后台共享因为改名而整个不可用。
    func register() {
        guard #available(iOS 26.0, *), !registered,
              let bundle = Bundle.main.bundleIdentifier else { return }
        let permitted = Bundle.main.object(forInfoDictionaryKey:"BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        let preferred = bundle + ".sharing"
        let identifier = permitted.contains(preferred) ? preferred
            : permitted.first(where: { $0.hasSuffix(".sharing") })
        guard let identifier else {
            notice = "Info.plist 未登记后台共享任务标识（BGTaskSchedulerPermittedIdentifiers 需包含一个以 .sharing 结尾的标识）。"
            status = "identifier_mismatch"
            return
        }
        requestID = identifier
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier:identifier, using:.main) { [weak self] next in
            Task { @MainActor in
                guard let self, let ongoing = next as? BGContinuedProcessingTask, self.pending else {
                    next.setTaskCompleted(success:false)
                    return
                }
                self.granted(ongoing)
            }
        }
        if !registered {
            notice = "iOS 未注册后台共享任务，请检查应用的后台处理设置。"
            status = "unregistered"
        }
    }

    func request(minutes: Int, writable: Bool, probe: @escaping () -> Void, cancelled: @escaping () -> Void) {
        guard #available(iOS 26.0, *), SharingWindow.minuteRange.contains(minutes), !pending, !running,
              registered, let requestID else { return }
        rejection = nil
        self.minutes = minutes
        self.probe = probe
        self.cancelled = cancelled
        sessionTitle = writable ? "AgentDock · 读写共享" : "AgentDock · 只读共享"
        let request = BGContinuedProcessingTaskRequest(identifier:requestID, title:sessionTitle,
            subtitle:"正在连接 Nexus，检查共享连接 \(minutes) 分钟")
        // 本次授权仅对当前在线会话有效，不能延后到下一次上线。
        request.strategy = .fail
        status = "requested"
        notice = "正在等待 iOS 批准后台共享，请稍候…"
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            self.probe = nil
            self.cancelled = nil
            rejection = error
            let detail = error as NSError
            status = "denied"
            notice = "未获后台执行时间，切到桌面可能离线。\(detail.localizedDescription)（\(detail.domain) \(detail.code)）"
        }
    }

    @available(iOS 26.0, *)
    private func granted(_ current: BGContinuedProcessingTask) {
        task = current
        let plan = SharingWindow(minutes:minutes, now:.now)
        window = plan
        current.expirationHandler = { [weak self, weak current] in
            Task { @MainActor in
                guard let self, let current, self.task === current else { return }
                let onCancel = self.cancelled
                self.finish(success:false)
                // iOS 不区分主动取消与回收任务。立即撤销写入，不能悄悄恢复。
                onCancel?()
            }
        }
        current.progress.totalUnitCount = plan.total
        status = "granted"
        notice = "已获准后台共享 · \(minutes) 分钟，正在验证连接…"
        ticker = Task { [weak self, weak current] in
            while !Task.isCancelled {
                guard let self, let current, self.task === current else { return }
                let now = ContinuousClock.now
                if now >= plan.end {
                    let recent = self.window?.lastReply.map { $0.duration(to:now) <= .seconds(20) } ?? false
                    self.finish(success:recent)
                    self.status = "finished"
                    self.notice = "本轮后台任务已到期。普通共享继续，切到桌面前可重新申请。"
                    return
                }
                self.probe?()
                let next = min(plan.end, now.advanced(by:.seconds(SharingWindow.interval)))
                do { try await Task.sleep(until:next, clock:.continuous) }
                catch { return }
            }
        }
    }

    // 只从本次连接的 WebSocket Pong 回调进入。
    func confirmed() {
        guard #available(iOS 26.0, *), let current = task as? BGContinuedProcessingTask else { return }
        let now = ContinuousClock.now
        guard window?.confirm(at:now) == true, let window else { return }
        current.progress.completedUnitCount = window.confirmed
        let remainingMinutes = (window.remaining(at:now) + 59) / 60
        let detail = "剩余约 \(remainingMinutes) 分钟 · 已验证 \(window.confirmed) 次连接"
        notice = "已获准后台共享 · " + detail
        if window.confirmed == 1 || window.confirmed.isMultiple(of:6) {
            current.updateTitle(sessionTitle, subtitle:detail)
        }
    }

    func stop() {
        guard registered else { return }
        if pending, let requestID {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:requestID)
        }
        finish(success:false)
        status = "idle"
        rejection = nil
        notice = ""
    }

    private func finish(success: Bool) {
        ticker?.cancel()
        ticker = nil
        window = nil
        probe = nil
        cancelled = nil
        let current = task
        task = nil
        current?.expirationHandler = nil
        current?.setTaskCompleted(success:success)
    }
}

struct SharingControls: View {
    @ObservedObject var phone: Phone
    @ObservedObject var background: BackgroundSharing
    @State private var editingDuration = false
    @State private var draft = ""

    var body: some View {
        if #available(iOS 26.0, *) {
            Picker("后台共享", selection:$phone.sharingMinutes) {
                Text("不申请").tag(0)
                ForEach(SharingWindow.presets, id:\.self) { minutes in
                    Text("\(minutes) 分钟").tag(minutes)
                }
                if phone.sharingMinutes > 0 && !SharingWindow.presets.contains(phone.sharingMinutes) {
                    Text("自定义 · \(phone.sharingMinutes) 分钟").tag(phone.sharingMinutes)
                }
            }.disabled(phone.active)
            Button {
                draft = phone.sharingMinutes == 0 ? "" : String(phone.sharingMinutes)
                editingDuration = true
            } label: {
                Label("自定义分钟数", systemImage:"clock.badge.pencil")
            }.disabled(phone.active)
            .sheet(isPresented:$editingDuration) {
                NavigationStack {
                    Form {
                        Section {
                            TextField("输入分钟数", text:$draft).keyboardType(.numberPad)
                            if let minutes = SharingWindow.parseMinutes(draft) {
                                Text("\(minutes / 60) 小时 \(minutes % 60) 分钟").foregroundStyle(.secondary)
                            } else {
                                Text("请输入 1 到 999999 之间的整数。").foregroundStyle(.red)
                            }
                        } footer: {
                            Text("保存后下次上线也会使用这个时长。iOS 可能提前终止后台任务。")
                        }
                    }.navigationTitle("自定义后台共享").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement:.cancellationAction) {
                            Button("取消") { editingDuration = false }
                        }
                        ToolbarItem(placement:.confirmationAction) {
                            Button("保存") {
                                guard !phone.active, let value = SharingWindow.parseMinutes(draft) else { return }
                                phone.sharingMinutes = value
                                editingDuration = false
                            }.disabled(SharingWindow.parseMinutes(draft) == nil || phone.active)
                        }
                    }
                }.presentationDetents([.medium,.large])
            }
            if phone.sharingMinutes > 0 {
                if !background.notice.isEmpty {
                    Label(background.notice, systemImage:background.running ? "checkmark.circle" :
                          (background.pending ? "hourglass" : "exclamationmark.triangle"))
                        .font(.callout).foregroundStyle(background.running ? Color.green : Color.primary)
                }
                if phone.active && ["denied","finished"].contains(background.status) {
                    Button("重新申请后台共享") { phone.beginMonitoring() }
                }
                Text("系统批准后开始计时，含前台时间。看到「已获准后台共享」后可返回桌面。系统可能提前结束任务，在系统中取消会停止共享。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            Text("此系统仅支持普通共享。限时后台共享需要 iOS 26 或更新版本。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}
