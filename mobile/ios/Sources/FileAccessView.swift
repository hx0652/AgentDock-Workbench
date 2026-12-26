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
                if phone.folder != nil || phone.unavailableFolder {
                    Button("使用 AgentDock 文稿并忘记其他位置") { phone.useDocuments() }
                }
                Button {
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
                    Text("默认位置是「我的 iPhone → AgentDock」。只有访问其他位置时，才需进入文件夹并点「打开」。授权会保存在本机，失效时需要重新确认。")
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
