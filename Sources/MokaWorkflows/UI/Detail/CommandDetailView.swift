import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore

// MARK: - Command

/// A command execution: the command line as run, its exit code (and "timed out") and its output, monospaced.
@MainActor final class CommandDetailView: NSView {
    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let node: CommandNode
    private let captionLabel = detailTitle()
    private let exitLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let timedOutTag = TagView("timed out", color: RV.orange)
    private let commandLabel = WrapLabel("", font: RV.mono(UI.Font.body), color: RV.text)
    private let text = StepDetailView.textView()
    private lazy var scroll = StepDetailView.scroll(text)
    let placeholder = DetailPlaceholder(font: RV.sans(UI.Font.base))
    private var execution: NodeExecution?
    private var shown = false

    init(runner: WorkflowRunner, runID: UUID, key: String, node: CommandNode) {
        self.runner = runner
        self.runID = runID
        self.key = key
        self.node = node
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(node.title ?? node.id, key: key)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(execution: NodeExecution?) {
        guard execution != self.execution || !shown else { return }
        shown = true
        self.execution = execution
        commandLabel.stringValue = runner.prompt(runID, key: key) ?? node.run
        var output = execution?.hasOutput == true ? runner.output(runID, key: key) : nil
        // A step that ran as a command handed on a digest; what the command printed follows it.
        // A command node handed on the last lines: the whole output is shown in their place.
        if execution?.hasOutput == true, let full = runner.fullOutput(runID, key: key), !full.isEmpty {
            let shown = Self.shown(full)
            output = execution?.ranCommand == true ? (output ?? "") + "\n\nFull output\n" + shown : shown
        }
        text.string = output ?? ""
        let finished = execution?.state == .done && execution?.exitCode != nil
        exitLabel.stringValue = finished ? "exit \(execution?.exitCode ?? 0)" : ""
        exitLabel.textColor = execution?.exitCode == 0 ? RV.green : RV.red
        timedOutTag.isHidden = !(finished && execution?.timedOut == true)
        let message: String?
        switch execution?.state {
        case .running?: message = "The command is running…"
        case .failed?: message = execution?.error ?? "The command could not run."
        case .done? where output?.isEmpty != false: message = "The command printed nothing."
        case .done?: message = nil
        case nil, .pending?: message = "The command has not run yet."
        case let state?: message = "\(WorkflowStyle.glyph(for: state)) \(state.rawValue)"
        }
        placeholder.stringValue = message ?? ""
        placeholder.isHidden = message == nil
        placeholder.working = execution?.state == .running
        scroll.isHidden = message != nil
    }

    /// A log of megabytes would hold the window while it is laid out: only its end is shown.
    static func shown(_ output: String, limit: Int = 400_000) -> String {
        guard output.utf8.count > limit else { return output }
        let end = String(decoding: output.utf8.suffix(limit), as: UTF8.self)
        let lines = end.firstIndex(of: "\n").map { end[end.index(after: $0)...] } ?? end[...]
        return "… the first \((output.utf8.count - limit) / 1000) KB are left out\n" + lines
    }

    // MARK: Test hooks

    var commandText: String { commandLabel.stringValue }
    var exitText: String { exitLabel.stringValue }
    var timedOutShown: Bool { !timedOutTag.isHidden }
    var shownOutput: String { text.string }
    var outputFont: NSFont? { text.font }

    // MARK: Layout

    private func build() {
        text.font = RV.mono(UI.Font.body)
        text.textColor = RV.text
        timedOutTag.isHidden = true
        let bar = detailBar([captionLabel], [timedOutTag, exitLabel])
        let island = ReviewIsland([commandLabel], insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12), spacing: 0)
        commandLabel.widthAnchor.constraint(equalTo: island.widthAnchor, constant: -24).isActive = true
        for v in [bar, island, scroll, placeholder] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            island.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 2),
            island.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            island.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: island.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            placeholder.topAnchor.constraint(equalTo: island.bottomAnchor, constant: 14),
            placeholder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            placeholder.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
        ])
    }
}
