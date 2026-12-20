import AppKit
import MokaCore

/// PhpStorm New UI status bar: navigation breadcrumbs on the left, editor info widgets on the right.
/// (Tool window buttons live on the stripes; branch/worktree lives in the main toolbar.)
@MainActor
final class StatusBar: ThemedView {
    convenience init() { self.init(frame: .zero) }
    /// Tool windows. The raw value is the title shown in headers and tooltips.
    enum Tool: String, CaseIterable {
        case project = "Project", git = "Commit", review = "Review"
        case terminal = "Terminal", find = "Find", problems = "Problems", tests = "Run", debug = "Debug"
        case database = "Database", agents = "Agents", taskManager = "Task Manager"
        case workflows = "Recipes"
        case containers = "Containers"

        /// The tool a saved title names. A title saved before its tool was renamed still finds the tool.
        init?(savedTitle: String) {
            switch savedTitle {
            case "Pull Requests": self = .review
            case "Workflows": self = .workflows
            default: self.init(rawValue: savedTitle)
            }
        }
    }

    var onTool: ((Tool) -> Void)?
    var onBranchClick: (() -> Void)?
    var onServerClick: (() -> Void)?

    private let infoStack = NSStackView()
    let breadcrumb = NSTextField(labelWithString: "")
    /// Kept for status text / automation; shown in the main toolbar's VCS widget, not here.
    let branch = FlatChipButton()
    let progress = NSTextField(labelWithString: "")
    let blame = NSTextField(labelWithString: "")
    let server = FlatChipButton()
    let problems = NSTextField(labelWithString: "")
    let position = NSTextField(labelWithString: "")
    let lineSeparator = NSTextField(labelWithString: "LF")
    let encoding = NSTextField(labelWithString: "UTF-8")
    let language = NSTextField(labelWithString: "")
    let indent = NSTextField(labelWithString: "")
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
        breadcrumb.font = UI.Font.ui(UI.Font.body)
        breadcrumb.textColor = .secondaryLabelColor
        breadcrumb.lineBreakMode = .byTruncatingHead
        breadcrumb.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for l in [progress, blame, problems, position, lineSeparator, encoding, language, indent] {
            l.font = UI.Font.ui(UI.Font.body)
            l.textColor = .secondaryLabelColor
        }
        blame.lineBreakMode = .byTruncatingTail
        blame.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progress.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [spinner, progress, blame, server, problems, position, lineSeparator, encoding, indent, language] as [NSView] {
            infoStack.addArrangedSubview(v)
        }
        for v in [breadcrumb, infoStack] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: max(30, UI.Control.small)),
            breadcrumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            breadcrumb.centerYAnchor.constraint(equalTo: centerYAnchor),
            infoStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            infoStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            infoStack.leadingAnchor.constraint(greaterThanOrEqualTo: breadcrumb.trailingAnchor, constant: 16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// "project › app › Models › User.php", PhpStorm's navigation path in the status bar.
    func setBreadcrumb(_ parts: [String]) {
        let s = NSMutableAttributedString()
        let t = ChromeTheme.current(for: self)
        for (i, p) in parts.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: "  ›  ", attributes: [.foregroundColor: t.secondaryText, .font: UI.Font.ui(UI.Font.body)])) }
            let last = i == parts.count - 1
            s.append(NSAttributedString(string: p, attributes: [.foregroundColor: last ? t.text : t.secondaryText, .font: UI.Font.ui(UI.Font.body)]))
        }
        breadcrumb.attributedStringValue = s
    }

    func setActiveTool(_ tool: Tool?) {}
    func setBusy(_ busy: Bool) { busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil) }

    @objc private func serverTapped() { onServerClick?() }
}
