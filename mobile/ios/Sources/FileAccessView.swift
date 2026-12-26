import SwiftUI
import UniformTypeIdentifiers

struct FileAccessView: View {
    @ObservedObject var phone: Phone
    @State private var choosing = false

    var body: some View {
        Form {
            Section {
                Label(phone.locationName, systemImage:phone.unavailableFolder ? "exclamationmark.triangle" : "folder")
                if phone.active {
                    Label(phone.allowEdits ? "读写共享已开启" : "只读共享已开启",systemImage:"lock.shield")
                }
            } header: { Text("当前共享位置") } footer: {
                Text("上线后，电脑可以直接访问这个位置。允许写入时，修改会保存到原文件，不需要导入。")
            }

            Section {
                if !phone.active {
                    Label("进入想共享的文件夹", systemImage:"1.circle")
                    Label("点右上角「打开」，选中的就是当前这一层", systemImage:"2.circle")
                    Text("例如要共享「下载」，进入「下载」就点「打开」。不用再点里面的文件夹。若进深了一层，先点左上角返回。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if phone.folder != nil || phone.unavailableFolder {
                    Button("使用 AgentDock 文稿并忘记其他位置") { phone.useDocuments() }
                }
                Button {
                    phone.message = ""
                    choosing = true
                } label: {
                    Label("授权其他文件夹",systemImage:"folder.badge.plus")
                }
                if !phone.message.isEmpty && !phone.active {
                    Text(phone.message).font(.footnote).textSelection(.enabled)
                }
            } header: { Text("更改位置") } footer: {
                if phone.active {
                    Text("如需更改位置，请先停止当前共享。")
                } else {
                    Text("返回本页后，请核对上方的「当前共享位置」。灰色位置无法在这里授权。系统只会记住选中的目录及其子目录。")
                }
            }.disabled(phone.active)
            Section {
                Text("iOS 没有全盘访问开关。其他应用的私有数据无法通过这里授权。文件提供方也可能只允许读取。")
                    .font(.callout)
            }
        }
        .navigationTitle("文件访问权限")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented:$choosing,allowedContentTypes:[.folder]) { result in
            do { phone.choose(try result.get()) }
            catch { phone.message = error.localizedDescription }
        }
    }
}
