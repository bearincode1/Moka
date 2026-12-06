import AppKit
import IDEmAgents
import IDEmCodeReview
import IDEmCore

/// The Spec tab: the planner's questions form, or the rendered spec with Approve / Edit… / Ask for changes, earlier
/// versions, and an answer box under the spec's open questions.
@MainActor final class FlowSpecView: NSView {
    var onAnswer: (([String?]) -> Void)?
    var onApprove: (() -> Void)?
    /// Open the given spec version in the editor.
    var onEdit: ((Int) -> Void)?
    var onRequestChanges: ((String) -> Void)?
    /// Asks whether to approve a reply that does not look like a spec; true approves. Tests replace it.
    var confirmUnlikelySpec: (@escaping (Bool) -> Void) -> Void = { _ in }

    private let scroll = NSScrollView()
    private let column = NSStackView()
    private var flow: Flow?
    private var specText: (Int) -> String? = { _ in nil }
    private var version = 0
    private var askOpen = false
    private var signature = ""
    private(set) var questionFields: [NSTextField] = []
    private(set) var openAnswersView: NSTextView?
    private var feedbackView: NSTextView?
    private(set) var shownSpec = ""
    private(set) var versionTitles: [String] = []
    /// The latest spec awaiting approval has none of a spec's sections.
    private(set) var showsUnlikelySpecWarning = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        confirmUnlikelySpec = { [weak self] done in self?.unlikelySpecAlert(done) }
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 14
        column.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 24, right: 16)
        column.translatesAutoresizingMaskIntoConstraints = false
        let document = FlowFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(column)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        // The pane it fills is rounded: a system bezel would draw squared corners over them.
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: document.topAnchor), column.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: document.trailingAnchor), column.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Rebuilds only when what is shown changes, so text typed into the answer boxes survives unrelated updates.
    func update(flow: Flow?, spec: @escaping (Int) -> String?) {
        let switched = flow?.id != self.flow?.id
        if switched || (flow?.specVersions ?? 0) != (self.flow?.specVersions ?? 0) {
            version = flow?.specVersions ?? 0
            askOpen = false
        }
        self.flow = flow
        specText = spec
        let sig = flow.map { "\($0.id)|\($0.status)|\($0.specVersions)|\($0.questions.count)|\(version)|\(askOpen)" } ?? ""
        guard sig != signature || switched else { return }
        signature = sig
        rebuild()
    }

    /// Titles of the buttons on show (tests).
    var buttonTitles: [String] {
        func walk(_ v: NSView) -> [String] {
            guard !v.isHidden else { return [] }
            return ((v as? FlatButton).map { [$0.title] } ?? []) + v.subviews.flatMap(walk)
        }
        return walk(column)
    }

    // MARK: Building

    private func put(_ v: NSView) {
        v.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -(column.edgeInsets.left + column.edgeInsets.right)).isActive = true
    }

    private func rebuild() {
        column.arrangedSubviews.forEach { $0.removeFromSuperview() }
        questionFields = []; openAnswersView = nil; feedbackView = nil; shownSpec = ""; versionTitles = []
        guard let flow else { return }
        if flow.status == .needsUser(.questions) {
            put(questionsForm(flow))
        } else if flow.specVersions > 0 {
            buildSpec(flow)
        } else if case .planning = flow.status {
            put(statusRow("The planner is reading the code and writing the spec…", FlowFormat.stageCue(.running), textColor: RV.secondary))
        } else {
            put(statusRow("No spec yet.", FlowFormat.stageCue(.pending), textColor: RV.secondary))
        }
        column.layoutSubtreeIfNeeded()
    }

    private func questionsForm(_ flow: Flow) -> NSView {
        let island = ReviewIsland(spacing: 8)
        island.add(lineLabel("Planner has questions", font: RV.sans(UI.Font.title, .semibold), color: RV.text))
        island.add(WrapLabel("Answer what you can. A blank answer uses the planner's best guess, shown greyed in the field.",
                             font: RV.sans(UI.Font.body), color: RV.secondary))
        for (i, q) in flow.questions.enumerated() {
            let text = NSMutableAttributedString()
            text.append(RV.attributed("\(i + 1). ", RV.mono(12, bold: true), RV.accent))
            text.append(RV.attributed(q.text, RV.sans(UI.Font.base, .medium), RV.text))
            let label = WrapLabel("")
            label.attributedStringValue = text
            island.add(label)
            island.stack.setCustomSpacing(4, after: label)
            let field = NSTextField()
            field.placeholderAttributedString = NSAttributedString(string: q.guess, attributes: [
                .font: NSFontManager.shared.convert(RV.sans(UI.Font.base), toHaveTrait: .italicFontMask),
                .foregroundColor: RV.dim,
            ])
            field.stringValue = q.answer ?? ""
            field.font = RV.sans(UI.Font.base)
            field.bezelStyle = .roundedBezel
            questionFields.append(field)
            island.add(field)
            island.stack.setCustomSpacing(12, after: field)
        }
        island.add(buttonRow([
            FlatButton(title: "Use best guesses", style: .secondary, size: .small, target: self, action: #selector(useGuesses)),
            FlatButton(title: "Send answers", style: .primary, size: .small, target: self, action: #selector(sendAnswers)),
        ]))
        return island
    }

    private func buildSpec(_ flow: Flow) {
        let awaiting = flow.status == .needsUser(.specApproval)
        let latest = version == flow.specVersions
        // Version, state and actions on one line.
        var left: [NSView] = []
        if flow.specVersions > 1 {
            let picker = FlatPopUpButton()
            for v in stride(from: flow.specVersions, through: 1, by: -1) {
                picker.addItem(withTitle: v == flow.specVersions ? "Spec v\(v) · latest" : "Spec v\(v)")
                picker.lastItem?.tag = v
            }
            versionTitles = picker.itemTitles
            picker.selectItem(withTag: version)
            picker.target = self; picker.action = #selector(versionChosen(_:))
            left.append(picker)
        } else {
            versionTitles = ["Spec v1"]
            left.append(lineLabel("Spec v1", font: RV.mono(12, bold: true), color: RV.secondary))
        }
        let state: (String, NSColor)
        if !latest { state = ("EARLIER VERSION", RV.dim) }
        else if awaiting { state = ("AWAITING YOUR OK", RV.orange) }
        else if case .planning = flow.status { state = ("REVISING", RV.accent) }
        else { state = ("APPROVED", RV.green) }
        left.append(TagView(state.0, color: state.1))
        var buttons: [NSView] = []
        if awaiting && latest {
            buttons = [
                FlatButton(title: "Ask for changes", style: .secondary, size: .small, target: self, action: #selector(toggleAsk)),
                FlatButton(title: "Edit…", style: .secondary, size: .small, target: self, action: #selector(editTapped)),
                FlatButton(title: "Approve", style: .primary, size: .small, target: self, action: #selector(approveTapped)),
            ]
        } else if latest || awaiting {
            buttons = [FlatButton(title: "Open in Editor…", style: .secondary, size: .small, target: self, action: #selector(editTapped))]
        }
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: left + [spacer] + buttons)
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 8
        put(bar)

        if askOpen && awaiting && latest {
            let (box, text) = inputBox(placeholder: "What should change?")
            feedbackView = text
            let island = ReviewIsland([lineLabel("Ask for changes", font: RV.sans(UI.Font.base, .semibold), color: RV.text), box,
                                       buttonRow([FlatButton(title: "Cancel", style: .secondary, size: .small, target: self, action: #selector(toggleAsk)),
                                                  FlatButton(title: "Send to planner", style: .primary, size: .small, target: self, action: #selector(sendFeedback))])],
                                      spacing: 8)
            put(island)
        }

        let spec = specText(version) ?? "The spec file is missing."
        shownSpec = spec
        showsUnlikelySpecWarning = awaiting && latest && !FlowPrompts.looksLikeSpec(spec)
        if showsUnlikelySpecWarning {
            put(ReviewIsland([
                statusRow("This doesn't look like a spec", FlowFormat.stageCue(.needsUser)),
                WrapLabel("The planner's reply has no Goal, Approach or Changes section. It may have written the spec to a file instead. Ask for changes to get the spec here.",
                          font: RV.sans(UI.Font.body), color: RV.secondary),
            ], spacing: 6))
        }
        let body = SpecTextView()
        body.attributedText = MarkdownRenderer.render(spec, font: RV.sans(UI.Font.base), codeFont: RV.mono(UI.Font.body))
        put(ReviewIsland([body], insets: NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)))

        if awaiting && latest, Self.openQuestions(in: spec) != nil {
            let (box, text) = inputBox(placeholder: "Answer the open questions; the planner revises the spec with your answers.")
            openAnswersView = text
            let island = ReviewIsland([
                statusRow("Answer the open questions", FlowFormat.stageCue(.needsUser)), box,
                buttonRow([FlatButton(title: "Send answers", style: .primary, size: .small, target: self, action: #selector(sendOpenAnswersTapped))]),
            ], spacing: 8)
            put(island)
        }
    }

    private func buttonRow(_ buttons: [NSView]) -> NSView {
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [spacer] + buttons)
        row.orientation = .horizontal
        row.spacing = 8
        return row
    }

    private func inputBox(placeholder: String) -> (NSView, NSTextView) {
        let scroll = FlatScrollView()
        let text = PlaceholderTextView()
        text.placeholder = placeholder
        text.isRichText = false
        text.font = RV.sans(UI.Font.base)
        text.textColor = RV.text
        text.drawsBackground = false
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 76).isActive = true
        return (scroll, text)
    }

    /// The body of the spec's "Open questions" section, nil when it has none (or only "None").
    static func openQuestions(in spec: String) -> String? {
        var body: [String] = []
        var inside = false
        for line in spec.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#") {
                let heading = t.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces).lowercased()
                inside = heading.hasPrefix("open questions")
                continue
            }
            if inside { body.append(line) }
        }
        let text = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "-*. "))
        return text.isEmpty || plain == "none" || plain == "none." ? nil : text
    }

    // MARK: Actions

    @objc private func useGuesses() { onAnswer?(questionFields.map { _ in nil }) }
    @objc private func sendAnswers() {
        onAnswer?(questionFields.map { f in
            let s = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        })
    }
    @objc private func approveTapped() {
        guard showsUnlikelySpecWarning else { onApprove?(); return }
        confirmUnlikelySpec { [weak self] ok in if ok { self?.onApprove?() } }
    }
    func tapApprove() { approveTapped() }
    @objc private func editTapped() { onEdit?(version) }

    private func unlikelySpecAlert(_ done: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Approve a reply that doesn't look like a spec?"
        alert.informativeText = "The coder works from this text as written. It has none of a spec's sections."
        alert.addButton(withTitle: "Approve Anyway")
        alert.addButton(withTitle: "Cancel")
        let go: (NSApplication.ModalResponse) -> Void = { done($0 == .alertFirstButtonReturn) }
        if let window { alert.beginSheetModal(for: window, completionHandler: go) } else { go(alert.runModal()) }
    }
    @objc private func toggleAsk() { askOpen.toggle(); signature = ""; update(flow: flow, spec: specText) }
    @objc private func versionChosen(_ sender: NSPopUpButton) {
        version = sender.selectedTag()
        update(flow: flow, spec: specText)
    }
    @objc private func sendFeedback() {
        let s = feedbackView?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !s.isEmpty else { return }
        onRequestChanges?(s)
    }
    @objc private func sendOpenAnswersTapped() { submitOpenAnswers() }

    /// Sends the open-question answers as a change request.
    func submitOpenAnswers() {
        let s = openAnswersView?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !s.isEmpty else { return }
        onRequestChanges?("Answers to the open questions:\n\(s)")
    }
}

/// Read-only, selectable rich text that sizes itself to its width.
@MainActor final class SpecTextView: NSTextView {
    private var shownWidth: CGFloat = 0

    init() {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        tc.widthTracksTextView = true
        storage.addLayoutManager(lm)
        lm.addTextContainer(tc)
        super.init(frame: .zero, textContainer: tc)
        isEditable = false
        isSelectable = true
        drawsBackground = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        textContainerInset = .zero
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.init(250), for: .horizontal)
        setContentCompressionResistancePriority(.init(250), for: .horizontal)
    }
    override init(frame: NSRect, textContainer: NSTextContainer?) { super.init(frame: frame, textContainer: textContainer) }
    required init?(coder: NSCoder) { fatalError() }

    /// File links from the renderer have no target here; other links open normally.
    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL, url.scheme == MarkdownRenderer.fileScheme { return }
        super.clicked(onLink: link, at: charIndex)
    }

    var attributedText: NSAttributedString {
        get { attributedString() }
        set { textStorage?.setAttributedString(newValue); invalidateIntrinsicContentSize() }
    }

    override var intrinsicContentSize: NSSize {
        guard let lm = layoutManager, let tc = textContainer else { return super.intrinsicContentSize }
        let w = bounds.width > 1 ? bounds.width : 400
        if tc.size.width != w { tc.size = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude) }
        lm.ensureLayout(for: tc)
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(lm.usedRect(for: tc).height))
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = abs(newSize.width - shownWidth) > 0.5
        super.setFrameSize(newSize)
        if changed { shownWidth = newSize.width; invalidateIntrinsicContentSize() }
    }
}

/// A plain text view that draws a grey placeholder while empty.
@MainActor final class PlaceholderTextView: NSTextView {
    var placeholder = "" { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
        let rect = NSRect(x: x, y: textContainerInset.height, width: bounds.width - 2 * x, height: bounds.height)
        (placeholder as NSString).draw(in: rect, withAttributes: [.font: font ?? RV.sans(UI.Font.base), .foregroundColor: RV.dim])
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true }
}
