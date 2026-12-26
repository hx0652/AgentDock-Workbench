import SwiftUI
import UniformTypeIdentifiers
import UIKit

// 从页面已有的 UIKit 控制器直接呈现，避免 SwiftUI sheet 与系统选择器各自管理关闭。
@MainActor
final class AccessPresenter: NSObject, ObservableObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    enum Mode { case directory, markedDirectory, document, copy }
    weak var host: UIViewController?
    private weak var picker: UIDocumentPickerViewController?
    private var completion: ((Result<URL?,Error>) -> Void)?

    func open(_ mode: Mode, completion: @escaping (Result<URL?,Error>) -> Void) {
        guard let host, host.viewIfLoaded?.window != nil, host.presentedViewController == nil, picker == nil else {
            completion(.failure(DockError("选择器尚未就绪，请先关闭当前窗口。")))
            return
        }
        let folder = mode == .directory || mode == .markedDirectory
        let controller = UIDocumentPickerViewController(forOpeningContentTypes:folder ? [.folder] : [.data],asCopy:mode == .copy)
        controller.modalPresentationStyle = .fullScreen
        controller.delegate = self
        controller.allowsMultipleSelection = mode == .markedDirectory
        controller.shouldShowFileExtensions = true
        self.completion = completion
        picker = controller
        host.present(controller,animated:true)
        controller.presentationController?.delegate = self
    }

    private func finish(_ controller: UIDocumentPickerViewController, _ result: Result<URL?,Error>) {
        guard controller === picker else { return }
        let callback = completion
        completion = nil
        picker = nil
        if controller.presentingViewController != nil && !controller.isBeingDismissed {
            controller.dismiss(animated:true)
        }
        callback?(result)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard urls.count == 1 else {
            finish(controller,.failure(DockError("系统返回了 \(urls.count) 个位置。请只选择一个，原授权不变。")))
            return
        }
        finish(controller,.success(urls[0]))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(controller,.success(nil))
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if let picker, presentationController.presentedViewController === picker {
            finish(picker,.failure(DockError("系统关闭了选择器，没有返回文件或目录。")))
        }
    }
}

struct PickerAnchor: UIViewControllerRepresentable {
    let presenter: AccessPresenter
    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        presenter.host = controller
        return controller
    }
    func updateUIViewController(_ controller: UIViewController, context: Context) {
        presenter.host = controller
    }
}

@MainActor
final class LocationTransfer: ObservableObject {
    static let accepted: [UTType] = [.folder,.fileURL,.data]
    @Published private(set) var progress: Progress?
    private var generation = UUID()

    func cancel(_ phone: Phone) {
        guard let progress else { return }
        generation = UUID()
        progress.cancel()
        self.progress = nil
        phone.authorizing = false
        phone.accessNotice = "已取消，原授权不变。"
    }

    func accept(_ providers: [NSItemProvider], phone: Phone) {
        guard !phone.active, !phone.authorizing else { return }
        guard providers.count == 1, let provider = providers.first else {
            phone.accessFailed = true
            phone.accessNotice = "请一次只拖入或粘贴一个位置。"
            return
        }
        let candidates = provider.registeredTypeIdentifiers(fileOptions:.openInPlace)
        guard let identifier = candidates.first(where:{ id in
            guard let type = UTType(id) else { return false }
            return type.conforms(to:.folder) || type.conforms(to:.data)
        }) else {
            phone.accessFailed = true
            phone.accessNotice = "来源未提供原址访问。请从「文件」直接拖入原件。只需要副本时，可到「我的文稿」导入。"
            return
        }
        let id = UUID()
        generation = id
        phone.authorizing = true
        phone.accessFailed = false
        phone.accessNotice = "正在等待文件提供方返回原位置…"
        progress = provider.loadInPlaceFileRepresentation(forTypeIdentifier:identifier) { [weak self, weak phone] url, original, error in
            // 在提供方释放 URL 之前协调访问并核实持久书签。
            let answer: Result<FolderGrant.Selection,Error> = Result {
                if let error { throw error }
                guard let url else { throw DockError("提供方没有返回文件。") }
                return try FolderGrant.transferred(url,inPlace:original)
            }
            Task { @MainActor in
                guard let self, let phone, self.generation == id else { return }
                self.progress = nil
                phone.completeSelection(answer)
            }
        }
    }
}

struct FileAccessView: View {
    @ObservedObject var phone: Phone
    @StateObject private var picker = AccessPresenter()
    @StateObject private var transfer = LocationTransfer()
    @State private var targeted = false

    private func start(_ choice: AccessPresenter.Mode) {
        phone.accessNotice = "已请求系统选择器，尚未收到位置。"
        phone.accessFailed = false
        picker.open(choice) { result in
            switch result {
            case .success(let url?):
                phone.choose(url,single:choice == .document)
            case .success(nil):
                phone.accessNotice = "系统未返回所选位置，已取消。原授权不变。"
            case .failure(let error):
                phone.accessFailed = true
                phone.accessNotice = error.localizedDescription
            }
        }
    }

    var body: some View {
        Form {
            Section {
                Label(phone.locationName,systemImage:phone.unavailableFolder ? "exclamationmark.triangle" : (phone.singleFile ? "doc" : "folder"))
                if phone.active {
                    Label(phone.allowEdits ? "读写共享已开启" : "只读共享已开启",systemImage:"lock.shield")
                }
                if phone.authorizing { ProgressView("正在验证位置…") }
                if let _ = transfer.progress {
                    Button("取消本次授权", role:.cancel) { transfer.cancel(phone) }
                }
                if !phone.accessNotice.isEmpty {
                    Label(phone.accessNotice,systemImage:phone.accessFailed ? "exclamationmark.triangle" : "info.circle")
                        .font(.callout).textSelection(.enabled)
                }
            } header: { Text("当前共享位置") } footer: {
                if phone.active { Text("如需更换位置，请先返回「此 iPhone」停止共享。") }
                else { Text("确认这里显示的是目标名称，再返回「此 iPhone」选择权限并上线。") }
            }
            Section {
                VStack(alignment:.leading, spacing:12) {
                    Label("从「文件」拖到这里",systemImage:"square.and.arrow.down")
                        .font(.headline)
                    Text("长按并拖起原文件或文件夹，另一只手切回本页后松开。也可以先在「文件」中拷贝，再点下方「粘贴」。")
                        .font(.footnote).foregroundStyle(.secondary)
                    PasteButton(supportedContentTypes:LocationTransfer.accepted) { providers in
                        transfer.accept(providers,phone:phone)
                    }.labelStyle(.titleAndIcon)
                }
                .padding(.vertical,8).frame(maxWidth:.infinity, alignment:.leading)
                .contentShape(Rectangle())
                .onDrop(of:LocationTransfer.accepted,isTargeted:$targeted) { providers in
                    guard !phone.authorizing && !phone.active else { return false }
                    transfer.accept(providers,phone:phone)
                    return true
                }
                .listRowBackground(targeted ? Color.accentColor.opacity(0.15) : Color(uiColor:.secondarySystemGroupedBackground))
            } header: { Text("不打开选择器") } footer: {
                Text("仅接受系统交付的原位置。若提供方只给副本，会保留原授权并提示原因。")
            }.disabled(phone.active || phone.authorizing)
            Section {
                Button { start(.directory) } label: { Label("授权文件夹",systemImage:"folder.badge.plus") }
                Button { start(.markedDirectory) } label: { Label("改用勾选模式",systemImage:"checkmark.circle") }
                Button { start(.document) } label: { Label("直接授权单个文件",systemImage:"doc.badge.plus") }
            } header: { Text("通过系统选择器授权") } footer: {
                Text("进入目标目录点「打开」，或在上一级仅勾选一个目录。若点按无反应或持续转圈，请取消后使用上方入口。单文件授权不会开放相邻文件。")
            }.disabled(phone.active || phone.authorizing)
            Section {
                Button("使用 AgentDock 文稿") { phone.useDocuments() }
                    .disabled(phone.active || phone.authorizing)
                NavigationLink("我的文稿") { DocumentList(phone:phone) }
            } footer: {
                Text("使用本机文稿无需选择器。手动导入只会另存副本。切换位置会忘记之前的授权。其他 App 未公开的私有数据不能通过「文件」访问。")
            }
        }
        .background { PickerAnchor(presenter:picker).allowsHitTesting(false) }
        .navigationTitle("文件访问权限")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { transfer.cancel(phone) }
    }
}
