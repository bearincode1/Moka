import AppKit
import IDEmCore
import IDEmGit
import IDEmGitUI
import IDEmReview

/// "Finish session" sheet: push and open a PR/MR, merge locally, or discard.
@MainActor
public final class FinishSessionSheet: NSObject {
    private static var presented: [FinishSessionSheet] = []
    static var presentedSheets: [FinishSessionSheet] { presented }
    public var onFinished: ((FinishState) -> Void)?

    private let manager: SessionManager
    private let sessionID: UUID
    private let finisher: Finisher
    private let defaultAction: String
    private var userChose = false
    private var removeTouched = false
    private let panel: NSPanel
    private let requestRadio = FlatToggleButton(title: "Push & open pull/merge request", radio: true, target: nil, action: nil)
    private let mergeRadio = FlatToggleButton(title: "Merge locally", radio: true, target: nil, action: nil)
    private let discardRadio = FlatToggleButton(title: "Discard (delete worktree and branch)", radio: true, target: nil, action: nil)
    private let strategyPopup = FlatPopUpButton(frame: .zero, pullsDown: false)
    private let titleField = NSTextField()
    private let bodyView = NSTextView()
    private let commitField = NSTextField()
    private let commitLabel = NSTextField(labelWithString: "Commit message (uncommitted changes will be committed)")
    private let removeCheck = FlatToggleButton(title: "Remove worktree afterwards", target: nil, action: nil)
    private let note = NSTextField(wrappingLabelWithString: "")
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let finishButton: FlatButton
    private let cancelButton: FlatButton
    public private(set) var hasUncommitted = false
    /// Files Finish will commit (uncommitted changes minus the credential files IDEm copied in); shown before it acts.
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
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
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
    var finishEnabled: Bool { finishButton.isEnabled }
    var finishKeyEquivalent: String { finishButton.keyEquivalent }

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
        let sig = "Created with IDEm agent session (\(agentName))"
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
        let t = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : .pushAndOpenRequest(title: t, body: bodyView.string)
    }

    // MARK: UI

    private func build() {
        let root = ThemedView(); root.fill = { $0.panel }
        panel.contentView = root
        let heading = label("Finish Session", size: 15, weight: .semibold)
        for (r, a) in [(requestRadio, #selector(optionChanged)), (mergeRadio, #selector(optionChanged)), (discardRadio, #selector(optionChanged))] {
            r.target = self; r.action = a
        }
        for s in MergeStrategy.allCases { strategyPopup.addItem(withTitle: s.title) }
        strategyPopup.target = self; strategyPopup.action = #selector(optionChanged)
        titleField.placeholderString = "Title"
        bodyView.isRichText = false; bodyView.font = .systemFont(ofSize: UI.Font.body); bodyView.textColor = .labelColor
        bodyView.isVerticallyResizable = true; bodyView.autoresizingMask = [.width]; bodyView.textContainerInset = NSSize(width: 4, height: 4)
        let bodyScroll = FlatScrollView(); bodyScroll.documentView = bodyView; bodyScroll.hasVerticalScroller = true
        bodyScroll.borderType = .noBorder
        bodyView.drawsBackground = false
        bodyScroll.heightAnchor.constraint(equalToConstant: 120).isActive = true
        commitLabel.font = .systemFont(ofSize: UI.Font.caption); commitLabel.textColor = .secondaryLabelColor
        filesLabel.font = .systemFont(ofSize: UI.Font.caption); filesLabel.textColor = .secondaryLabelColor; filesLabel.isHidden = true
        filesLabel.isSelectable = true
        note.font = .systemFont(ofSize: UI.Font.caption); note.textColor = .secondaryLabelColor
        errorLabel.font = .systemFont(ofSize: UI.Font.body); errorLabel.textColor = UI.Status.danger
        errorLabel.isSelectable = true
        removeCheck.target = self; removeCheck.action = #selector(removeToggled)
        finishButton.target = self; finishButton.action = #selector(finishTapped)
        cancelButton.target = self; cancelButton.action = #selector(cancelTapped)
        // No default button: Return in the title field must not push and open a pull request.
        cancelButton.keyEquivalent = "\u{1b}"

        let buttons = NSStackView(views: [NSView(), cancelButton, finishButton]); buttons.orientation = .horizontal; buttons.spacing = 8
        let strategyRow = NSStackView(views: [mergeRadio, strategyPopup]); strategyRow.orientation = .horizontal; strategyRow.spacing = 8
        let stack = NSStackView(views: [heading, commitLabel, commitField, filesLabel, requestRadio, titleField, bodyScroll, note,
                                        strategyRow, discardRadio, removeCheck, errorLabel, buttons])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.setCustomSpacing(14, after: commitField); stack.setCustomSpacing(14, after: note)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            bodyScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            titleField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            commitField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            errorLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            note.widthAnchor.constraint(equalTo: stack.widthAnchor),
            filesLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    private func label(_ s: String, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
        let l = NSTextField(labelWithString: s); l.font = .systemFont(ofSize: size, weight: weight); return l
    }

    private func refresh() {
        guard let rec = record else { return }
        let agent = manager.profile(rec.profileID)?.name ?? rec.profileID
        titleField.stringValue = rec.title
        var last: String?
        for item in manager.transcript(sessionID).items.reversed() { if case .agent(_, let t) = item { last = t; break } }
        bodyView.string = Self.defaultBody(lastAgentMessage: last, agentName: agent)
        commitField.stringValue = rec.title
        select(inPlace ? nil : Self.defaultOption(setting: defaultAction, requestAvailable: true))
        commitLabel.isHidden = true; commitField.isHidden = true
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
            commitLabel.isHidden = !hasUncommitted; commitField.isHidden = !hasUncommitted
            if !requestAvailable {
                note.stringValue = "The session was started from a commit, not a branch, so a pull/merge request has no target branch."
                requestRadio.isEnabled = false
                if requestRadio.state == .on, !inPlace { select(.merge) }
            } else {
                note.stringValue = "Target: \(rec.baseBranch)"
                if !userChose, !inPlace { select(Self.defaultOption(setting: defaultAction, requestAvailable: true)) }
            }
            if inPlace {
                requestRadio.isEnabled = false
                note.stringValue = "This session works directly on '\(rec.branch)' in your project: there is no separate branch to merge or open a pull/merge request from, and IDEm never commits your own changes. Commit and push them yourself; here you can only discard the session record."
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
        titleField.isEnabled = req; bodyView.isEditable = req
        strategyPopup.isEnabled = mergeRadio.state == .on
        if discardRadio.state == .on { removeCheck.state = .on }
        else if resetRemove && !removeTouched { removeCheck.state = req ? .off : .on }
        removeCheck.isEnabled = discardRadio.state != .on && !inPlace
        if inPlace { removeCheck.state = .off }
        finishButton.isEnabled = !(inPlace && discardRadio.state != .on)
        finishButton.title = discardRadio.state == .on ? "Discard" : (req ? "Push & Open" : "Merge")
    }

    // MARK: Actions

    @objc private func cancelTapped() { close() }

    @objc private func finishTapped() {
        guard finishButton.isEnabled, let action = selectedAction, let rec = record else { return }
        errorLabel.stringValue = ""
        if case .discard = action {
            let a = NSAlert()
            a.messageText = "Discard \"\(rec.title)\"?"
            a.informativeText = inPlace
                ? "Only the session record is removed. The project folder, its files and the branch \(rec.branch) are kept as they are."
                : "The worktree, the branch \(rec.branch) and all of the session's changes will be deleted."
            a.alertStyle = .critical
            a.addButton(withTitle: "Discard"); a.addButton(withTitle: "Cancel")
            a.beginSheetModal(for: panel) { [weak self] r in
                if r == .alertFirstButtonReturn { self?.execute(action) }
            }
            return
        }
        execute(action)
    }

    private func execute(_ action: FinishAction) {
        let remove = removeCheck.state == .on
        let commit = hasUncommitted && !commitField.isHidden
        let msg = commitField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        finishButton.isEnabled = false; cancelButton.isEnabled = false
        let id = sessionID
        let shown = filesToCommit
        Task {
            do {
                if commit, !isDiscard(action) { try await finisher.commitPending(id, message: msg.isEmpty ? (record?.title ?? "Agent changes") : msg, expectedFiles: shown, confirmed: confirmed) }
                let (state, warnings) = try await finisher.runReporting(id, action, removeWorktree: remove, confirmed: confirmed)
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
                finishButton.isEnabled = true; cancelButton.isEnabled = true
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
            text.isEditable = false; text.font = .systemFont(ofSize: UI.Font.caption)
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
