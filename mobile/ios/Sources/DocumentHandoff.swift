import SwiftUI
import UIKit

// SwiftUI 的 onOpenURL 只有 URL。冷启动和已运行时都从 UIKit 读取系统的原址授权标志。
@main
@MainActor
final class WorkbenchApp: UIResponder, UIApplicationDelegate {
    lazy var phone = Phone()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey:Any]? = nil) -> Bool {
        phone.background.register()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name:nil,sessionRole:session.role)
        configuration.delegateClass = WorkbenchScene.self
        return configuration
    }
}

@MainActor
final class WorkbenchScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var phone: Phone?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene, let app = UIApplication.shared.delegate as? WorkbenchApp else {
            preconditionFailure("无法连接 AgentDock 主窗口")
        }
        let model = app.phone
        phone = model
        let window = UIWindow(windowScene:scene)
        window.rootViewController = UIHostingController(rootView:WorkbenchRoot(phone:model))
        self.window = window
        window.makeKeyAndVisible()
        receive(options.urlContexts)
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        receive(contexts)
    }

    private func receive(_ contexts: Set<UIOpenURLContext>) {
        guard !contexts.isEmpty, let phone else { return }
        guard contexts.count == 1, let context = contexts.first else {
            phone.rejectDocument("一次只能打开一个文件，请单独打开。")
            return
        }
        phone.receiveDocument(IncomingDocument(url:context.url,openInPlace:context.options.openInPlace))
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        phone?.sceneActive = true
        phone?.becameActive()
    }

    func sceneWillResignActive(_ scene: UIScene) { phone?.sceneActive = false }

    func sceneDidEnterBackground(_ scene: UIScene) {
        phone?.sceneActive = false
        phone?.enteredBackground()
    }
}

@MainActor
extension Phone {
    func rejectDocument(_ reason: String) {
        fileMessage = "没有接收新文件 · " + reason
        tab = 0
    }

    func receiveDocument(_ item: IncomingDocument) {
        guard incoming == nil, !authorizing, !importing else {
            rejectDocument("请先处理当前文件，其他文件需重新打开。")
            return
        }
        guard item.url.isFileURL else { rejectDocument("只支持打开文件。"); return }
        // 不接受指向本应用私有配置、备份等位置的打开请求。
        let path = item.url.resolvingSymlinksInPath().pathComponents
        if path.starts(with:URL(fileURLWithPath:NSHomeDirectory()).resolvingSymlinksInPath().pathComponents) {
            do {
                let docs = try SharedDocuments.local().root.resolvingSymlinksInPath().pathComponents
                let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().pathComponents
                guard path.starts(with:docs) || path.starts(with:temp) else {
                    rejectDocument("不能打开 AgentDock 私有数据。")
                    return
                }
            } catch { rejectDocument(error.localizedDescription); return }
        }
        fileMessage = ""
        incoming = item
    }

    func confirmOriginal(_ original: IncomingDocument.Original) async throws {
        guard incoming?.id == original.document.id, !active, !authorizing, !importing else {
            throw DockError("请先结束当前共享或文件操作，再确认原件。")
        }
        let work = Task.detached(priority:.userInitiated) { try original.confirmed() }
        let grant = try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
        try Task.checkCancellation()
        guard incoming?.id == original.document.id, !active, !authorizing, !importing else {
            throw DockError("当前请求已变更，未切换共享位置。")
        }
        completeSelection(.success(grant),verifiedRoot:original.identity)
        guard !accessFailed else { throw DockError(accessNotice) }
        showSharing()
    }

    func showSharing() {
        incoming = nil
        sharePath = NavigationPath()
        tab = 0
    }
}

@MainActor
struct IncomingDocumentView: View {
    @ObservedObject var phone: Phone
    let item: IncomingDocument
    @State private var original: IncomingDocument.Original?
    @State private var reason = ""
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(item.url.lastPathComponent,systemImage:"doc.text")
                        .font(.headline).textSelection(.enabled)
                    if let original, !confirming {
                        Label("已核对原位置",systemImage:"checkmark.circle").foregroundStyle(.green)
                        Text("仅选中这一份文件，初始权限为只读。上线后，电脑才能访问它。允许修改时，写入会直接更改原文件。")
                            .font(.callout)
                        if phone.active {
                            Button("停止当前共享",role:.destructive) { phone.stop() }
                        } else {
                            Button("共享原文件") { confirming = true }
                                .disabled(phone.importing || phone.authorizing || original.document.id != item.id)
                        }
                    } else if !reason.isEmpty {
                        Label("无法共享原文件",systemImage:"info.circle")
                        Text(reason).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    } else {
                        ProgressView(confirming ? "正在再次核对原件…" : "正在检查原位置…")
                    }
                } footer: {
                    if phone.active { Text("现有共享仍在运行。要更换共享位置，请先停止当前共享。") }
                    else if original != nil { Text("选中后会替换上次的共享位置。部分提供方只允许读取。") }
                }
                if !confirming && (original != nil || !reason.isEmpty) {
                    Section {
                        Button("导入副本") {
                            guard phone.incoming?.id == item.id else { return }
                            phone.showSharing()
                            phone.importDocument(item.url)
                        }.disabled(phone.importing || phone.authorizing)
                    } footer: {
                        Text("另存到「我的 iPhone → AgentDock」，不改回来源，也不切换共享位置。若正在共享文稿，电脑将能访问此副本。")
                    }
                }
                if !phone.fileMessage.isEmpty { Text(phone.fileMessage).font(.footnote) }
            }
            .navigationTitle("打开文件").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("取消") { phone.incoming = nil }
                }
            }
        }
        .task(id:confirming) {
            do {
                if confirming, let original {
                    try await phone.confirmOriginal(original)
                } else {
                    guard reason.isEmpty else { return }
                    let work = Task.detached(priority:.userInitiated) { try item.inspect() }
                    let checked = try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
                    try Task.checkCancellation()
                    guard phone.incoming?.id == item.id else { return }
                    original = checked
                }
            } catch {
                guard !Task.isCancelled, phone.incoming?.id == item.id else { return }
                original = nil
                reason = error.localizedDescription
                confirming = false
            }
        }
    }
}
