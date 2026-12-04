import AppKit
import IDEmCore
import IDEmTasks

@MainActor
final class TaskManagerPanel: ThemedView {
    var onCreate: (() -> Void)?
    var onEdit: ((TaskRecord) -> Void)?
    var onDelete: ((TaskRecord) -> Void)?
    var onMove: ((TaskRecord, TaskStatus) -> Void)?
    var onRequestMoves: ((TaskRecord) -> Void)?
    var onStartSession: ((TaskRecord) -> Void)?
    var onStartFlow: ((TaskRecord) -> Void)?
    /// Offers "Start Flow…" next to "Start Agent Session…" (the Flows plugin is on).
    var flowsAvailable = false { didSet { if flowsAvailable != oldValue { render() } } }
    var onOpenSession: ((UUID) -> Void)?
    var onRefresh: (() -> Void)?
    var onSourceChange: ((TaskSource) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "Task Manager")
    private let sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let statusLabel = NSTextField(labelWithString: "")
    private let addTaskButton = FlatButton(title: "＋ Task", style: .primary, target: nil, action: nil)
    private let columns = NSStackView()
    private var tasks: [TaskRecord] = []
    private var selectedSource: TaskSource = .local
    private var jiraEnabled = false
    private var displayedStatus = ""
    private var mainWindow: NSWindow? { window }

    override init(frame: NSRect) {
        super.init(frame: frame)
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        sourcePopup.addItems(withTitles: ["Local", "Jira"])
        sourcePopup.target = self
        sourcePopup.action = #selector(sourceChanged)
        addTaskButton.target = self
        addTaskButton.action = #selector(addTask)
        let refresh = FlatButton(title: "Refresh", style: .secondary, target: self, action: #selector(refreshBoard))
        let header = NSStackView(views: [titleLabel, sourcePopup, NSView(), statusLabel, refresh, addTaskButton])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        header.translatesAutoresizingMaskIntoConstraints = false

        columns.orientation = .horizontal
        columns.alignment = .top
        columns.distribution = .fillEqually
        columns.spacing = 10
        columns.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.documentView = columns
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            header.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            columns.widthAnchor.constraint(greaterThanOrEqualToConstant: 740),
            columns.heightAnchor.constraint(greaterThanOrEqualTo: scroll.heightAnchor),
        ])
        render()
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(tasks: [TaskRecord], source: TaskSource, jiraEnabled: Bool, status: String = "") {
        let changed = self.tasks != tasks || selectedSource != source || self.jiraEnabled != jiraEnabled || displayedStatus != status
        self.tasks = tasks
        selectedSource = source
        self.jiraEnabled = jiraEnabled
        displayedStatus = status
        sourcePopup.selectItem(at: source == .local ? 0 : 1)
        sourcePopup.item(at: 1)?.isEnabled = jiraEnabled
        addTaskButton.isEnabled = source == .local
        statusLabel.stringValue = status
        statusLabel.textColor = status.isEmpty ? .secondaryLabelColor : .systemOrange
        if changed { render() }
    }

    private func render() {
        columns.arrangedSubviews.forEach { columns.removeArrangedSubview($0); $0.removeFromSuperview() }
        for status in TaskStatus.allCases {
            let members = tasks.filter { $0.status == status }
            let heading = NSTextField(labelWithString: "\(status.title) · \(members.count)")
            heading.font = .systemFont(ofSize: 12, weight: .semibold)
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 7
            stack.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(heading)
            for task in members { stack.addArrangedSubview(card(task)) }
            if members.isEmpty {
                let empty = NSTextField(labelWithString: "No tasks")
                empty.font = .systemFont(ofSize: 11)
                empty.textColor = .tertiaryLabelColor
                stack.addArrangedSubview(empty)
            }
            stack.addArrangedSubview(NSView())
            let column = ThemedView()
            column.fill = { $0.panel }
            column.layer?.cornerRadius = 7
            column.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -8),
                stack.topAnchor.constraint(equalTo: column.topAnchor, constant: 9),
                stack.bottomAnchor.constraint(lessThanOrEqualTo: column.bottomAnchor, constant: -8),
                column.widthAnchor.constraint(greaterThanOrEqualToConstant: 175),
            ])
            columns.addArrangedSubview(column)
        }
    }

    private func card(_ task: TaskRecord) -> NSView {
        let name = NSTextField(labelWithString: task.title)
        name.font = .systemFont(ofSize: 12, weight: .medium)
        name.lineBreakMode = .byTruncatingTail
        let details = NSTextField(labelWithString: "\(task.key)  ·  \(task.description.replacingOccurrences(of: "\n", with: " ").prefix(64))")
        if task.statusMappingMissing, let status = task.sourceStatusName {
            details.stringValue = "Unmapped Jira status: \(status)"
        }
        details.font = .systemFont(ofSize: 10)
        details.textColor = .secondaryLabelColor
        details.lineBreakMode = .byTruncatingTail
        details.maximumNumberOfLines = 2
        let button = NSButton(title: "", target: nil, action: nil)
        button.isBordered = false
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(name)
        button.addSubview(details)
        name.translatesAutoresizingMaskIntoConstraints = false
        details.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 158),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 56),
            name.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 8),
            name.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -8),
            name.topAnchor.constraint(equalTo: button.topAnchor, constant: 7),
            details.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            details.trailingAnchor.constraint(equalTo: name.trailingAnchor),
            details.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 4),
            details.bottomAnchor.constraint(lessThanOrEqualTo: button.bottomAnchor, constant: -7),
        ])
        button.target = self
        button.action = #selector(taskClicked(_:))
        button.identifier = NSUserInterfaceItemIdentifier(task.id.uuidString)
        button.toolTip = "\(task.title)\n\(task.description)"
        let menu = NSMenu()
        if task.source == .local {
            menu.addItem(withTitle: "Edit…", action: #selector(editMenu(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Start Agent Session…", action: #selector(startMenu(_:)), keyEquivalent: "").target = self
        if flowsAvailable {
            menu.addItem(withTitle: "Start Flow…", action: #selector(startFlowMenu(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Change Status…", action: #selector(moveMenu(_:)), keyEquivalent: "").target = self
        if task.source == .local {
            menu.addItem(.separator())
            menu.addItem(withTitle: "Delete…", action: #selector(deleteMenu(_:)), keyEquivalent: "").target = self
        }
        for item in menu.items where item.action != nil { item.representedObject = item.representedObject ?? task.id.uuidString }
        button.menu = menu
        return button
    }

    private func task(for sender: Any?) -> TaskRecord? {
        guard let item = sender as? NSMenuItem, let id = item.representedObject as? String,
              let uuid = UUID(uuidString: id) else { return nil }
        return tasks.first { $0.id == uuid }
    }

    @objc private func sourceChanged() {
        selectedSource = sourcePopup.indexOfSelectedItem == 1 ? .jira : .local
        if selectedSource == .jira && !jiraEnabled { selectedSource = .local; sourcePopup.selectItem(at: 0) }
        onSourceChange?(selectedSource)
        onRefresh?()
    }
    @objc private func addTask() { if selectedSource == .local { onCreate?() } }
    @objc private func refreshBoard() { onRefresh?() }
    @objc private func taskClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let uuid = UUID(uuidString: id), let task = tasks.first(where: { $0.id == uuid }) else { return }
        showDetails(task)
    }
    private func showDetails(_ task: TaskRecord) {
        let alert = NSAlert()
        alert.messageText = task.title
        let mappingHint = task.statusMappingMissing ? "\n\nJira status ‘\(task.sourceStatusName ?? "Unknown")’ is unmapped. Configure it in Settings › Plugins." : ""
        alert.informativeText = "\(task.key) · \(task.sourceStatusName ?? task.status.title)\(mappingHint)\n\n\(task.description.isEmpty ? "No description" : task.description)"
        alert.addButton(withTitle: task.linkedSessionID == nil ? "Start Agent Session…" : "Open Agent Session")
        alert.addButton(withTitle: "Change Status…")
        alert.addButton(withTitle: task.source == .local ? "Edit…" : "Open in Jira")
        if flowsAvailable { alert.addButton(withTitle: "Start Flow…") }
        alert.addButton(withTitle: "Close")
        guard let window = mainWindow else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue {
                if let session = task.linkedSessionID { self.onOpenSession?(session) } else { self.onStartSession?(task) }
            } else if response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 1 {
                self.onRequestMoves?(task)
            } else if response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 2 {
                if task.source == .local { self.onEdit?(task) }
                else if let url = task.sourceURL { NSWorkspace.shared.open(url) }
            } else if self.flowsAvailable,
                      response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3 {
                self.onStartFlow?(task)
            }
        }
    }
    @objc private func editMenu(_ sender: NSMenuItem) { if let task = task(for: sender) { onEdit?(task) } }
    @objc private func startMenu(_ sender: NSMenuItem) { if let task = task(for: sender) { onStartSession?(task) } }
    @objc private func startFlowMenu(_ sender: NSMenuItem) { if let task = task(for: sender) { onStartFlow?(task) } }
    @objc private func deleteMenu(_ sender: NSMenuItem) { if let task = task(for: sender) { onDelete?(task) } }
    @objc private func moveMenu(_ sender: NSMenuItem) {
        if let task = task(for: sender) { onRequestMoves?(task) }
    }

    func showMoveOptions(for task: TaskRecord, statuses: [TaskStatus]) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Move \(task.key)"
        alert.informativeText = "Choose an available status transition."
        for status in statuses { alert.addButton(withTitle: status.title) }
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            guard statuses.indices.contains(index) else { return }
            self?.onMove?(task, statuses[index])
        }
    }
}
