import SwiftUI
import UniformTypeIdentifiers

struct DocumentList: View {
    @ObservedObject var phone: Phone
    @State private var pickingFile = false
    @State private var files: [URL] = []
    @State private var loading = true
    @State private var message = ""

    var body: some View {
        List {
            Section {
                Button {
                    pickingFile = true
                } label: { Label("导入文件",systemImage:"square.and.arrow.down") }
                    .disabled(phone.importing)
                if phone.importing { ProgressView("正在导入…") }
                if !phone.fileMessage.isEmpty { Text(phone.fileMessage).font(.footnote).textSelection(.enabled) }
            } footer: {
                Text("导入会另存一份副本，不会修改来源文件。已有文稿和已授权目录里的原件都可以直接共享。")
            }
            Section {
                if loading { ProgressView("正在读取文稿…") }
                else if !message.isEmpty { Text(message).foregroundStyle(.red) }
                else if files.isEmpty { Text("暂无文稿。共享此位置并允许写入后，可直接让电脑新建文件。") }
                ForEach(files,id:\.self) { url in
                    ShareLink(item:url) {
                        HStack {
                            Image(systemName:"doc.text")
                            Text(url.lastPathComponent)
                            Spacer()
                            Image(systemName:"square.and.arrow.up")
                        }
                    }
                }
            } header: { Text("我的 iPhone → AgentDock") } footer: {
                Text("轻点文件即可分享或存储到「文件」。这里只显示文稿顶层的普通文件，下拉可刷新。")
            }
        }
        .navigationTitle("我的文稿")
        .fileImporter(isPresented:$pickingFile, allowedContentTypes:[.data]) { result in
            do { phone.importDocument(try result.get()) }
            catch { phone.fileMessage = error.localizedDescription }
        }
        .task(id:phone.importing) {
            if !phone.importing { await reload() }
        }
        .refreshable { await reload() }
    }

    @MainActor
    private func reload() async {
        defer { loading = false }
        let task = Task.detached { try SharedDocuments.local().exportedFiles() }
        do {
            files = try await withTaskCancellationHandler(operation:{ try await task.value }, onCancel:{ task.cancel() })
            message = ""
        } catch { message = error.localizedDescription }
    }
}
