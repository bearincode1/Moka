import AppKit
import MokaCore
import MokaReview

/// The inspector's "Pull request" block: the request Moka follows for the session, what its review stands at (checks,
/// decision, unresolved threads, conflicts), when it was last checked and any error, with Refresh while it is followed
/// and Clean Up once it is merged or closed and the worktree is still there.
@MainActor final class PullRequestSection: NSStackView {
    var onRefresh: (() -> Void)?
    var onOpen: ((URL) -> Void)?
    var onCleanUp: (() -> Void)?
    // Review fixes.
    var onSetFixMode: ((FixMode) -> Void)?
    var onSendFixes: (([String]) -> Void)?
    var onPushFixes: (() -> Void)?
    /// Send a drafted reply: the comment's id and the text.
    var onSendReply: ((String, String) -> Void)?
    var onEditReply: ((String) -> Void)?
    var onSkipReply: ((String) -> Void)?
    private let url: URL?
    private var modePopup: FieldPopUpButton?
    private var itemBoxes: [(id: String, box: NSButton)] = []
    private var sendButton: NSButton?
    private var pushButton: NSButton?
    private var replies: [FixReply] = []
    private var replyButtons: [String: (send: NSButton, edit: NSButton, skip: NSButton)] = [:]
    private(set) var inboxRowTexts: [String] = []
    private(set) var roundLineText: String?
    private(set) var attentionText: String?
    private(set) var replyTexts: [String] = []
    var fixModeTitles: [String] { modePopup?.itemTitles ?? [] }
    var selectedFixMode: FixMode? { modePopup.map { FixMode.allCases[$0.indexOfSelectedItem] } }

    init(record r: AgentSessionRecord, style: TranscriptStyle, now: Date = Date()) {
        url = r.pr.flatMap { URL(string: $0.url) }
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = UI.Space.xs
        guard let pr = r.pr else { return }
        let roast = style.roast != nil
        let s = pr.status

        let title = NSButton(title: "", target: self, action: #selector(openTapped))
        title.isBordered = false
        title.alignment = .left
        title.attributedTitle = NSAttributedString(string: "#\(pr.number)" + (s.map { " " + $0.title } ?? ""), attributes: [
            .font: roast ? UI.Font.ui(13, .medium) : UI.Font.ui(UI.Font.body, .medium),
            .foregroundColor: roast ? style.chrome.text : TX.accent])
        title.cell?.lineBreakMode = .byTruncatingTail
        title.toolTip = pr.url
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addArrangedSubview(title)

        let marks = Self.marks(s)
        if !marks.isEmpty {
            let text = NSMutableAttributedString()
            for (i, m) in marks.enumerated() {
                if i > 0 { text.append(NSAttributedString(string: " · ", attributes: Self.attrs(false, style))) }
                text.append(NSAttributedString(string: m.text, attributes: Self.attrs(m.problem, style)))
            }
            let l = NSTextField(wrappingLabelWithString: "")
            l.attributedStringValue = text
            addArrangedSubview(l)
        }

        let checked: String
        if let t = pr.lastPolled {
            let rel = SessionFormat.relative(t, now: now)
            checked = rel == "now" ? "Checked just now" : "Checked \(rel) ago"
        } else {
            checked = pr.watching ? "Not checked yet" : ""
        }
        if !checked.isEmpty { addArrangedSubview(caption(checked, style)) }
        if let e = pr.lastError, !e.isEmpty {
            let l = caption(e, style)
            l.textColor = roast ? style.chrome.enamel(.poppy) : UI.Status.danger
            addArrangedSubview(l)
        }

        if Self.showsFixes(r) { addFixes(pr, style) }

        var links: [NSButton] = []
        if pr.watching { links.append(link("Refresh", #selector(refreshTapped), style)) }
        if let phase = r.reviewPhase, phase != .inReview, !r.worktreeRemoved {
            links.append(link("Clean Up…", #selector(cleanUpTapped), style))
        }
        if !links.isEmpty {
            let row = NSStackView(views: links); row.spacing = UI.Space.m
            addArrangedSubview(row)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Review fixes

    nonisolated static let fixModeTip = "What Moka does when the request gets review comments, failing checks or a conflict: only collect them (Manual), have the agent prepare fixes for you to push (Prepare fixes), or prepare and push them (Full auto)."
    nonisolated static let fixModeLabels: [FixMode: String] = [.manual: "Manual", .prepare: "Prepare fixes", .auto: "Full auto"]

    /// Review fixes are offered for a plain session's own open request while its worktree is there.
    static func showsFixes(_ r: AgentSessionRecord) -> Bool {
        guard let pr = r.pr, pr.watching, r.reviewPhase == .inReview, pr.specDraft != true else { return false }
        return !r.worktreeRemoved   // a workflow session with a request of its own is a run's anchor
    }

    /// "ana on a.php:3: Rename this." (first line, 80 characters); "Failing check: lint"; "Conflicts with main".
    static func itemText(_ i: FixItem) -> String {
        switch i.kind {
        case .check: return "Failing check: \(i.text)"
        case .conflict: return i.text
        case .comment:
            var first = i.text.split(separator: "\n").first.map(String.init) ?? ""
            if first.count > 80 { first = String(first.prefix(80)) + "…" }
            return "\(i.author ?? "someone")\(place(i)): \(first)"
        }
    }

    private static func place(_ i: FixItem) -> String {
        guard let path = i.path else { return "" }
        return " on \(path)" + (i.line.map { ":\($0)" } ?? "")
    }

    static func roundText(_ round: FixRound) -> String {
        switch round.phase {
        case .running: return "Round \(round.number) · agent working"
        case .ready: return "Round \(round.number) · fixes ready · \(FixRoundText.summary(round.items))"
        case .pushed: return "Round \(round.number) pushed \(String((round.pushedSHA ?? "").prefix(7)))"
        case .nothingToPush: return "Round \(round.number) · no code changes"
        case .stopped: return "Round \(round.number) stopped"
        }
    }

    private func addFixes(_ pr: SessionPullRequest, _ style: TranscriptStyle) {
        let roast = style.roast != nil
        let popup = FieldPopUpButton()
        for m in FixMode.allCases { popup.addItem(withTitle: Self.fixModeLabels[m] ?? m.rawValue) }
        popup.selectItem(at: FixMode.allCases.firstIndex(of: pr.mode) ?? 1)
        popup.target = self; popup.action = #selector(modeChosen)
        popup.controlSize = .small
        modePopup = popup
        let label = caption("Review fixes:", style)
        let modeRow = NSStackView(views: [label, popup]); modeRow.spacing = UI.Space.xs
        addArrangedSubview(modeRow)

        if let a = pr.attention, !a.isEmpty {
            attentionText = a
            let l = caption(a, style)
            l.textColor = roast ? style.chrome.enamel(.poppy) : UI.Status.danger
            addArrangedSubview(l)
        }
        if let round = pr.round {
            let text = Self.roundText(round)
            roundLineText = text
            var views: [NSView] = [caption(text, style)]
            if round.phase == .ready || round.phase == .stopped {
                let b = link("Push Fixes", #selector(pushTapped), style)
                pushButton = b; views.append(b)
            }
            let row = NSStackView(views: views); row.spacing = UI.Space.m
            addArrangedSubview(row)
        }
        let inbox = pr.inbox ?? []
        if !inbox.isEmpty {
            inboxRowTexts = inbox.map(Self.itemText)
            if pr.mode == .manual {
                for (item, text) in zip(inbox, inboxRowTexts) {
                    let box = NSButton(checkboxWithTitle: text, target: self, action: #selector(itemToggled))
                    box.state = .on
                    box.font = roast ? UI.Font.ui(12) : UI.Font.ui(UI.Font.caption)
                    box.lineBreakMode = .byTruncatingTail
                    box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                    itemBoxes.append((item.id, box))
                    addArrangedSubview(box)
                }
                let busy = pr.round?.phase == .running || pr.round?.phase == .ready
                let b = link("Send to Agent", #selector(sendTapped), style)
                b.isEnabled = !busy
                sendButton = b
                addArrangedSubview(b)
            } else {
                addArrangedSubview(caption("Waiting for the next round", style))
                for t in inboxRowTexts { addArrangedSubview(caption("· " + t, style)) }
            }
        }
        replies = pr.replies ?? []
        for r in replies {
            let title = "Reply to \(r.comment.author ?? "someone")\(Self.place(r.comment))"
            replyTexts.append(title)
            addArrangedSubview(caption(title, style))
            let body = NSTextField(wrappingLabelWithString: r.body)
            body.font = roast ? UI.Font.ui(12) : UI.Font.ui(UI.Font.caption)
            if roast { body.textColor = style.chrome.text }
            addArrangedSubview(body)
            let send = link("Send", #selector(replyAction(_:)), style)
            let edit = link("Edit…", #selector(replyAction(_:)), style)
            let skip = link("Skip", #selector(replyAction(_:)), style)
            for b in [send, edit, skip] { b.identifier = NSUserInterfaceItemIdentifier(r.comment.id) }
            replyButtons[r.comment.id] = (send, edit, skip)
            let row = NSStackView(views: [send, edit, skip]); row.spacing = UI.Space.m
            addArrangedSubview(row)
        }
    }

    @objc private func modeChosen() {
        guard let p = modePopup, FixMode.allCases.indices.contains(p.indexOfSelectedItem) else { return }
        onSetFixMode?(FixMode.allCases[p.indexOfSelectedItem])
    }

    @objc private func itemToggled() {
        sendButton?.isEnabled = sendButton != nil && itemBoxes.contains { $0.box.state == .on }
    }

    @objc private func sendTapped() {
        let ids = itemBoxes.filter { $0.box.state == .on }.map(\.id)
        if !ids.isEmpty { onSendFixes?(ids) }
    }

    @objc private func pushTapped() { onPushFixes?() }

    @objc private func replyAction(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let b = replyButtons[id] else { return }
        if sender === b.send, let r = replies.first(where: { $0.comment.id == id }) { onSendReply?(id, r.body) }
        else if sender === b.edit { onEditReply?(id) }
        else if sender === b.skip { onSkipReply?(id) }
    }

    // Test hooks.
    func chooseFixMode(_ m: FixMode) {
        modePopup?.selectItem(at: FixMode.allCases.firstIndex(of: m) ?? 1)
        modeChosen()
    }
    func toggleItem(_ id: String) {
        guard let b = itemBoxes.first(where: { $0.id == id })?.box else { return }
        b.state = b.state == .on ? .off : .on
        itemToggled()
    }
    func tapSendFixes() { if sendButton?.isEnabled == true { sendTapped() } }
    func tapPushFixes() { if pushButton != nil { pushTapped() } }
    func tapSendReply(_ id: String) { if let b = replyButtons[id]?.send { replyAction(b) } }
    func tapSkipReply(_ id: String) { if let b = replyButtons[id]?.skip { replyAction(b) } }

    /// The review facts worth a glance, problems flagged: draft, checks, decision, unresolved threads, conflicts.
    static func marks(_ s: PullRequestStatus?) -> [(text: String, problem: Bool)] {
        guard let s else { return [] }
        var out: [(String, Bool)] = []
        if s.isDraft { out.append(("Draft", false)) }
        switch s.checksStatus {
        case "failure": out.append(("Checks failing", true))
        case "pending": out.append(("Checks running", false))
        case "success": out.append(("Checks passed", false))
        default: break
        }
        switch s.reviewDecision {
        case "changes_requested": out.append(("Changes requested", true))
        case "approved": out.append(("Approved", false))
        case "review_required": out.append(("Review required", false))
        default: break
        }
        if let n = s.unresolvedThreads, n > 0 { out.append(("\(n) unresolved", true)) }
        if s.hasConflicts { out.append(("Conflict", true)) }
        return out.map { (text: $0.0, problem: $0.1) }
    }

    private static func attrs(_ problem: Bool, _ style: TranscriptStyle) -> [NSAttributedString.Key: Any] {
        let roast = style.roast != nil
        let color: NSColor = problem ? (roast ? style.chrome.enamel(.poppy) : UI.Status.danger) : (roast ? style.chrome.secondaryText : TX.secondary)
        return [.font: roast ? UI.Font.ui(12) : UI.Font.ui(UI.Font.caption), .foregroundColor: color]
    }

    private func caption(_ text: String, _ style: TranscriptStyle) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        if style.roast != nil { l.font = UI.Font.ui(12); l.textColor = style.chrome.secondaryText }
        else { l.font = UI.Font.ui(UI.Font.caption); l.textColor = TX.secondary }
        return l
    }

    private func link(_ title: String, _ action: Selector, _ style: TranscriptStyle) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        let attrs: [NSAttributedString.Key: Any] = style.roast != nil ? [.font: UI.Font.ui(12, .medium), .foregroundColor: style.chrome.text]
                                                                      : [.font: UI.Font.ui(UI.Font.caption), .foregroundColor: TX.accent]
        b.attributedTitle = NSAttributedString(string: title, attributes: attrs)
        return b
    }

    @objc private func openTapped() { if let url { onOpen?(url) } }
    @objc private func refreshTapped() { onRefresh?() }
    @objc private func cleanUpTapped() { onCleanUp?() }
}

/// The questions Moka asks about a session's pull/merge request: cleaning up after it, and deleting or discarding the
/// session while it is still open.
@MainActor public enum PullRequestAlerts {
    /// "Clean up …?" with "Also delete the remote branch", on by default after a merge and off after a close.
    public static func cleanUp(_ r: AgentSessionRecord) -> (alert: NSAlert, deleteRemote: NSButton) {
        let a = NSAlert()
        a.messageText = "Clean up “\(r.title)”?"
        a.informativeText = "The worktree and the local branch \(r.branch) are removed. The session and its changed files stay in the list."
        let box = NSButton(checkboxWithTitle: "Also delete the remote branch", target: nil, action: nil)
        box.state = r.reviewPhase.map(Finisher.defaultDeleteRemote) == true ? .on : .off
        box.sizeToFit()
        a.accessoryView = box
        a.addButton(withTitle: "Clean Up")
        a.addButton(withTitle: "Cancel")
        return (a, box)
    }

    /// Edit… on a drafted reply: the text, editable; first button sends it.
    public static func editReply(_ body: String) -> (alert: NSAlert, text: NSTextView) {
        let a = NSAlert()
        a.messageText = "Edit the reply"
        a.informativeText = "Moka posts it on the pull/merge request as you."
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 140))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.string = body
        text.isRichText = false
        text.font = UI.Font.ui(UI.Font.body)
        text.autoresizingMask = [.width]
        scroll.documentView = text
        a.accessoryView = scroll
        a.addButton(withTitle: "Send")
        a.addButton(withTitle: "Cancel")
        return (a, text)
    }

    /// Asked before deleting or discarding a session whose request is still open; nil when it has none open.
    /// First button: close it too; second: leave it open; third: cancel.
    public static func openRequest(_ r: AgentSessionRecord, verb: String) -> NSAlert? {
        guard r.reviewPhase == .inReview, let pr = r.pr else { return nil }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "#\(pr.number) is still open"
        a.informativeText = "\(verb) “\(r.title)” stops Moka from following its pull/merge request. Close it on the server too, or leave it open for someone else to finish?"
        a.addButton(withTitle: "Close the PR too")
        a.addButton(withTitle: "Leave it open")
        a.addButton(withTitle: "Cancel")
        return a
    }
}

/// The fix mode's name and explanation as the pop-ups show them (the Finish sheet, the PR section, the launch sheet).
public extension FixMode {
    var title: String { PullRequestSection.fixModeLabels[self] ?? rawValue }
    static var tip: String { PullRequestSection.fixModeTip }
}
