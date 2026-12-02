import AppKit

/// Bottom status bar: tool-window buttons on the left, status info on the right.
@MainActor
final class StatusBar: NSView {
    enum Tool: String, CaseIterable { case terminal = "Terminal", find = "Find", problems = "Problems", git = "Git", database = "Database", debug = "Debug", tests = "Tests", review = "Pull Requests" }

    var onTool: ((Tool) -> Void)?
    var onBranchClick: (() -> Void)?
    var onServerClick: (() -> Void)?

    private let toolsStack = NSStackView()
    private let infoStack = NSStackView()
    private var toolButtons: [Tool: NSButton] = [:]
    let branch = NSButton(title: "", target: nil, action: nil)
    let progress = NSTextField(labelWithString: "")
    let blame = NSTextField(labelWithString: "")
    let server = NSButton(title: "", target: nil, action: nil)
    let problems = NSTextField(labelWithString: "")
    let position = NSTextField(labelWithString: "")
    let language = NSTextField(labelWithString: "")
    let indent = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        toolsStack.orientation = .horizontal
        toolsStack.spacing = 2
        infoStack.orientation = .horizontal
        infoStack.spacing = 14
        for t in Tool.allCases {
            let b = NSButton(title: t.rawValue, target: self, action: #selector(toolTapped(_:)))
            b.bezelStyle = .recessed
            b.setButtonType(.pushOnPushOff)
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.image = NSImage(systemSymbolName: Self.symbol(t), accessibilityDescription: nil)
            b.imagePosition = .imageLeading
            b.identifier = .init(t.rawValue)
            toolButtons[t] = b
            toolsStack.addArrangedSubview(b)
        }
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for b in [branch, server] {
            b.isBordered = false
            b.font = .systemFont(ofSize: 11)
            b.contentTintColor = .secondaryLabelColor
            b.imagePosition = .imageLeading
        }
        branch.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
        branch.target = self; branch.action = #selector(branchTapped)
        branch.toolTip = "Switch worktree (⌃⌘T)"
        server.target = self; server.action = #selector(serverTapped)
        blame.lineBreakMode = .byTruncatingTail
        blame.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for l in [progress, blame, problems, position, language, indent] {
            l.font = .systemFont(ofSize: 11)
            l.textColor = .secondaryLabelColor
        }
        for v in [spinner, progress, blame, server, problems, branch, position, language, indent] as [NSView] { infoStack.addArrangedSubview(v) }
        for v in [toolsStack, infoStack] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        let sep = NSBox(); sep.boxType = .separator; sep.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sep)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            sep.topAnchor.constraint(equalTo: topAnchor),
            sep.leadingAnchor.constraint(equalTo: leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: trailingAnchor),
            toolsStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            toolsStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            infoStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            infoStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            infoStack.leadingAnchor.constraint(greaterThanOrEqualTo: toolsStack.trailingAnchor, constant: 12),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func symbol(_ t: Tool) -> String {
        switch t {
        case .terminal: return "terminal"
        case .find: return "magnifyingglass"
        case .problems: return "exclamationmark.triangle"
        case .git: return "arrow.triangle.branch"
        case .database: return "cylinder.split.1x2"
        case .debug: return "ladybug"
        case .tests: return "checkmark.seal"
        case .review: return "arrow.triangle.pull"
        }
    }

    func setActiveTool(_ tool: Tool?) {
        for (t, b) in toolButtons { b.state = t == tool ? .on : .off }
    }

    func setBusy(_ busy: Bool) { busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil) }

    @objc private func toolTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let t = Tool(rawValue: id) else { return }
        onTool?(t)
    }
    @objc private func branchTapped() { onBranchClick?() }
    @objc private func serverTapped() { onServerClick?() }
}
