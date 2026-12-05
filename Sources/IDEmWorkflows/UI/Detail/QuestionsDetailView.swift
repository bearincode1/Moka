import AppKit
import IDEmAgents
import IDEmCodeReview
import IDEmCore

// MARK: - Questions

/// A scroll view's document that lays out from the top.
@MainActor private final class TopAlignedView: NSView { override var isFlipped: Bool { true } }

/// A step waiting for answers to its clarifying questions: one field per question (the question as its label, the
/// step's guess as placeholder), Use your best guesses (sends no answers: the guesses) and Send (an empty field sends
/// its guess), enabled while the runner takes answers. The fields keep their text when an answer is not taken.
@MainActor final class QuestionsDetailView: NSView {
    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let title: String
    private let questions: [WorkflowQuestion]
    private let captionLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let stateLabel = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let fields: [NSTextField]
    private let guessesButton = FlatButton(title: "Use your best guesses", style: .secondary, size: .small, target: nil,
                                           action: nil)
    private let sendButton = FlatButton(title: "Send", style: .primary, size: .small, target: nil, action: nil)

    init(runner: WorkflowRunner, runID: UUID, key: String, title: String, questions: [WorkflowQuestion]) {
        self.runner = runner
        self.runID = runID
        self.key = key
        self.title = title
        self.questions = questions
        fields = questions.map { q in
            let f = NSTextField()
            f.font = RV.sans(UI.Font.base)
            f.bezelStyle = .roundedBezel
            f.placeholderString = q.guess
            f.setAccessibilityLabel(q.text)
            return f
        }
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(title, key: key)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update() {
        let answerable = canAnswer
        stateLabel.stringValue = answerable
            ? "\(title) has questions. Leave a field empty to use its guess."
            : "Waiting for the other branches to finish before you can answer."
        guessesButton.isEnabled = answerable
        sendButton.isEnabled = answerable
    }

    // MARK: Test hooks

    var questionTexts: [String] { questions.map(\.text) }
    var placeholders: [String] { fields.map { $0.placeholderString ?? "" } }
    var answers: [String] { fields.map(\.stringValue) }
    var sendEnabled: Bool { sendButton.isEnabled }
    var bestGuessesEnabled: Bool { guessesButton.isEnabled }
    var stateText: String { stateLabel.stringValue }
    func setAnswer(_ i: Int, _ s: String) { fields[i].stringValue = s }
    func tapSend() { sendTapped() }
    func tapBestGuesses() { guessesTapped() }

    // MARK: Content

    /// Whether the runner takes answers now: the step waits and no walker runs (a step in a parallel branch waits for
    /// its siblings first).
    private var canAnswer: Bool { runner.canAnswerQuestions(runID, key: key) }

    @objc private func sendTapped() { runner.answerQuestions(runID, key: key, answers: fields.map(\.stringValue)) }

    @objc private func guessesTapped() {
        runner.answerQuestions(runID, key: key, answers: Array(repeating: nil, count: questions.count))
    }

    // MARK: Layout

    private func build() {
        guessesButton.target = self
        guessesButton.action = #selector(guessesTapped)
        sendButton.target = self
        sendButton.action = #selector(sendTapped)

        var rows: [NSView] = []
        for (q, field) in zip(questions, fields) {
            rows.append(WrapLabel(q.text, font: RV.sans(UI.Font.base, .semibold), color: RV.text))
            rows.append(field)
        }
        let island = ReviewIsland(rows, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12), spacing: 6)
        for v in rows { v.widthAnchor.constraint(equalTo: island.widthAnchor, constant: -24).isActive = true }
        let document = TopAlignedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(island)
        let scroll = FlatScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let bar = detailBar([captionLabel], [])
        let actions = detailBar([stateLabel], [guessesButton, sendButton])
        for v in [bar, scroll, actions] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            actions.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 4),
            actions.leadingAnchor.constraint(equalTo: leadingAnchor), actions.trailingAnchor.constraint(equalTo: trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            island.topAnchor.constraint(equalTo: document.topAnchor),
            island.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 16),
            island.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -16),
            island.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8),
        ])
    }
}
