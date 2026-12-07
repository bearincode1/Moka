import AppKit
import IDEmCore
import IDEmReview

/// The inspector's "Pull request" block: the request IDEm follows for the session, what its review stands at (checks,
/// decision, unresolved threads, conflicts), when it was last checked and any error, with Refresh while it is followed
/// and Clean Up once it is merged or closed and the worktree is still there.
@MainActor final class PullRequestSection: NSStackView {
    var onRefresh: (() -> Void)?
    var onOpen: ((URL) -> Void)?
    var onCleanUp: (() -> Void)?
    private let url: URL?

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

/// The questions IDEm asks about a session's pull/merge request: cleaning up after it, and deleting or discarding the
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

    /// Asked before deleting or discarding a session whose request is still open; nil when it has none open.
    /// First button: close it too; second: leave it open; third: cancel.
    public static func openRequest(_ r: AgentSessionRecord, verb: String) -> NSAlert? {
        guard r.reviewPhase == .inReview, let pr = r.pr else { return nil }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "#\(pr.number) is still open"
        a.informativeText = "\(verb) “\(r.title)” stops IDEm from following its pull/merge request. Close it on the server too, or leave it open for someone else to finish?"
        a.addButton(withTitle: "Close the PR too")
        a.addButton(withTitle: "Leave it open")
        a.addButton(withTitle: "Cancel")
        return a
    }
}
