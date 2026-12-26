import SwiftUI

struct DocumentList: View {
    @State private var files: [URL] = []
    @State private var loading = true
    @State private var message = ""

    var body: some View {
        List {
            Section {
                if loading { ProgressView("正在读取文稿…") }
                else if !message.isEmpty { Text(message).foregroundStyle(.red) }
                else if files.isEmpty { Text("还没有文件。可直接导入配置，或让电脑在共享目录中新建。") }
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
                Text("点文件名即可分享或存储到「文件」。列表只显示顶层普通文件。修改的是导入副本，其他应用的当前配置不会自动切换。下拉刷新可查看电脑新建的文件。")
            }
        }
        .navigationTitle("查看与分享文稿")
        .task { await reload() }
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
