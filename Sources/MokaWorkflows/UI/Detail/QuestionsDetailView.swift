import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore

// MARK: - Questions

/// A scroll view's document that lays out from the top.
@MainActor private final class TopAlignedView: NSView { override var isFlipped: Bool { true } }

/// A step waiting for answers to its clarifying questions, one question at a time: the question and what it decides,
/// its options as radio rows (the recommended one chosen to start with), Other… for the user's own answer and, while
/// the step may ask another round, Ask back for a question of theirs. Back and Next move between the questions; the
/// last page reviews the answers (and whether the step may ask a follow-up round) before Send. Skip the rest sends
/// what is chosen so far, the recommendations for the others. Controls work while the runner takes answers; the
/// choices are kept when an answer is not taken.
@MainActor final class QuestionsDetailView: NSView, NSTextFieldDelegate {
    enum Choice: Equatable { case option(Int), other, askBack }

    let key: String
    let questions: [WorkflowQuestion]
    private let runID: UUID
    private let runner: WorkflowRunner
    private let title: String
    private let note: String?
    private let rounds: [QuestionRound]
    /// Rounds the step may still ask after this one, if the user lets it.
    private let roundsLeft: Int

    private(set) var page = 0
    private(set) var choices: [Choice]
    private var otherTexts: [String]
    private var askTexts: [String]
    private var followUps = true

    private let titleLabel = lineLabel(font: WF.heading(19), color: RV.text)
    private let countLabel = lineLabel(font: WF.text(11.5, .semibold), color: RV.secondary)
    private lazy var countChip = ChipView(countLabel)
    private let roundLabel = lineLabel(font: WF.text(12), color: RV.secondary)
    private let progress = QuestionProgress()
    private let stack = NSStackView()
    private let scroll = FlatScrollView()
    private let stateLabel = lineLabel(font: WF.text(12), color: RV.secondary)
    private let skipButton = WorkflowButton(title: "Skip the rest", target: nil, action: nil)
    private let backButton = WorkflowButton(title: "Back", symbol: "chevron.left", target: nil, action: nil)
    private let nextButton = WorkflowButton(title: "Next", style: .primary, target: nil, action: nil)
    private lazy var followSwitch = WorkflowSwitch(title: "Let \(title) ask a follow-up round if it needs to",
                                                   target: self, action: #selector(followToggled))
    private weak var focusField: NSTextField?

    init(runner: WorkflowRunner, runID: UUID, key: String, title: String, questions: [WorkflowQuestion],
         note: String? = nil, rounds: [QuestionRound] = [], roundsLeft: Int = 0) {
        self.runner = runner
        self.runID = runID
        self.key = key
        self.title = title
        self.questions = questions
        self.note = note
        self.rounds = rounds
        self.roundsLeft = roundsLeft
        choices = questions.map { q in q.recommendedIndex.map(Choice.option) ?? .other }
        otherTexts = Array(repeating: "", count: questions.count)
        askTexts = Array(repeating: "", count: questions.count)
        super.init(frame: .zero)
        build()
        render()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The step's execution as RunView shows it: its questions, note, earlier rounds and the rounds left.
    convenience init(runner: WorkflowRunner, runID: UUID, key: String, title: String, execution: NodeExecution) {
        self.init(runner: runner, runID: runID, key: key, title: title, questions: execution.questions ?? [],
                  note: execution.questionsNote, rounds: execution.questionRounds,
                  roundsLeft: max(0, StepText.maxQuestionRounds - execution.questionRounds.count - 1))
    }

    func update() {
        let answerable = canAnswer
        stateLabel.stringValue = answerable ? (onReview ? "↩ send" : "↩ next · ⌘↩ send now") : waitingForBranchesNote
        for b in [skipButton, nextButton] { b.isEnabled = answerable }
    }

    // MARK: Test hooks

    var questionTexts: [String] { questions.map(\.text) }
    var sendEnabled: Bool { nextButton.isEnabled }
    var skipEnabled: Bool { skipButton.isEnabled }
    var stateText: String { stateLabel.stringValue }
    var nextTitle: String { nextButton.title }
    var countText: String { countLabel.stringValue }
    var roundText: String { roundLabel.stringValue }
    var askBackOffered: Bool { roundsLeft > 0 }
    var onReview: Bool { page == questions.count }
    /// The answers Send would give, in question order.
    var answers: [QuestionAnswer] {
        questions.indices.map { i in
            switch choices[i] {
            case .option(let o): .text(questions[i].options[o].label)
            case .other: otherTexts[i].isEmpty ? .guess : .text(otherTexts[i])
            case .askBack: askTexts[i].isEmpty ? .guess : .askBack(askTexts[i])
            }
        }
    }
    func choose(_ i: Int, _ choice: Choice) { choices[i] = choice; render() }
    func setAnswer(_ i: Int, _ s: String) { choices[i] = .other; otherTexts[i] = s; render() }
    func setAskBack(_ i: Int, _ s: String) { choices[i] = .askBack; askTexts[i] = s; render() }
    func setFollowUps(_ on: Bool) { followUps = on; render() }
    func tapNext() { nextTapped() }
    func tapBack() { backTapped() }
    func tapSkip() { skipTapped() }
    /// Sends the answers as they stand, from any page.
    func tapSend() { send() }

    // MARK: Actions

    /// Whether the runner takes answers now: the step waits and no walker runs (a step in a parallel branch waits for
    /// its siblings first).
    private var canAnswer: Bool { runner.canAnswerQuestions(runID, key: key) }

    private func send() {
        runner.answerQuestions(runID, key: key, answers: answers, followUps: roundsLeft > 0 && followUps)
    }

    @objc private func nextTapped() {
        if onReview { return send() }
        page += 1
        render()
    }
    @objc private func backTapped() {
        guard page > 0 else { return }
        page -= 1
        render()
    }
    @objc private func skipTapped() { send() }
    @objc private func followToggled() { followUps = followSwitch.state == .on }
    @objc private func askBackTapped() {
        choices[page] = choices[page] == .askBack ? (questions[page].recommendedIndex.map(Choice.option) ?? .other) : .askBack
        render()
    }

    func controlTextDidChange(_ n: Notification) {
        guard let field = n.object as? NSTextField, questions.indices.contains(page) else { return }
        if choices[page] == .askBack { askTexts[page] = field.stringValue } else { otherTexts[page] = field.stringValue }
    }

    // MARK: Pages

    private func render() {
        titleLabel.stringValue = executionCaption(title, key: key)
        countLabel.stringValue = onReview ? "Review" : "Question \(page + 1) of \(questions.count)"
        let round = rounds.count + 1
        roundLabel.stringValue = rounds.isEmpty && roundsLeft == 0 ? "" : "Round \(round) of \(round + roundsLeft)"
        progress.set(count: questions.count, current: page)
        backButton.isHidden = page == 0
        skipButton.isHidden = onReview
        nextButton.title = onReview ? "Send answers" : "Next"
        nextButton.symbol = onReview ? "paperplane.fill" : nil

        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        focusField = nil
        if onReview { reviewPage() } else { questionPage(page) }
        update()
        if let focusField { DispatchQueue.main.async { [weak self, weak focusField] in
            guard let focusField, focusField.window != nil else { return }
            self?.window?.makeFirstResponder(focusField)
        } }
    }

    private func add(_ v: NSView, after spacing: CGFloat? = nil) {
        stack.addArrangedSubview(v)
        if let spacing, let previous = stack.arrangedSubviews.dropLast().last { stack.setCustomSpacing(spacing, after: previous) }
    }

    private func questionPage(_ i: Int) {
        let q = questions[i]
        if i == 0, let note { add(noteCard(note)) }
        add(WrapLabel(q.text, font: WF.heading(18), color: RV.text), after: 16)
        if !q.why.isEmpty { add(WrapLabel(q.why, font: WF.text(12.5), color: RV.secondary)) }
        var first = true
        for (o, option) in q.options.enumerated() {
            let row = OptionRow(title: option.label, detail: option.detail, recommended: option.recommended,
                                selected: choices[i] == .option(o)) { [weak self] in self?.choose(i, .option(o)) }
            add(row, after: first ? 14 : 8)
            first = false
        }
        add(OptionRow(title: "Other…", detail: "Write your own answer.", recommended: false,
                      selected: choices[i] == .other) { [weak self] in self?.choose(i, .other) }, after: first ? 14 : 8)
        if choices[i] == .other { add(field(otherTexts[i], placeholder: "Your answer"), after: 8) }

        guard roundsLeft > 0 else { return }
        if choices[i] == .askBack {
            add(WrapLabel("Your question goes back to \(title) with the other answers; it replies before asking again.",
                          font: WF.text(12), color: RV.secondary), after: 14)
            add(field(askTexts[i], placeholder: "Ask \(title) something about this question"), after: 6)
        }
        let ask = WorkflowButton(title: choices[i] == .askBack ? "Answer instead" : "Ask back instead",
                                 symbol: choices[i] == .askBack ? "arrow.uturn.backward" : "bubble.left",
                                 size: .small, target: self, action: #selector(askBackTapped))
        add(leading(ask), after: choices[i] == .askBack ? 8 : 14)
    }

    private func reviewPage() {
        if let note { add(noteCard(note)) }
        add(WrapLabel("Your answers", font: WF.heading(18), color: RV.text), after: 16)
        for (i, q) in questions.enumerated() {
            add(ReviewRow(number: i + 1, question: q.text, answer: summary(i), askedBack: choices[i] == .askBack) {
                [weak self] in self?.page = i; self?.render()
            }, after: i == 0 ? 12 : 6)
        }
        if roundsLeft > 0 {
            followSwitch.state = followUps ? .on : .off
            add(leading(followSwitch), after: 16)
        }
        if !rounds.isEmpty {
            add(sectionTitle("Earlier rounds"), after: 22)
            for (r, round) in rounds.enumerated() {
                let lines = round.questions.map { q in
                    "\(q.text) — \(q.askedBack ? "asked back: " : "")\(q.answer ?? q.guess)"
                }
                add(WrapLabel("Round \(r + 1)\n" + lines.map { "• " + $0 }.joined(separator: "\n"),
                              font: WF.text(12), color: RV.secondary), after: 8)
            }
        }
    }

    /// What question `i`'s answer reads as on the review page.
    private func summary(_ i: Int) -> String {
        switch answers[i] {
        case .guess: questions[i].guess.isEmpty ? "No answer: \(title) decides" : "\(questions[i].guess) (recommended)"
        case .text(let t): t
        case .askBack(let t): t
        }
    }

    private func noteCard(_ text: String) -> NSView {
        let card = WFCard(fill: { $0.isDark ? $0.fill : $0.editor })
        let caption = lineLabel("\(title) replied", font: WF.text(11.5, .semibold), color: RV.secondary)
        let body = WrapLabel(text, font: WF.text(12.5), color: RV.text)
        let inner = NSStackView(views: [caption, body])
        inner.orientation = .vertical
        inner.alignment = .width
        inner.spacing = 4
        inner.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        pin(inner, to: card)
        return card
    }

    private func field(_ text: String, placeholder: String) -> NSTextField {
        let f = WorkflowField()
        f.font = WF.text(13)
        f.stringValue = text
        f.placeholderString = placeholder
        f.delegate = self
        f.setAccessibilityLabel(placeholder)
        focusField = f
        return f
    }

    private func leading(_ v: NSView) -> NSView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [v, spacer])
        row.orientation = .horizontal
        return row
    }

    // MARK: Layout

    private func build() {
        for (b, action) in [(skipButton, #selector(skipTapped)), (backButton, #selector(backTapped)),
                            (nextButton, #selector(nextTapped))] {
            b.target = self
            b.action = action
        }
        nextButton.keyEquivalent = "\r"
        skipButton.keyEquivalent = "\r"
        skipButton.keyEquivalentModifierMask = .command

        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        let document = TopAlignedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let bar = detailBar([titleLabel, countChip], [roundLabel])
        bar.edgeInsets = NSEdgeInsets(top: 16, left: 22, bottom: 6, right: 18)
        let actions = detailBar([stateLabel], [skipButton, backButton, nextButton])
        actions.edgeInsets = NSEdgeInsets(top: 10, left: 22, bottom: 10, right: 14)
        let divider = ThemedView()
        divider.fill = WF.rimFill
        for v in [bar, progress, scroll, divider, actions] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let column = stack.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -48)
        column.priority = .init(490) // under a window's own size: the column follows the pane, not the other way
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            progress.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10),
            progress.centerXAnchor.constraint(equalTo: centerXAnchor),
            progress.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.topAnchor.constraint(equalTo: progress.bottomAnchor, constant: 18),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor), divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            actions.topAnchor.constraint(equalTo: divider.bottomAnchor),
            actions.leadingAnchor.constraint(equalTo: leadingAnchor), actions.trailingAnchor.constraint(equalTo: trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 640), column,
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -16),
        ])
    }
}

// MARK: - Progress

/// One capsule per question: answered ones green, the current one in the accent, the rest a soft fill. All green on
/// the review page.
@MainActor final class QuestionProgress: NSView {
    private var count = 0
    private var current = 0

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 5).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(count: Int, current: Int) {
        self.count = count
        self.current = current
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard count > 0 else { return }
        let gap: CGFloat = 6
        let w = (bounds.width - gap * CGFloat(count - 1)) / CGFloat(count)
        for i in 0..<count {
            let r = NSRect(x: CGFloat(i) * (w + gap), y: 0, width: w, height: bounds.height)
            let color: NSColor = i < current ? RV.green : i == current ? RV.accent : WF.resolve(WF.fillStrong, for: self)
            color.setFill()
            NSBezierPath(roundedRect: r, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// MARK: - Option row

/// A radio row: the dot, the option's label (with a Recommended tag) and what choosing it means. The chosen row has an
/// accent rim on a soft accent fill.
@MainActor final class OptionRow: NSView {
    private(set) var selected: Bool
    private let onClick: () -> Void
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private let dot = RadioDot()

    init(title: String, detail: String, recommended: Bool, selected: Bool, onClick: @escaping () -> Void) {
        self.selected = selected
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        dot.on = selected

        let titleLabel = WrapLabel(title, font: WF.text(13.5, .medium), color: RV.text)
        var titleViews: [NSView] = [titleLabel]
        if recommended {
            let tag = lineLabel("Recommended", font: WF.text(11, .semibold), color: RV.accent)
            tag.setContentCompressionResistancePriority(.required, for: .horizontal)
            tag.setContentHuggingPriority(.required, for: .horizontal)
            titleViews.append(tag)
        }
        let titleRow = NSStackView(views: titleViews)
        titleRow.orientation = .horizontal
        titleRow.alignment = .firstBaseline
        titleRow.spacing = 8
        var textViews: [NSView] = [titleRow]
        if !detail.isEmpty { textViews.append(WrapLabel(detail, font: WF.text(12), color: RV.secondary)) }
        let text = NSStackView(views: textViews)
        text.orientation = .vertical
        text.alignment = .width
        text.spacing = 3
        let row = NSStackView(views: [dot, text])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 12
        row.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        pin(row, to: self)
        // A top-aligned row does not hold its bottom inset by itself.
        text.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -12).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
        setAccessibilityValue(selected)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityPerformPress() -> Bool { onClick(); return true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let r = WF.controlRadius + 2
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: r, yRadius: r)
        if selected {
            t.accent.withAlphaComponent(t.isDark ? 0.16 : 0.09).setFill()
        } else {
            WF.resolve(hovering ? WF.fillStrong : WF.field, for: self).setFill()
        }
        path.fill()
        (selected ? t.accent : WF.resolve(WF.rim, for: self)).setStroke()
        path.lineWidth = selected ? 1.5 : 1
        path.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// A radio button's dot: a ring, filled in the accent when on.
@MainActor final class RadioDot: NSView {
    var on = false { didSet { needsDisplay = true } }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 16), heightAnchor.constraint(equalToConstant: 18)])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let ring = NSRect(x: 0.75, y: bounds.height - 16.75, width: 15.5, height: 15.5)
        let path = NSBezierPath(ovalIn: ring)
        if on {
            t.accent.setFill()
            path.fill()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: ring.insetBy(dx: 5, dy: 5)).fill()
        } else {
            WF.resolve(WF.field, for: self).setFill()
            path.fill()
            t.secondaryText.withAlphaComponent(0.6).setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// MARK: - Review row

/// A question and its answer on the review page; a click goes back to the question.
@MainActor final class ReviewRow: NSView {
    private let onClick: () -> Void
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(number: Int, question: String, answer: String, askedBack: Bool, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        let badge = lineLabel("\(number)", font: WF.text(11, .bold), color: RV.green)
        badge.alignment = .center
        let badgeBox = WFCard(fill: { $0.isDark ? $0.fill : $0.panel }, radius: 10)
        pin(badge, to: badgeBox)
        NSLayoutConstraint.activate([badgeBox.widthAnchor.constraint(equalToConstant: 20),
                                     badgeBox.heightAnchor.constraint(equalToConstant: 20)])
        let q = WrapLabel(question, font: WF.text(13, .semibold), color: RV.text)
        let a = WrapLabel(askedBack ? "Asks back: \(answer)" : answer, font: WF.text(12.5),
                          color: askedBack ? RV.accent : RV.secondary)
        let text = NSStackView(views: [q, a])
        text.orientation = .vertical
        text.alignment = .width
        text.spacing = 3
        let edit = NSImageView()
        edit.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: "Change")
        edit.contentTintColor = RV.secondary
        let row = NSStackView(views: [badgeBox, text, edit])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 12
        row.edgeInsets = NSEdgeInsets(top: 11, left: 12, bottom: 11, right: 12)
        pin(row, to: self)
        text.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -11).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(question): \(answer)")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityPerformPress() -> Bool { onClick(); return true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let r = WF.controlRadius + 2
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: r, yRadius: r)
        WF.resolve(hovering ? WF.fillStrong : WF.fill, for: self).setFill()
        path.fill()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
