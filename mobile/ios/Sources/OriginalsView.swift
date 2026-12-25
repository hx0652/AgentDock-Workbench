import SwiftUI

struct OriginalsView: View {
    @State private var entries: [OriginalStore.Entry] = []
    @State private var errorText = ""
    @State private var loading = true

    var body: some View {
        List {
            Section {
                if loading { ProgressView("正在读取原件…") }
                else if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
                else if entries.isEmpty { Text("还没有远程覆盖过的文件。") }
                ForEach(entries) { item in
                    ShareLink(item:item.url) {
                        HStack {
                            VStack(alignment:.leading, spacing:4) {
                                Text(item.url.lastPathComponent)
                                Text(item.date.formatted(date:.numeric, time:.standard))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName:"square.and.arrow.up")
                        }
                    }
                }
            } footer: {
                Text("每个文件只保存最近一次远程覆盖前的原件。原件仅保存在本机应用的私有目录中，卸载后无法恢复。点文件名，选择「存储到文件」即可导出副本。")
            }
        }
        .navigationTitle("修改前的原件")
        .task {
            defer { loading = false }
            let worker = Task.detached(priority: .userInitiated) { try OriginalStore.local().entries() }
            do {
                entries = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            } catch { errorText = error.localizedDescription }
        }
    }
}
