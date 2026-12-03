import AppKit
import IDEmTasks

@MainActor
final class TaskEditorSheet: NSObject, NSTextViewDelegate {
    var onSave: ((String, String, TaskStatus) -> Void)?
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let titleField = NSTextField()
    private let descriptionView = NSTextView()
    private let statusPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private static var retained: [TaskEditorSheet] = []

    init(task: TaskRecord? = nil, onSave: @escaping (String, String, TaskStatus) -> Void) {
        self.onSave = onSave
        super.init()
        Self.retained.append(self)
        panel.isReleasedWhenClosed = false
        panel.title = task == nil ? "New Task" : "Edit Task"
        titleField.placeholderString = "Task title"
        titleField.stringValue = task?.title ?? ""
        descriptionView.string = task?.description ?? ""
        statusPopup.addItems(withTitles: TaskStatus.allCases.map(\.title))
        statusPopup.selectItem(at: TaskStatus.allCases.firstIndex(of: task?.status ?? .todo) ?? 0)
        descriptionView.font = .systemFont(ofSize: 13)
        descriptionView.isRichText = false
        descriptionView.textContainerInset = NSSize(width: 6, height: 6)
        let scroll = NSScrollView()
        scroll.documentView = descriptionView
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.keyEquivalent = "\r"
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(close))
        let buttons = NSStackView(views: [cancel, saveButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.distribution = .equalSpacing
        let root = NSStackView(views: [titleField, scroll, statusPopup, buttons])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = NSView()
        panel.contentView?.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor, constant: 18),
            root.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor, constant: -18),
            root.topAnchor.constraint(equalTo: panel.contentView!.topAnchor, constant: 18),
            root.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor, constant: -18),
            titleField.widthAnchor.constraint(equalTo: root.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170),
            statusPopup.widthAnchor.constraint(equalTo: root.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
    }

    func present(in window: NSWindow) { window.beginSheet(panel) }

    @objc private func save() {
        guard let status = TaskStatus.allCases[safe: statusPopup.indexOfSelectedItem] else { return }
        onSave?(titleField.stringValue, descriptionView.string, status)
        close()
    }

    @objc private func close() {
        panel.sheetParent?.endSheet(panel)
        Self.retained.removeAll { $0 === self }
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? { indices.contains(index) ? self[index] : nil }
}
