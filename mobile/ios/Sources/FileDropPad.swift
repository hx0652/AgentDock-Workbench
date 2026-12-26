import SwiftUI
import UIKit
import UniformTypeIdentifiers

// 接收区独立于表单。直接使用 UIDropInteraction，先响应拖入，再核验具体表示及授权。
@MainActor
final class FileDropPad: UIView, UIDropInteractionDelegate {
    private let title = UILabel()
    private let subtitle = UILabel()
    private var hovering = false
    private var delivered = false
    var blockingReason: String? { didSet { refresh() } }
    var copyRequested = false { didSet { refresh() } }
    var received: (([NSItemProvider]) -> Void)?
    var report: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame:frame)
        isUserInteractionEnabled = true
        isAccessibilityElement = true
        accessibilityIdentifier = "AgentDock.FileDropPad"
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        let icon = UIImageView(image:UIImage(systemName:"tray.and.arrow.down",withConfiguration:UIImage.SymbolConfiguration(pointSize:22,weight:.semibold)))
        icon.tintColor = .systemIndigo
        icon.contentMode = .scaleAspectFit
        title.font = .preferredFont(forTextStyle:.headline)
        subtitle.font = .preferredFont(forTextStyle:.footnote)
        subtitle.textColor = .secondaryLabel
        for label in [title,subtitle] {
            label.numberOfLines = 2
            label.adjustsFontForContentSizeCategory = true
            label.textAlignment = .center
        }
        let stack = UIStackView(arrangedSubviews:[icon,title,subtitle])
        stack.axis = .vertical
        stack.spacing = 5
        stack.alignment = .center
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo:leadingAnchor,constant:12),
            stack.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-12),
            stack.centerYAnchor.constraint(equalTo:centerYAnchor)
        ])
        addInteraction(UIDropInteraction(delegate:self))
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("FileDropPad does not use storyboards") }

    private func refresh() {
        let color: UIColor = blockingReason != nil ? .systemOrange : (hovering ? .systemGreen : .systemIndigo)
        backgroundColor = color.withAlphaComponent(hovering ? 0.16 : 0.07)
        layer.borderColor = color.withAlphaComponent(hovering ? 1 : 0.42).cgColor
        layer.borderWidth = hovering ? 2.5 : 1
        title.textColor = color
        title.text = blockingReason ?? (hovering ? "已识别拖入，现在松手" : "从「文件」拖到这里")
        subtitle.text = copyRequested ? "仅导入一个文件副本，不修改来源" : "授权一个原文件或文件夹，不导入副本"
        accessibilityLabel = [title.text,subtitle.text].compactMap { $0 }.joined(separator:"。")
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        // 未知扩展名也应收到放下事件，不能按文件后缀提前丢弃。
        true
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) {
        delivered = false
        hovering = true
        refresh()
        if let blockingReason { report?(blockingReason) }
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation:blockingReason == nil ? .copy : .forbidden)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
        hovering = false
        refresh()
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        delivered = true
        hovering = false
        refresh()
        if let blockingReason { report?(blockingReason); return }
        received?(session.items.map(\.itemProvider))
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
        if hovering && !delivered, blockingReason == nil {
            report?("系统结束了拖放，没有交付项目。请在边框变绿后松开。")
        }
        hovering = false
        refresh()
    }
}

struct FileDropTarget: UIViewRepresentable {
    let blocked: String?
    let copy: Bool
    let receive: ([NSItemProvider]) -> Void
    let report: (String) -> Void

    func makeUIView(context: Context) -> FileDropPad { FileDropPad(frame:.zero) }
    func updateUIView(_ pad: FileDropPad, context: Context) {
        pad.blockingReason = blocked
        pad.copyRequested = copy
        pad.received = receive
        pad.report = report
    }
}
