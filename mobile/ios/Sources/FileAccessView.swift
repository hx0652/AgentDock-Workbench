import SwiftUI
import UniformTypeIdentifiers
import UIKit

enum AccessChoice: String, Identifiable {
    case directory, markedDirectory, document
    var id: String { rawValue }
    var isFile: Bool { self == .document }
}

// 显式接收系统的原址 URL、取消和选中数量。仅处理一个位置，绝不推断文件的父目录授权。
struct AccessPicker: UIViewControllerRepresentable {
    let choice: AccessChoice
    let result: ([URL]?) -> Void

    final class Delegate: NSObject, UIDocumentPickerDelegate {
        var reply: (([URL]?) -> Void)?
        init(_ reply: @escaping ([URL]?) -> Void) { self.reply = reply }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            let callback = reply
            reply = nil
            callback?(urls)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            let callback = reply
            reply = nil
            callback?(nil)
        }
    }

    func makeCoordinator() -> Delegate { Delegate(result) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes:choice.isFile ? [.data] : [.folder], asCopy:false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = choice == .markedDirectory
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}
}

struct FileAccessView: View {
    @ObservedObject var phone: Phone
    @State private var picking: AccessChoice?
    @State private var received = false

    private func start(_ choice: AccessChoice) {
        received = false
        phone.accessNotice = ""
        phone.accessFailed = false
        picking = choice
    }

    private func finish(_ urls: [URL]?, _ choice: AccessChoice) {
        received = true
        picking = nil
        guard let urls else {
            phone.accessNotice = "已取消，原授权不变。"
            return
        }
        guard urls.count == 1, let url = urls.first else {
            phone.accessFailed = true
            phone.accessNotice = "系统返回了 \(urls.count) 个位置，请只选一个。原授权不变。"
            return
        }
        phone.choose(url,single:choice.isFile)
    }

    var body: some View {
        Form {
            Section {
                Label(phone.locationName,systemImage:phone.unavailableFolder ? "exclamationmark.triangle" : (phone.singleFile ? "doc" : "folder"))
                if phone.active {
                    Label(phone.allowEdits ? "读写共享已开启" : "只读共享已开启",systemImage:"lock.shield")
                }
                if phone.authorizing { ProgressView("正在验证系统返回的位置…") }
                if !phone.accessNotice.isEmpty {
                    Label(phone.accessNotice,systemImage:phone.accessFailed ? "exclamationmark.triangle" : "info.circle")
                        .font(.callout).textSelection(.enabled)
                }
            } header: { Text("当前共享位置") } footer: {
                if phone.active {
                    Text("更换位置前，请返回「此 iPhone」停止共享。")
                } else {
                    Text("成功后这里会显示已选中的名称。返回「此 iPhone」，选择只读或修改权限，再上线。")
                }
            }
            Section {
                Button { start(.directory) } label: {
                    Label("授权文件夹",systemImage:"folder.badge.plus")
                }
                Button { start(.markedDirectory) } label: {
                    Label("改用勾选模式",systemImage:"checkmark.circle")
                }
            } header: { Text("共享整个文件夹") } footer: {
                Text("进入具体文件夹再点「打开」。如果没有反应，先关闭选择器，再用勾选模式，从上一级只勾选一个文件夹。部分位置不支持文件夹授权。")
            }.disabled(phone.active || phone.authorizing)
            Section {
                Button { start(.document) } label: {
                    Label("直接授权单个文件",systemImage:"doc.badge.plus")
                }
            } header: { Text("只共享一个原文件") } footer: {
                Text("选中要修改的原文件即可，无需导入。不会开放旁边的文件。文件提供方需支持原址访问和保存。")
            }.disabled(phone.active || phone.authorizing)
            Section {
                Button("使用 AgentDock 文稿") { phone.useDocuments() }
                    .disabled(phone.active || phone.authorizing)
            } footer: {
                Text("使用「我的 iPhone → AgentDock」无需打开选择器。切换位置时会忘记之前的授权。iOS 不会列出其他应用的私有目录。")
            }
        }
        .navigationTitle("文件访问权限")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item:$picking,onDismiss:{
            if !received {
                phone.accessFailed = true
                phone.accessNotice = "系统未返回所选位置。原授权不变，请尝试勾选模式或只授权文件。"
            }
        }) { choice in
            AccessPicker(choice:choice) { urls in finish(urls,choice) }
        }
    }
}
