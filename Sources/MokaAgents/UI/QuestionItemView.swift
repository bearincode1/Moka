import AppKit
import MokaCore

/// The questions an agent asks, in the transcript: each with its options as radio or checkbox rows and, where the
/// agent takes one, a field for an answer of the user's own. Once answered it shrinks to the questions and answers.
@MainActor final class QuestionItemView: CardView, TranscriptItemView, NSTextFieldDelegate {
    private let stack = NSStackView()
    private let sendButton = FolioButton(.primary, title: "Send answer", compact: true)
    private let skipButton = FolioButton(.quiet, title: "Skip", compact: true)
    /// "NEEDS YOU" while the questions wait for the user.
    private let stamp = StatusStamp(text: "Needs you")
    private var questionID: UUID?
    private var form: QuestionForm?
    private var answers: [FormAnswer] = []
    private var open = false
    private var context: TranscriptContext?
    private var rows: [[QuestionOptionRow]] = []
    private var previews: [TextBlock?] = []
    private var fields: [NSTextField?] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = TX.s3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
        ])
        sendButton.target = self; sendButton.action = #selector(send)
        skipButton.target = self; skipButton.action = #selector(skip)
        skipButton.toolTip = "Let the agent go on without an answer"
    }
    required init?(coder: NSCoder) { fatalError() }

    override func refresh() {
        super.refresh()
        let t = ChromeTheme.current(for: self)
        layer?.borderColor = (open ? t.accent : t.hairline).cgColor
    }

    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .question(let id, let form, let outcome) = item else { return }
        questionID = id
        self.form = form
        self.context = context
        open = outcome == nil
        let draft = context.questionDraft(id)
        answers = draft?.count == form.questions.count ? draft! : form.questions.map { _ in FormAnswer() }
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        rows = []; previews = []; fields = []
        if let outcome { showOutcome(form, outcome) } else { showQuestions(form) }
        refresh()
    }

    // MARK: Content

    private func label(_ s: String, _ font: NSFont, _ color: NSColor) -> TextBlock {
        let l = TextBlock()
        l.font = font; l.textColor = color; l.stringValue = s
        return l
    }

    private func add(_ v: NSView, gap: CGFloat? = nil) {
        if let gap, let last = stack.arrangedSubviews.last { stack.setCustomSpacing(gap, after: last) }
        stack.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func showQuestions(_ form: QuestionForm) {
        stack.addArrangedSubview(stamp)
        if let message = form.message { add(label(message, UI.Font.ui(13), TX.secondary), gap: 10) }
        for (i, q) in form.questions.enumerated() {
            let gap: CGFloat? = i > 0 ? TX.s5 : 10
            if !q.header.isEmpty { add(label(q.header, UI.Font.monoUI(12), TX.secondary), gap: gap) }
            add(label(q.text, UI.Font.heading(17), TX.text), gap: q.header.isEmpty ? gap : TX.s2)
            if !q.detail.isEmpty { add(label(q.detail, UI.Font.ui(13), TX.secondary), gap: TX.s2) }
            var group: [QuestionOptionRow] = []
            for (o, option) in q.options.enumerated() {
                let row = QuestionOptionRow(title: option.label, detail: option.detail, multiple: q.kind == .multiple) { [weak self] in
                    self?.choose(question: i, option: o)
                }
                add(row, gap: o == 0 ? TX.s3 : TX.s2)
                group.append(row)
            }
            rows.append(group)
            var preview: TextBlock?
            if q.options.contains(where: { $0.preview != nil }) {
                let p = label("", context?.codeFont ?? UI.Font.monoUI(UI.Font.body), TX.secondary)
                add(p)
                preview = p
            }
            previews.append(preview)
            var field: NSTextField?
            if q.isTyped || q.allowsOwnAnswer {
                let f: NSTextField = q.secret ? NSSecureTextField() : NSTextField()
                f.font = UI.Font.ui(14)
                f.bezelStyle = .roundedBezel
                f.placeholderString = q.isTyped ? (q.kind == .text ? "Your answer" : "A number") : "Or write your own answer"
                f.setAccessibilityLabel(q.text)
                f.stringValue = answers[i].text
                f.delegate = self
                f.translatesAutoresizingMaskIntoConstraints = false
                add(f)
                field = f
            }
            fields.append(field)
        }
        sendButton.title = form.questions.count == 1 ? "Send answer" : "Send answers"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [spacer, skipButton, sendButton])
        bar.orientation = .horizontal; bar.spacing = TX.s3
        add(bar, gap: TX.s4)
        sync()
    }

    private func showOutcome(_ form: QuestionForm, _ outcome: QuestionOutcome) {
        for (i, q) in form.questions.enumerated() {
            add(label(q.text, UI.Font.ui(13, .semibold), TX.text), gap: i > 0 ? TX.s4 : nil)
            let shown: String
            switch outcome {
            case .answered(let a): shown = a.indices.contains(i) && !a[i].isEmpty ? a[i] : "No answer"
            case .skipped: shown = "Skipped"
            case .cancelled: shown = "Cancelled"
            }
            add(label(shown, UI.Font.ui(13), TX.secondary), gap: TX.s1)
        }
    }

    private func sync() {
        guard let form else { return }
        for (i, q) in form.questions.enumerated() where rows.indices.contains(i) {
            for (o, row) in rows[i].enumerated() { row.isChosen = answers[i].picks.contains(q.options[o].value) }
            if let preview = previews[i] {
                let text = q.options.first { answers[i].picks.contains($0.value) && $0.preview != nil }?.preview
                preview.stringValue = text ?? ""
                preview.isHidden = text == nil
            }
        }
        sendButton.isEnabled = canSend
        sendButton.needsDisplay = true
    }

    private func changed() {
        if let questionID { context?.onQuestionDraft(questionID, answers) }
        sync()
    }

    // MARK: Actions

    var canSend: Bool { open && form?.content(answers) != nil }

    func choose(question i: Int, option o: Int) {
        guard open, let q = form?.questions[i] else { return }
        let value = q.options[o].value
        if q.kind == .multiple {
            let picked = answers[i].picks.contains(value)
            answers[i].picks = q.options.map(\.value).filter { $0 == value ? !picked : answers[i].picks.contains($0) }
        } else {
            answers[i] = FormAnswer(picks: [value])   // an option replaces the own answer, and the other way round
            fields[i]?.stringValue = ""
        }
        changed()
    }

    func type(_ text: String, question i: Int) {
        guard open, let q = form?.questions[i] else { return }
        answers[i].text = text
        if q.kind == .single, !answers[i].typed.isEmpty { answers[i].picks = [] }
        if fields[i]?.stringValue != text { fields[i]?.stringValue = text }
        changed()
    }

    @objc func send() {
        guard canSend, let questionID else { return }
        context?.onAnswerQuestion(questionID, answers)
    }

    @objc func skip() {
        guard open, let questionID else { return }
        context?.onAnswerQuestion(questionID, nil)
    }

    func controlTextDidChange(_ n: Notification) {
        guard let field = n.object as? NSTextField, let i = fields.firstIndex(where: { $0 === field }) else { return }
        type(field.stringValue, question: i)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)), canSend else { return false }
        send()
        return true
    }
}

/// One option: a radio or checkbox mark, the label and what choosing it means. Click, Space or Return chooses it.
@MainActor final class QuestionOptionRow: NSView {
    var isChosen = false { didSet { if isChosen != oldValue { refresh() } } }
    private let multiple: Bool
    private let onChoose: () -> Void
    private let mark = NSImageView()
    private var hovering = false { didSet { refresh() } }

    init(title: String, detail: String, multiple: Bool, onChoose: @escaping () -> Void) {
        self.multiple = multiple
        self.onChoose = onChoose
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = UI.Radius.medium
        layer?.borderWidth = 1
        func text(_ s: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: s)
            l.font = font; l.textColor = color; l.isSelectable = false
            l.setContentCompressionResistancePriority(.init(250), for: .horizontal)
            return l
        }
        var lines = [text(title, UI.Font.ui(14, .medium), TX.text)]
        if !detail.isEmpty { lines.append(text(detail, UI.Font.ui(13), TX.secondary)) }
        let column = NSStackView(views: lines)
        column.orientation = .vertical; column.alignment = .leading; column.spacing = TX.s1
        for v in [mark, column] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            mark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            mark.centerYAnchor.constraint(equalTo: lines[0].centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: 16), mark.heightAnchor.constraint(equalToConstant: 16),
            column.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: 8),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            column.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(multiple ? .checkBox : .radioButton)
        setAccessibilityLabel(detail.isEmpty ? title : "\(title), \(detail)")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        let t = ChromeTheme.current(for: self)
        layer?.backgroundColor = (isChosen ? t.selectionWash : hovering ? t.hoverWash : t.document).cgColor
        layer?.borderColor = (isChosen ? t.accent : t.hairline).cgColor
        let symbol = multiple ? (isChosen ? "checkmark.square.fill" : "square") : (isChosen ? "largecircle.fill.circle" : "circle")
        mark.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        mark.contentTintColor = isChosen ? t.accent : t.secondaryText
        setAccessibilityValue(isChosen ? 1 : 0)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    /// The whole row is the target, its labels included.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) { onChoose() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill() }
    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(event.keyCode) { onChoose() } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool { onChoose(); return true }
}

/// The Folio status stamp: JetBrains Mono 12, upper case, accent ink in a 1-pt accent frame (radius 4).
/// Its text stays readable by VoiceOver.
@MainActor final class StatusStamp: NSView {
    let label = NSTextField(labelWithString: "")
    init(text: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        label.stringValue = text.uppercased()
        label.isSelectable = true
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
        setAccessibilityElement(false)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    func refresh() {
        let t = ChromeTheme.current(for: self)
        label.font = UI.Font.monoUI(12)
        label.textColor = t.accent
        layer?.borderWidth = 1
        layer?.borderColor = t.accent.cgColor
        layer?.cornerRadius = UI.Radius.small
    }
}
