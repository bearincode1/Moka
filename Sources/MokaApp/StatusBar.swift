import AppKit
import MokaCore

/// The Folio II status bar inside the main surface: branch and sync state, then the file's path, on the left; editor
/// info on the right. Inter 12 in the quiet ink, line icons.
@MainActor
final class StatusBar: ThemedView {
    convenience init() { self.init(frame: .zero) }
    /// Tool windows. The raw value is the title shown in headers and tooltips.
    enum Tool: String, CaseIterable {
        case project = "Project", git = "Commit", review = "Review"
        case terminal = "Terminal", find = "Find", problems = "Problems", tests = "Tests", debug = "Debug"
        case database = "Database", agents = "Agents", taskManager = "Task Manager"
        case workflows = "Recipes"
        case containers = "Containers"

        /// The tool a saved title names. A title saved before its tool was renamed still finds the tool.
        init?(savedTitle: String) {
            switch savedTitle {
            case "Pull Requests": self = .review
            case "Workflows": self = .workflows
            case "Run": self = .tests
            default: self.init(rawValue: savedTitle)
            }
        }
    }

    var onTool: ((Tool) -> Void)?
    var onBranchClick: (() -> Void)?
    var onServerClick: (() -> Void)?

    private let infoStack = NSStackView()
    let breadcrumb = NSTextField(labelWithString: "")
    /// The branch (and worktree count); opens the worktree switcher.
    let branch = FlatChipButton()
    /// "Synced", or what is ahead, behind or changed.
    let sync = NSTextField(labelWithString: "")
    private let leftStack = NSStackView()
    let progress = StatusLabel(labelWithString: "")
    let blame = StatusLabel(labelWithString: "")
    let server = FlatChipButton()
    let problems = StatusLabel(labelWithString: "")
    let position = StatusLabel(labelWithString: "")
    let lineSeparator = NSTextField(labelWithString: "LF")
    let encoding = NSTextField(labelWithString: "UTF-8")
    let language = StatusLabel(labelWithString: "")
    let indent = StatusLabel(labelWithString: "")
    let vim = StatusLabel(labelWithString: "")
    private let spinner = MokaLoadingView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        topBorder = true
        fill = { $0.editor }
        infoStack.orientation = .horizontal
        infoStack.spacing = 16
        spinner.isDisplayedWhenStopped = false
        spinner.widthAnchor.constraint(equalToConstant: UI.Icon.regular).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: UI.Icon.regular).isActive = true
        server.isBordered = false
        server.font = UI.Font.ui(UI.Font.body)
        server.target = self; server.action = #selector(serverTapped)
        breadcrumb.font = UI.Font.ui(12)
        breadcrumb.textColor = UI.secondaryText
        branch.image = FolioIcons.image("branch", size: 15)
        branch.imagePosition = .imageLeading
        branch.font = UI.Font.ui(12)
        branch.contentTintColor = UI.secondaryText
        branch.target = self; branch.action = #selector(branchTapped)
        branch.cell?.usesSingleLineMode = true
        branch.lineBreakMode = .byTruncatingMiddle   // a button wraps what doesn't fit otherwise
        branch.setContentCompressionResistancePriority(.init(400), for: .horizontal)
        sync.font = UI.Font.ui(12)
        sync.textColor = UI.secondaryText
        leftStack.orientation = .horizontal
        leftStack.spacing = 18
        for v in [branch, sync, breadcrumb] as [NSView] { leftStack.addArrangedSubview(v) }
        breadcrumb.isHidden = true   // the editor's path bar shows the file's path; kept for automation
        breadcrumb.lineBreakMode = .byTruncatingHead
        breadcrumb.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for l in [progress, blame, problems, position, lineSeparator, encoding, language, indent, vim] {
            l.font = UI.Font.ui(12)
            l.textColor = UI.secondaryText
        }
        blame.lineBreakMode = .byTruncatingTail
        blame.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progress.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [spinner, progress, vim, blame, server, problems, position, lineSeparator, encoding, indent, language] as [NSView] {
            infoStack.addArrangedSubview(v)
        }
        for v in [leftStack, infoStack] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: max(30, UI.Control.small)),
            leftStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            leftStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            infoStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            infoStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            infoStack.leadingAnchor.constraint(greaterThanOrEqualTo: leftStack.trailingAnchor, constant: 16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// "project › app › Models › User.php", PhpStorm's navigation path in the status bar.
    func setBreadcrumb(_ parts: [String]) {
        let s = NSMutableAttributedString()
        let t = ChromeTheme.current(for: self)
        for (i, p) in parts.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: "  ›  ", attributes: [.foregroundColor: t.mutedText, .font: UI.Font.ui(12)])) }
            let last = i == parts.count - 1
            s.append(NSAttributedString(string: p, attributes: [.foregroundColor: last ? t.text : t.secondaryText, .font: UI.Font.ui(12)]))
        }
        breadcrumb.attributedStringValue = s
    }

    func setActiveTool(_ tool: Tool?) {}
    func setBusy(_ busy: Bool) { busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil) }

    @objc private func serverTapped() { onServerClick?() }
    @objc private func branchTapped() { onBranchClick?() }

    /// The sync label for a branch: "Synced" when nothing is ahead, behind or changed.
    static func syncText(ahead: Int, behind: Int, changed: Int) -> String {
        var parts: [String] = []
        if ahead > 0 { parts.append("↑\(ahead)") }
        if behind > 0 { parts.append("↓\(behind)") }
        if changed > 0 { parts.append("\(changed) changed") }
        return parts.isEmpty ? "Synced" : parts.joined(separator: " · ")
    }
}

/// A text of the status bar: takes no room, nor the gap beside it, while it is empty.
final class StatusLabel: NSTextField {
    override var stringValue: String { didSet { isHidden = stringValue.isEmpty } }
}
