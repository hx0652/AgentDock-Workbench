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
    static let accepted: [UTType] = [.folder,.fileURL,.data,.item]
    @Published private(set) var progress: Progress?
    @Published private(set) var copying = false
    private var generation = UUID()

    func cancel(_ phone: Phone) {
        guard !copying, let progress else { return }
        generation = UUID()
        progress.cancel()
        self.progress = nil
        phone.authorizing = false
        phone.accessNotice = "已取消，原授权不变。"
    }

    // 优先使用真实文件内容的类型。仅有 URL 表示时也必须交给系统原址接口，
    // 不解析剪贴板字符串、普通 URL 或其他应用自报的路径。
    static func representation(_ types: [String], copy: Bool) -> String? {
        if !copy, let folder = types.first(where:{ UTType($0)?.conforms(to:.folder) == true }) { return folder }
        if let content = types.first(where:{ id in
            guard let type = UTType(id) else { return false }
            return type.conforms(to:.data) && !type.conforms(to:.url) && !type.conforms(to:.directory)
        }) { return content }
        if !copy { return types.first(where:{ $0 == UTType.fileURL.identifier || $0 == UTType.item.identifier }) }
        return nil
    }

    func accept(_ providers: [NSItemProvider], phone: Phone, copy: Bool, source: String) {
        guard !phone.active, !phone.authorizing, !phone.importing, progress == nil else {
            phone.accessFailed = true
            phone.accessNotice = "请先停止共享并等待当前文件操作完成。"
            return
        }
        phone.accessFailed = false
        guard providers.count == 1, let provider = providers.first else {
            phone.accessFailed = true
            phone.accessNotice = "\(source)收到 \(providers.count) 项，请一次只提交一项。"
            return
        }
        let candidates = copy ? provider.registeredTypeIdentifiers : provider.registeredTypeIdentifiers(fileOptions:.openInPlace)
        guard let identifier = Self.representation(candidates,copy:copy) else {
            phone.accessFailed = true
            phone.accessNotice = copy ? "\(source)已收到项目，但来源未提供可导入的普通文件。" :
                "\(source)已收到项目，但来源未开放原址。原授权不变。若只需副本，可主动选择「导入文件」再操作。"
            return
        }
        let id = UUID()
        generation = id
        phone.authorizing = true
        copying = copy
        if copy {
            phone.accessNotice = "\(source)已收到文件，正在导入副本…"
            // 明确选择导入后才另存，沿用文稿库同名拒绝和读取大小限制。
            progress = provider.loadFileRepresentation(forTypeIdentifier:identifier) { [self, phone] url, error in
                let answer: Result<URL,Error> = Result {
                    if let error { throw error }
                    guard let url else { throw DockError("来源未返回文件内容。") }
                    return try SharedDocuments.local().importFile(url)
                }
                Task { @MainActor in
                    guard self.generation == id else { return }
                    self.progress = nil
                    self.copying = false
                    phone.authorizing = false
                    switch answer {
                    case .success(let file):
                        phone.accessNotice = "已另存「\(file.lastPathComponent)」到 AgentDock 文稿。原文件未修改，原授权不变。"
                    case .failure(let error):
                        phone.accessFailed = true
                        phone.accessNotice = "副本导入失败 · " + error.localizedDescription
                    }
                }
            }
            return
        }
        phone.accessNotice = "\(source)已收到项目，正在向文件提供方核实原位置…"
        progress = provider.loadInPlaceFileRepresentation(forTypeIdentifier:identifier) { [weak self, weak phone] url, original, error in
            let answer: Result<FolderGrant.Selection,Error> = Result {
                if let error { throw error }
                guard let url else { throw DockError("文件提供方没有返回地址。") }
                return try FolderGrant.transferred(url,inPlace:original)
            }
            Task { @MainActor in
                guard let self, let phone, self.generation == id else { return }
                self.progress = nil
                phone.completeSelection(answer)
                phone.accessNotice = source + "已收到项目 · " + phone.accessNotice
            }
        }
    }
}

struct FileAccessView: View {
    @ObservedObject var phone: Phone
    @StateObject private var picker = AccessPresenter()
    @StateObject private var transfer = LocationTransfer()
    @State private var copy = false

    private var blocked: String? {
        if phone.active { return "请先停止共享" }
        if phone.authorizing || phone.importing { return "正在处理文件…" }
        return nil
    }

    private func accept(_ providers: [NSItemProvider], from source: String) {
        let confirmedCopy = copy
        copy = false
        transfer.accept(providers,phone:phone,copy:confirmedCopy,source:source)
    }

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
        VStack(spacing:8) {
            VStack(spacing:10) {
                Picker("拖入和粘贴方式",selection:$copy) {
                    Text("授权原位置").tag(false)
                    Text("导入文件").tag(true)
                }.pickerStyle(.segmented).disabled(blocked != nil)
                FileDropTarget(blocked:blocked,copy:copy,receive:{ items in
                    accept(items,from:"拖放")
                }, report:{ message in
                    phone.accessFailed = true
                    phone.accessNotice = message
                })
                .frame(height:116)
                HStack {
                    Text("在「文件」中拖起一项，切回本页，边框变绿再松手。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    PasteButton(supportedContentTypes:LocationTransfer.accepted) { providers in
                        accept(providers,from:"粘贴")
                    }.labelStyle(.titleAndIcon).disabled(blocked != nil)
                }
                if !phone.accessNotice.isEmpty {
                    Label(phone.accessNotice,systemImage:phone.accessFailed ? "exclamationmark.triangle" : "info.circle")
                        .font(.callout).textSelection(.enabled).lineLimit(4)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
                if transfer.progress != nil && !transfer.copying {
                    Button("取消本次授权",role:.cancel) { transfer.cancel(phone) }
                }
            }
            .padding(.horizontal,20)
            .padding(.top,6)
            options
        }
        .background(Color(uiColor:.systemGroupedBackground))
        .background { PickerAnchor(presenter:picker).allowsHitTesting(false) }
        .navigationTitle("文件访问权限")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { transfer.cancel(phone) }
    }

    private var options: some View {
        Form {
            Section {
                Label(phone.locationName,systemImage:phone.unavailableFolder ? "exclamationmark.triangle" : (phone.singleFile ? "doc" : "folder"))
                if phone.active {
                    Label(phone.allowEdits ? "读写共享已开启" : "只读共享已开启",systemImage:"lock.shield")
                }
                if phone.authorizing { ProgressView("正在处理…") }
            } header: { Text("当前共享位置") } footer: {
                if phone.active { Text("如需更换位置，请先返回「此 iPhone」停止共享。") }
                else { Text("原址授权需文件提供方支持。手动选「导入文件」仅对下一次拖放或粘贴有效，只保存副本，不会切换共享位置。") }
            }
            Section {
                Button { start(.directory) } label: { Label("授权文件夹",systemImage:"folder.badge.plus") }
                Button { start(.markedDirectory) } label: { Label("改用勾选模式",systemImage:"checkmark.circle") }
                Button { start(.document) } label: { Label("直接授权单个文件",systemImage:"doc.badge.plus") }
            } header: { Text("通过系统选择器授权") } footer: {
                Text("进入目录点「打开」，也可以在上一级勾选。若选择器卡住，可从系统「文件」用 AgentDock 打开一个文件。支持原址访问时，点「共享原文件」即可选中这一项。")
            }.disabled(phone.active || phone.authorizing)
            Section {
                Button("使用 AgentDock 文稿") { phone.useDocuments() }
                    .disabled(phone.active || phone.authorizing)
                NavigationLink("我的文稿") { DocumentList(phone:phone) }
            } footer: {
                Text("使用本机文稿无需选择器。手动导入只会另存副本。切换位置会忘记之前的授权。其他 App 未公开的私有数据不能通过「文件」访问。")
            }
        }
    }
}
