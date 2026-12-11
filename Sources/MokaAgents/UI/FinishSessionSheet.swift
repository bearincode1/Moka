import AppKit
import MokaCore
import MokaGit
import MokaGitUI
import MokaReview

/// "Finish session" sheet: push and open a PR/MR, merge locally, or discard.
@MainActor
public final class FinishSessionSheet: NSObject {
    private final class FormDocument: NSView { override var isFlipped: Bool { true } }

    private static var presented: [FinishSessionSheet] = []
    static var presentedSheets: [FinishSessionSheet] { presented }
    public var onFinished: ((FinishState) -> Void)?
    /// What the PR/MR description is written from, and the agent that writes it (a fresh one per call). Set by the host
    /// before presenting; the writer starts then. nil keeps the plain default body.
    public var describe: ((UUID) async -> (context: PRContext, agent: PRWriterAgent?))? {
        didSet { if describe != nil { startWriter(force: false) } }
    }
    private var writerTask: Task<Void, Never>?
    private var writerAgent: PRWriterAgent?
    /// What the sheet last put in the fields: a field that no longer holds it was edited by the user.
    private var placedTitle = ""
    private var placedBody = ""
    private let writerSpinner = NSProgressIndicator()
    private let writerStatus = NSTextField(labelWithString: "Writing description…")
    private let regenerateButton = NSButton(title: "Regenerate", target: nil, action: nil)
    private let writerNoteLabel = NSTextField(wrappingLabelWithString: "")

    private let manager: SessionManager
    private let sessionID: UUID
    private let finisher: Finisher
    private let defaultAction: String
    private var userChose = false
    private var removeTouched = false
    let panel: NSPanel
    private let requestRadio = FlatToggleButton(title: "Push & open pull/merge request", radio: true, target: nil, action: nil)
    private let mergeRadio = FlatToggleButton(title: "Merge locally", radio: true, target: nil, action: nil)
    private let discardRadio = FlatToggleButton(title: "Discard (delete worktree and branch)", radio: true, target: nil, action: nil)
    private let strategyPopup = FieldPopUpButton()
    /// How the new request's review feedback is fixed (Manual / Prepare fixes / Full auto).
    private let fixModePopup = FieldPopUpButton()
    private let fixModeRow = NSStackView()
    var fixModeVisible: Bool { !fixModeRow.isHidden && !requestFields.isHidden }
    var chosenFixMode: FixMode { FixMode.allCases.indices.contains(fixModePopup.indexOfSelectedItem) ? FixMode.allCases[fixModePopup.indexOfSelectedItem] : .prepare }
    /// The mode the Review fixes pop-up starts on (a run's: the one chosen when it was launched); Prepare fixes when nil.
    public var initialFixMode: FixMode? {
        didSet { fixModePopup.selectItem(at: FixMode.allCases.firstIndex(of: initialFixMode ?? .prepare) ?? 1) }
    }
    func chooseFixModeForTesting(_ m: FixMode) { fixModePopup.selectItem(at: FixMode.allCases.firstIndex(of: m) ?? 1) }
    private let requestFields = NSStackView()
    private let strategyFields = NSStackView()
    private let sessionLabel = NSTextField(labelWithString: "")
    private let titleBox = FieldTextBox(placeholder: "Title")
    private var titleField: NSTextField { titleBox.field }
    private let bodyArea = FieldTextArea(editable: true, mono: false, height: 130)
    private var bodyView: NSTextView { bodyArea.textView }
    private let commitBox = FieldTextBox(placeholder: "Commit message")
    private var commitField: NSTextField { commitBox.field }
    private let commitLabel = NSTextField(labelWithString: "Commit message (uncommitted changes are committed first)")
    private let removeCheck = FlatToggleButton(title: "Remove worktree afterwards", target: nil, action: nil)
    private let note = NSTextField(wrappingLabelWithString: "")
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let finishButton: FlatButton
    private let cancelButton: FlatButton
    var finishTwin: RoastButtonTwin!
    var cancelTwin: RoastButtonTwin!
    var headingLabel: NSTextField!
    private var roastObserver: RoastAppearanceObserver?
    public private(set) var hasUncommitted = false
    /// Files Finish will commit (uncommitted changes minus the credential files Moka copied in); shown before it acts.
    public private(set) var filesToCommit: [String] = []
    private let filesLabel = NSTextField(wrappingLabelWithString: "")
    var filesListText: String { filesLabel.isHidden ? "" : filesLabel.stringValue }

    static func filesText(_ files: [String], limit: Int = 12) -> String {
        guard !files.isEmpty else { return "" }
        let shown = files.prefix(limit).map { "  " + $0 }.joined(separator: "\n")
        let more = files.count > limit ? "\n  … and \(files.count - limit) more" : ""
        return "Files that will be committed (\(files.count)):\n" + shown + more + "\nCopied credential files such as .env are never committed."
    }
    public private(set) var requestAvailable = true
    /// Set when a copied credential file could not be fingerprinted (shown under the target note).
    public private(set) var unhashableWarning = ""
    /// Findings the user confirmed for this Finish attempt; any other finding asks again.
    private var confirmed = Set<SecretValueFinding>()

    public init(manager: SessionManager, sessionID: UUID, mainWorktree: String, backend: ReviewBackend? = nil,
                defaultAction: String = "mr") {
        self.manager = manager; self.sessionID = sessionID; self.defaultAction = defaultAction
        finisher = Finisher(manager: manager, mainWorktree: mainWorktree, backend: backend)
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
        finishButton = FlatButton(title: "Finish", style: .primary, target: nil, action: nil)
        cancelButton = FlatButton(title: "Cancel", style: .secondary, target: nil, action: nil)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.title = "Finish Session"
        build()
        refresh()
    }

    private var record: AgentSessionRecord? { manager.sessions.first { $0.id == sessionID } }
    private var inPlace: Bool { record.map(manager.isInPlace) ?? false }
    var mergeOptionEnabled: Bool { mergeRadio.isEnabled }
    var removeOptionEnabled: Bool { removeCheck.isEnabled }
    var discardTitle: String { discardRadio.title }
    var selectedOption: Option? { discardRadio.state == .on ? .discard : (mergeRadio.state == .on ? .merge : (requestRadio.state == .on ? .request : nil)) }
    var requestOptionEnabled: Bool { requestRadio.isEnabled }
    var finishEnabled: Bool { finishTwin.isEnabled }
    var finishKeyEquivalent: String { finishTwin.visibleKeyEquivalent }
    var removeOptionVisible: Bool { !removeCheck.isHidden }
    var mergeOptionVisible: Bool { !mergeRadio.isHidden }
    var requestOptionTitle: String { requestRadio.title }
    var requestFieldsVisible: Bool { !requestFields.isHidden }
    var bodyText: String { bodyView.string }
    var titleText: String { titleField.stringValue }
    var writing: Bool { writerTask != nil }
    var writerNote: String { writerNoteLabel.isHidden ? "" : writerNoteLabel.stringValue }
    var errorText: String { errorLabel.stringValue }
    func regenerateForTesting() { startWriter(force: true) }
    func typeBodyForTesting(_ s: String) { bodyView.string = s }
    func typeTitleForTesting(_ s: String) { titleField.stringValue = s }
    func cancelForTesting() { cancelTapped() }
    func finishForTesting() { finishTapped() }
    func chooseForTesting(_ o: Option) {
        optionChanged(o == .request ? requestRadio : o == .merge ? mergeRadio : discardRadio)
    }
    /// The session already has an open pull/merge request: Finish pushes to it, and merging locally is not offered.
    private var inReview: Bool { record?.reviewPhase == .inReview }
    /// The open request is the draft holding a workflow run's spec: Finish pushes the code, gives the request the
    /// title and description written here, and marks it ready.
    private var specDraft: Bool { inReview && record?.pr?.specDraft == true }
    /// The open request is a normal one: Finish only pushes to it.
    private var pushOnly: Bool { inReview && !specDraft }

    // MARK: Pure helpers

    public enum Option: Equatable { case request, merge, discard }

    /// Initial radio: the "default finish action" setting, falling back to merge when no request can be opened.
    public static func defaultOption(setting: String, requestAvailable: Bool, inPlace: Bool = false) -> Option {
        if inPlace { return .request }   // a session in the project itself has nothing to merge
        return (setting == "merge" || !requestAvailable) ? .merge : .request
    }

    private func select(_ o: Option?) {
        requestRadio.state = o == .request ? .on : .off
        mergeRadio.state = o == .merge ? .on : .off
        discardRadio.state = o == .discard ? .on : .off
    }

    /// Pull/merge request body: the agent's last message plus a signature line.
    public static func defaultBody(lastAgentMessage: String?, agentName: String) -> String {
        let sig = "Created with Moka agent session (\(agentName))"
        let m = lastAgentMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return m.isEmpty ? sig : m + "\n\n" + sig
    }

    /// The action the sheet would run now (nil for an empty request title).
    public var selectedAction: FinishAction? {
        if discardRadio.state == .on { return .discard }
        if inPlace { return nil }   // nothing but discarding the record is possible
        if mergeRadio.state == .on {
            let all = MergeStrategy.allCases
            return .mergeLocally(strategy: all.indices.contains(strategyPopup.indexOfSelectedItem) ? all[strategyPopup.indexOfSelectedItem] : .merge)
        }
        if pushOnly { return .pushToOpenRequest }
        let t = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        return specDraft ? .pushAndMarkReady(title: t, body: bodyView.string) : .pushAndOpenRequest(title: t, body: bodyView.string)
    }

    // MARK: UI

    private func build() {
        let root = RoastSheetRoot(); root.fill = { $0.panel }
        panel.contentView = root
        roastObserver = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
        root.roastObserver = roastObserver
        let heading = label("Finish Session", size: 21, weight: .semibold)
        headingLabel = heading
        sessionLabel.font = UI.Font.ui(UI.Font.body)
        sessionLabel.textColor = .secondaryLabelColor
        sessionLabel.lineBreakMode = .byTruncatingTail
        for (r, a) in [(requestRadio, #selector(optionChanged)), (mergeRadio, #selector(optionChanged)), (discardRadio, #selector(optionChanged))] {
            r.target = self; r.action = a
        }
        for s in MergeStrategy.allCases { strategyPopup.addItem(withTitle: s.title) }
        strategyPopup.target = self; strategyPopup.action = #selector(optionChanged)
        titleField.setAccessibilityLabel("Request title")
        bodyView.setAccessibilityLabel("Request description")
        let bodyScroll = bodyArea
        commitField.setAccessibilityLabel("Commit message")
        commitLabel.font = UI.Font.ui(12, .medium); commitLabel.textColor = .secondaryLabelColor
        filesLabel.font = UI.Font.ui(UI.Font.caption); filesLabel.textColor = .secondaryLabelColor; filesLabel.isHidden = true
        filesLabel.isSelectable = true
        note.font = UI.Font.ui(UI.Font.caption); note.textColor = .secondaryLabelColor
        errorLabel.font = UI.Font.ui(UI.Font.body); errorLabel.textColor = UI.Status.danger
        errorLabel.isSelectable = true
        removeCheck.target = self; removeCheck.action = #selector(removeToggled)
        // No default button: Return in the title field must not push and open a pull request. Neither look binds Return.
        finishTwin = RoastButtonTwin(native: finishButton, kind: .primary(shortcut: nil), title: "Finish", target: self, action: #selector(finishTapped))
        cancelTwin = RoastButtonTwin(native: cancelButton, kind: .text(quiet: false), title: "Cancel", key: "\u{1b}", target: self, action: #selector(cancelTapped))

        let buttons = NSStackView(views: [NSView()] + cancelTwin.views + finishTwin.views); buttons.orientation = .horizontal; buttons.spacing = 8
        let titleLabel = fieldLabel("Request title")
        let descriptionLabel = fieldLabel("Request description")
        writerSpinner.style = .spinning; writerSpinner.controlSize = .small; writerSpinner.isDisplayedWhenStopped = false
        writerStatus.font = UI.Font.ui(UI.Font.caption); writerStatus.textColor = .secondaryLabelColor; writerStatus.isHidden = true
        regenerateButton.isBordered = false
        regenerateButton.attributedTitle = NSAttributedString(string: "Regenerate", attributes: [.font: UI.Font.ui(12, .medium),
                                                                                                    .foregroundColor: NSColor.controlAccentColor])
        regenerateButton.target = self; regenerateButton.action = #selector(regenerateTapped)
        regenerateButton.isHidden = true
        writerNoteLabel.font = UI.Font.ui(UI.Font.caption); writerNoteLabel.textColor = .secondaryLabelColor; writerNoteLabel.isHidden = true
        let descriptionRow = NSStackView(views: [descriptionLabel, NSView(), writerSpinner, writerStatus, regenerateButton])
        descriptionRow.orientation = .horizontal; descriptionRow.spacing = 6
        for m in FixMode.allCases { fixModePopup.addItem(withTitle: PullRequestSection.fixModeLabels[m] ?? m.rawValue) }
        fixModePopup.selectItem(at: FixMode.allCases.firstIndex(of: .prepare) ?? 1)
        fixModePopup.toolTip = PullRequestSection.fixModeTip
        fixModeRow.orientation = .horizontal; fixModeRow.spacing = 8
        fixModeRow.addArrangedSubview(fieldLabel("Review fixes"))
        fixModeRow.addArrangedSubview(fixModePopup)
        // A run's too: it starts on the mode chosen at launch (`initialFixMode`), and what is picked here wins.
        fixModeRow.isHidden = specDraft
        for view in [titleLabel, titleBox, descriptionRow, bodyScroll, writerNoteLabel, fixModeRow] as [NSView] {
            requestFields.addArrangedSubview(view)
        }
        requestFields.orientation = .vertical
        requestFields.alignment = .leading
        requestFields.spacing = 6
        requestFields.setCustomSpacing(14, after: titleBox)

        strategyFields.orientation = .horizontal
        strategyFields.spacing = 10
        strategyFields.orientation = .vertical
        strategyFields.alignment = .leading
        strategyFields.spacing = 6
        strategyFields.addArrangedSubview(fieldLabel("Merge strategy"))
        strategyFields.addArrangedSubview(strategyPopup)
        strategyPopup.widthAnchor.constraint(equalToConstant: 260).isActive = true

        let choices = NSStackView(views: [requestRadio, mergeRadio, discardRadio])
        choices.orientation = .vertical
        choices.alignment = .leading
        choices.spacing = 6
        choices.spacing = 8
        let actionBox = NSStackView(views: [fieldLabel("How to finish"), choices])
        actionBox.orientation = .vertical
        actionBox.alignment = .leading
        actionBox.spacing = 8

        let stack = NSStackView(views: [actionBox, note, requestFields, strategyFields,
                                        removeCheck, commitLabel, commitBox, filesLabel, errorLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let document = FormDocument()
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)

        let separator = NSBox()
        separator.boxType = .separator
        let layout = NSStackView(views: [heading, sessionLabel, scroll, separator, buttons])
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 12
        layout.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            layout.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            layout.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            layout.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            titleBox.widthAnchor.constraint(equalTo: requestFields.widthAnchor),
            bodyScroll.widthAnchor.constraint(equalTo: requestFields.widthAnchor),
            descriptionRow.widthAnchor.constraint(equalTo: requestFields.widthAnchor),
            writerNoteLabel.widthAnchor.constraint(equalTo: requestFields.widthAnchor),
        ])
        for view in [sessionLabel, scroll, separator, buttons] {
            view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
        }
        for view in [actionBox, requestFields, commitBox, filesLabel, note, errorLabel] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        refreshRoast()
    }

    /// A field's small label, the same as the New Session sheet's.
    private func fieldLabel(_ s: String) -> NSTextField {
        let l = label(s, size: 12, weight: .medium); l.textColor = .secondaryLabelColor; return l
    }

    private func label(_ s: String, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
        let l = NSTextField(labelWithString: s); l.font = UI.Font.ui(size, weight); return l
    }

    private func refresh() {
        guard let rec = record else { return }
        let agent = manager.profile(rec.profileID)?.name ?? rec.profileID
        sessionLabel.stringValue = rec.title
        titleField.stringValue = rec.title
        var last: String?
        for item in manager.transcript(sessionID).items.reversed() { if case .agent(_, let t) = item { last = t; break } }
        bodyView.string = Self.defaultBody(lastAgentMessage: last, agentName: agent)
        placedTitle = titleField.stringValue; placedBody = bodyView.string
        commitField.stringValue = rec.title
        select(inPlace ? nil : inReview ? .request : Self.defaultOption(setting: defaultAction, requestAvailable: true))
        if inReview, let pr = rec.pr {
            requestRadio.title = specDraft ? "Push and mark ready #\(pr.number)" : "Push changes to #\(pr.number)"
            mergeRadio.isHidden = true; mergeRadio.isEnabled = false
        }
        commitLabel.isHidden = true; commitBox.isHidden = true
        if inPlace {
            mergeRadio.isEnabled = false; strategyPopup.isEnabled = false
            discardRadio.title = "Discard session (keep project folder and branch)"
            requestRadio.isEnabled = false
        }
        applyOption(resetRemove: true)
        Task {
            let files = (try? await finisher.pendingPaths(rec)) ?? []
            filesToCommit = inPlace ? [] : files
            hasUncommitted = !files.isEmpty && !inPlace
            filesLabel.stringValue = Self.filesText(filesToCommit)
            filesLabel.isHidden = filesToCommit.isEmpty
            requestAvailable = await finisher.baseIsBranch(rec)
            commitLabel.isHidden = !hasUncommitted; commitBox.isHidden = !hasUncommitted
            if !requestAvailable {
                note.stringValue = "The session was started from a commit, not a branch, so a pull/merge request has no target branch."
                requestRadio.isEnabled = false
                if requestRadio.state == .on, !inPlace { select(.merge) }
            } else {
                note.stringValue = "Target: \(rec.baseBranch)"
                if !userChose, !inPlace { select(inReview ? .request : Self.defaultOption(setting: defaultAction, requestAvailable: true)) }
            }
            if inPlace {
                requestRadio.isEnabled = false
                note.stringValue = "This session works directly on '\(rec.branch)' in your project: there is no separate branch to merge or open a pull/merge request from, and Moka never commits your own changes. Commit and push them yourself; here you can only discard the session record."
            }
            if !inPlace {
                let unhashable = await finisher.unhashableCopies(rec)
                if !unhashable.isEmpty {
                    unhashableWarning = "Couldn't fingerprint: \(unhashable.joined(separator: ", ")) — only the file-name and secret-value checks apply to \(unhashable.count == 1 ? "it" : "them")."
                    note.stringValue += "\n" + unhashableWarning
                }
            }
            applyOption(resetRemove: !removeTouched)
        }
    }

    @objc private func removeToggled(_ sender: Any?) { removeTouched = true }

    @objc private func optionChanged(_ sender: Any? = nil) {
        // The radios live in different stack views, so AppKit does not group them: keep them exclusive here.
        if let r = sender as? NSButton, r === requestRadio { select(.request); userChose = true }
        else if let r = sender as? NSButton, r === mergeRadio { select(.merge); userChose = true }
        else if let r = sender as? NSButton, r === discardRadio { select(.discard); userChose = true }
        else if sender is NSPopUpButton { select(.merge); userChose = true; applyOption(resetRemove: false); return }
        applyOption(resetRemove: true)
    }

    private func applyOption(resetRemove: Bool) {
        let req = requestRadio.state == .on
        requestFields.isHidden = !req || pushOnly
        strategyFields.isHidden = mergeRadio.state != .on
        // A push keeps the worktree: the request's review fixes happen there. Clean up comes after the merge.
        removeCheck.isHidden = req
        titleField.isEnabled = req; bodyView.isEditable = req
        strategyPopup.isEnabled = mergeRadio.state == .on
        if discardRadio.state == .on { removeCheck.state = .on }
        else if resetRemove && !removeTouched { removeCheck.state = req ? .off : .on }
        removeCheck.isEnabled = discardRadio.state != .on && !inPlace
        if inPlace { removeCheck.state = .off }
        finishTwin.isEnabled = !(inPlace && discardRadio.state != .on)
        finishTwin.title = discardRadio.state == .on ? "Discard" : (req ? (pushOnly ? "Push" : specDraft ? "Push & Mark Ready" : "Push & Open") : "Merge")
    }

    // MARK: Actions

    @objc private func cancelTapped() { stopWriter(); close() }

    @objc private func regenerateTapped() { startWriter(force: true) }

    /// Runs the description writer: not for a session in review (it pushes to its open request; a spec's draft does
    /// get one, for the code) or one working in the project folder. `force` (Regenerate) replaces both fields;
    /// otherwise a field the user edited is kept.
    private func startWriter(force: Bool) {
        guard let describe, let rec = record, !pushOnly, !inPlace, writerTask == nil else { return }
        regenerateButton.isHidden = false
        regenerateButton.isEnabled = false
        writerSpinner.startAnimation(nil); writerStatus.isHidden = false
        let id = sessionID, fallbackTitle = rec.title, worktree = rec.worktreePath
        writerTask = Task { [weak self] in
            let (context, agent) = await describe(id)
            guard let self, !Task.isCancelled else { agent?.stop(); return }
            self.writerAgent = agent
            let draft = await PRDescriptionWriter.write(context, worktree: worktree, fallbackTitle: fallbackTitle, agent: agent)
            self.writerAgent = nil
            guard !Task.isCancelled else { return }
            if force || self.titleField.stringValue == self.placedTitle { self.titleField.stringValue = draft.title; self.placedTitle = draft.title }
            if force || self.bodyView.string == self.placedBody { self.bodyView.string = draft.body; self.placedBody = draft.body }
            self.writerNoteLabel.stringValue = draft.note ?? ""
            self.writerNoteLabel.isHidden = draft.note == nil
            self.writerFinished()
            self.applyOption(resetRemove: false)
        }
    }

    private func writerFinished() {
        writerTask = nil
        writerSpinner.stopAnimation(nil); writerStatus.isHidden = true
        regenerateButton.isEnabled = true
    }

    private func stopWriter() {
        writerTask?.cancel()
        writerAgent?.stop()
        writerAgent = nil
        if writerTask != nil { writerFinished() }
    }

    @objc private func finishTapped() {
        guard finishTwin.isEnabled, let action = selectedAction, let rec = record else { return }
        errorLabel.stringValue = ""
        if case .discard = action {
            let consequence = inPlace
                ? "Only the session record is removed. The project folder, its files and the branch \(rec.branch) are kept as they are."
                : "The worktree, the branch \(rec.branch) and all of the session's changes will be deleted."
            if let ask = PullRequestAlerts.openRequest(rec, verb: "Discarding") {
                ask.informativeText = consequence + "\n\n" + ask.informativeText
                ask.beginSheetModal(for: panel) { [weak self] r in
                    guard let self, r != .alertThirdButtonReturn else { return }
                    self.letGoThenExecute(action, close: r == .alertFirstButtonReturn)
                }
                return
            }
            let a = NSAlert()
            a.messageText = "Discard \"\(rec.title)\"?"
            a.informativeText = consequence
            a.alertStyle = .critical
            a.addButton(withTitle: "Discard"); a.addButton(withTitle: "Cancel")
            a.beginSheetModal(for: panel) { [weak self] r in
                if r == .alertFirstButtonReturn { self?.execute(action) }
            }
            return
        }
        execute(action)
    }

    /// Discarding with the request still open: close it (or not) and stop following it, then discard.
    private func letGoThenExecute(_ action: FinishAction, close: Bool) {
        let id = sessionID
        Task {
            do {
                try await finisher.letGoOfOpenRequest(id, close: close)
                execute(action)
            } catch {
                errorLabel.stringValue = error.localizedDescription
            }
        }
    }

    private func execute(_ action: FinishAction) {
        stopWriter()   // the action takes the fields as they are now; a draft arriving later would land in a closed sheet
        let remove = removeCheck.state == .on
        let commit = hasUncommitted && !commitBox.isHidden
        let msg = commitField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        finishTwin.isEnabled = false; cancelTwin.isEnabled = false
        let id = sessionID
        let shown = filesToCommit
        let fixMode = fixModeVisible ? chosenFixMode : nil
        Task {
            do {
                if commit, !isDiscard(action) { try await finisher.commitPending(id, message: msg.isEmpty ? (record?.title ?? "Agent changes") : msg, expectedFiles: shown, confirmed: confirmed) }
                let (state, warnings) = try await finisher.runReporting(id, action, removeWorktree: remove, confirmed: confirmed)
                if case .mrOpened = state, let fixMode, manager.sessions.first(where: { $0.id == id })?.pr != nil {
                    manager.setFixMode(id, fixMode)
                }
                let done = onFinished
                let parent = panel.sheetParent
                close()
                done?(state)
                if !warnings.isEmpty, let parent {
                    let a = NSAlert()
                    a.messageText = "Finished with warnings"
                    a.informativeText = warnings.joined(separator: "\n")
                    a.beginSheetModal(for: parent) { _ in }
                }
            } catch {
                errorLabel.stringValue = error.localizedDescription
                finishTwin.isEnabled = true; cancelTwin.isEnabled = true
                if let secret = error as? SecretValueError { confirmSecretOverride(secret, action) } else { confirmed = [] }
            }
        }
    }

    /// Secret values were found in what would be published: the alert lists ALL of them; Cancel is the default. "Publish anyway"
    /// confirms exactly these findings for this attempt; a different one found by a later check asks again.
    private func confirmSecretOverride(_ error: SecretValueError, _ action: FinishAction) {
        let a = NSAlert()
        a.messageText = "A secret value was found"
        a.alertStyle = .critical
        if error.findings.count > 4 {
            a.informativeText = "This \(error.operation) contains \(error.findings.count) secret values from your credential files. Publish anyway?"
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 130))
            text.string = error.findingLines.joined(separator: "\n")
            text.isEditable = false; text.font = UI.Font.ui(UI.Font.caption)
            let scroll = NSScrollView(frame: text.frame)
            scroll.documentView = text; scroll.hasVerticalScroller = true; scroll.borderType = .noBorder
            a.accessoryView = scroll
        } else {
            a.informativeText = error.confirmationText
        }
        a.addButton(withTitle: "Cancel")           // first button: the default
        a.addButton(withTitle: "Publish anyway")
        a.beginSheetModal(for: panel) { [weak self] r in
            guard let self else { return }
            if r == .alertSecondButtonReturn { self.confirmed.formUnion(error.findings); self.execute(action) }
            else { self.confirmed = [] }
        }
    }

    private func isDiscard(_ a: FinishAction) -> Bool { if case .discard = a { return true } else { return false } }

    /// The sheet's content view, for snapshot tests.
    var snapshotView: NSView { panel.contentView! }

    public func present(in window: NSWindow) {
        Self.presented.append(self)
        window.beginSheet(panel) { [weak self] _ in
            guard let self else { return }
            Self.presented.removeAll { $0 === self }
        }
    }

    /// PNG of the sheet contents (automation harness).
    public static func snapshotPNG() -> Data? {
        guard let v = presented.last?.panel.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    private func close() { panel.sheetParent?.endSheet(panel) }
}
