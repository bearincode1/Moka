import AppKit
import MokaCodeReview
import MokaTasks

/// Glyphs, colours and words for runs and node executions, shared by the sidebar and the run view.
@MainActor enum WorkflowStyle {
    /// An execution whose session the user talked to after it ended: its output is the run's, not the latest reply.
    static let continuedByUser = "continued by you"

    /// "Project", "User" or "Built-in".
    static func scopeTitle(_ scope: WorkflowScope) -> String {
        switch scope {
        case .project: return "Project"
        case .user: return "User"
        case .builtIn: return "Built-in"
        }
    }

    static func glyph(for state: NodeState) -> String {
        switch state {
        case .pending, .skipped: return "○"
        case .running: return "◐"
        case .needsUser: return "▲"
        case .done: return "✓"
        case .failed: return "✗"
        case .cancelled, .interrupted: return "■"
        }
    }

    static func color(for state: NodeState) -> NSColor {
        switch state {
        case .pending, .skipped, .cancelled: return RV.dim
        case .running: return RV.orange
        case .needsUser: return RV.accent
        case .done: return RV.green
        case .failed: return RV.red
        case .interrupted: return RV.yellow
        }
    }

    static func glyph(for status: RunStatus) -> String {
        switch status {
        case .running: return "◐"
        case .needsUser: return "▲"
        case .paused: return "‖"
        case .finished: return "✓"
        case .completed: return "↑"   // the steps are done; Finish is what is left
        case .inReview: return "◇"
        case .failed: return "✗"
        case .stopped: return "■"
        }
    }

    static func color(for status: RunStatus) -> NSColor {
        switch status {
        case .running: return RV.orange
        case .needsUser: return RV.accent
        case .paused: return RV.yellow
        case .finished: return RV.green
        case .completed, .inReview: return RV.blue
        case .failed: return RV.red
        case .stopped: return RV.dim
        }
    }

    // MARK: Badges

    /// The badge of a node execution's state: a turning arc while it runs, a ring before it starts.
    static func badge(for state: NodeState) -> StateBadge.Look {
        let tint = color(for: state)
        switch state {
        case .pending: return StateBadge.Look(symbol: nil, tint: tint, ring: true)
        case .skipped: return StateBadge.Look(symbol: "arrow.uturn.forward", tint: tint)
        case .running: return StateBadge.Look(symbol: nil, tint: tint, spinning: true)
        case .needsUser: return StateBadge.Look(symbol: "hand.raised.fill", tint: tint)
        case .done: return StateBadge.Look(symbol: "checkmark", tint: tint)
        case .failed: return StateBadge.Look(symbol: "xmark", tint: tint)
        case .cancelled: return StateBadge.Look(symbol: "stop.fill", tint: tint)
        case .interrupted: return StateBadge.Look(symbol: "pause.fill", tint: tint)
        }
    }

    /// The badge of a run's status.
    static func badge(for status: RunStatus) -> StateBadge.Look {
        let tint = color(for: status)
        switch status {
        case .running: return StateBadge.Look(symbol: nil, tint: tint, spinning: true)
        case .needsUser: return StateBadge.Look(symbol: "hand.raised.fill", tint: tint)
        case .paused: return StateBadge.Look(symbol: "pause.fill", tint: tint)
        case .finished: return StateBadge.Look(symbol: "checkmark", tint: tint)
        case .completed: return StateBadge.Look(symbol: "arrow.up", tint: tint)
        case .inReview: return StateBadge.Look(symbol: "diamond", tint: tint)
        case .failed: return StateBadge.Look(symbol: "xmark", tint: tint)
        case .stopped: return StateBadge.Look(symbol: "stop.fill", tint: tint)
        }
    }

    /// The symbol of a kind of node: what a container's badge shows, and every badge in the recipe editor.
    static func symbol(for node: WorkflowNode) -> String {
        switch node {
        case .step: return "sparkles"
        case .review: return "eye"
        case .approval: return "checkmark.seal"
        case .command: return "terminal"
        case .loop: return "arrow.triangle.2.circlepath"
        case .parallel: return "arrow.triangle.branch"
        case .sequence: return "list.bullet"
        }
    }

    /// A container's badge in a run: its kind's symbol in its state's colour (a ring before it starts).
    static func containerBadge(_ node: WorkflowNode, state: NodeState) -> StateBadge.Look {
        state == .pending ? StateBadge.Look(symbol: symbol(for: node), tint: RV.dim)
            : StateBadge.Look(symbol: state == .failed ? "xmark" : symbol(for: node), tint: color(for: state))
    }

    /// The Folio icon of a recipe, from words in its name: specs, fixes, investigations, pipelines, tests, plans,
    /// goals; tinted with the theme's quiet ink in lists and its colour on the editor's tile.
    static func recipeSymbol(_ name: String) -> (symbol: String, tint: NSColor) {
        let n = name.lowercased()
        func has(_ words: String...) -> Bool { words.contains { n.contains($0) } }
        if has("spec", "openspec") { return ("doc", RV.yellow) }
        if has("bug", "fix") { return ("pulse", RV.red) }
        if has("investigat", "explore", "research") { return ("search", RV.blue) }
        if has("feature", "pipeline") { return ("map", RV.orange) }
        if has("tdd", "test") { return ("check", RV.green) }
        if has("plan", "build") { return ("steps", RV.orange) }
        if has("goal") { return ("done", RV.accent) }
        return ("recipes", RV.accent)
    }

    /// A run's state as a Folio mark for the sidebar: an icon and its tint (the accent while it needs the user).
    static func mark(for status: RunStatus) -> (icon: String, tint: NSColor) {
        switch status {
        case .running: return ("live", RV.secondary)
        case .needsUser: return ("pause", RV.accent)
        case .paused: return ("pause", RV.yellow)
        case .completed: return ("done", RV.blue)
        case .inReview: return ("git", RV.blue)
        case .finished: return ("done", RV.secondary)
        case .failed: return ("xmark.circle", RV.red)
        case .stopped: return ("stop.circle", RV.secondary)
        }
    }

    /// The word of a run's state, for its stamp and its accessible name.
    static func statusWord(_ status: RunStatus) -> String {
        switch status {
        case .running: return "Running"
        case .needsUser: return "Needs you"
        case .paused: return "Paused"
        case .completed: return "Ready to finish"
        case .inReview: return "In review"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        case .finished: return "Finished"
        }
    }

    /// Where a run came from, as text: its task, its branch and base commit. Shared by the run header and the sidebar.
    static func provenance(_ run: WorkflowRun) -> RunProvenance {
        let task = run.taskOrigin.map { origin -> String in
            let label = "\(origin.source == .jira ? "Jira" : "Task") \(origin.key)"
            let title = origin.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return title.isEmpty ? label : "\(label) · \(title)"
        }
        let branch = run.branch.flatMap { $0.isEmpty ? nil : $0 }
        let base = String(run.baseCommit.prefix(7))
        let git: String?
        switch (branch, base.isEmpty) {
        case let (branch?, false): git = "⎇ \(branch) @ \(base)"
        case let (branch?, true): git = "⎇ \(branch)"
        case (nil, false): git = "base \(base)"
        case (nil, true): git = nil
        }
        let tooltip = [task.map { "Task: \($0)" }, branch.map { "Branch: \($0)" },
                       run.baseCommit.isEmpty ? nil : "Base commit: \(run.baseCommit)"]
            .compactMap { $0 }.joined(separator: "\n")
        return RunProvenance(task: task, git: git, tooltip: tooltip)
    }

    /// "Running · code-loop pass 2 of 3", "Needs you · Approve spec", "Needs you · plan has questions",
    /// "Needs you · Nothing to review", "Completed · 12 min", …
    static func statusText(_ run: WorkflowRun) -> String {
        switch run.status {
        case .running:
            return ["Running", runningDetail(run)].compactMap { $0 }.joined(separator: " · ")
        case .needsUser:
            let waiting = waitingExecution(run)
            var title = waiting.flatMap { run.recipe.node($0.nodeID)?.displayTitle }
            if waiting?.needs == .questions { title = title.map { "\($0) has questions" } }
            if waiting?.needs == .nothingToReview { title = "Nothing to review" }
            return ["Needs you", title].compactMap { $0 }.joined(separator: " · ")
        case .paused(let reason): return ["Paused", reason].compactMap { $0 }.joined(separator: " · ")
        case .completed:
            return ["Ready to finish", run.unresolvedText, duration(run.updatedAt.timeIntervalSince(run.createdAt))]
                .compactMap { $0 }.joined(separator: " · ")
        case .failed(let message): return "Failed · \(message)"
        case .stopped: return "Stopped"
        case .inReview(let url): return "In review · \(url)"
        case .finished(let outcome): return "Finished · \(outcome)"
        }
    }

    /// The colour and words of a step's verdict; no verdict is grey.
    static func verdictText(_ verdict: Verdict?) -> (String, NSColor) {
        switch verdict {
        case .approved: return ("Approved", RV.green)
        case .passed: return ("Passed", RV.green)
        case .changesRequested: return ("Changes requested", RV.red)
        case .failed: return ("Failed", RV.red)
        case nil: return ("No verdict", RV.dim)
        }
    }

    /// Whole minutes, rounded down: "<1 min", "12 min", "2 h 5 min".
    static func duration(_ t: TimeInterval) -> String {
        let minutes = max(0, Int(t)) / 60
        if minutes < 1 { return "<1 min" }
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// "now", "5 min ago", "3 h ago", "2 d ago", "1 wk ago".
    static func relativeTime(_ date: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        switch s {
        case ..<60: return "now"
        case ..<3600: return "\(s / 60) min ago"
        case ..<86_400: return "\(s / 3600) h ago"
        case ..<(86_400 * 7): return "\(s / 86_400) d ago"
        default: return "\(s / (86_400 * 7)) wk ago"
        }
    }

    // MARK: Passes

    /// The pass of each repeat on an execution key's path: `a[2]/b/c[1]/d` → [("a", 2), ("a[2]/b/c", 1)], keyed by the
    /// repeat's own execution key.
    static func passes(in key: String) -> [(repeatKey: String, pass: Int)] {
        var result: [(String, Int)] = []
        var prefix: [String] = []
        for segment in key.split(separator: "/").map(String.init) {
            if segment.hasSuffix("]"), let open = segment.lastIndex(of: "["),
               let pass = Int(segment[segment.index(after: open)..<segment.index(before: segment.endIndex)]) {
                let id = String(segment[..<open])
                result.append(((prefix + [id]).joined(separator: "/"), pass))
            }
            prefix.append(segment)
        }
        return result
    }

    /// The latest pass a repeat (by its execution key) has run: the highest pass any execution under it records, else
    /// the repeat's own `pass`; nil before its first pass.
    static func latestPass(ofRepeat key: String, in run: WorkflowRun) -> Int? {
        run.executions.keys.compactMap { k in passes(in: k).first { $0.repeatKey == key }?.pass }.max()
            ?? run.executions[key]?.pass
    }

    /// "pass 2 of 3" for a repeat's execution, counting the passes the user added after the cap.
    static func passText(_ pass: Int, of node: RepeatNode, execution: NodeExecution?) -> String {
        "pass \(pass) of \(node.maxIterations + (execution?.extraPasses ?? 0))"
    }

    /// The execution that waits for the user: one waiting for the run's reason first (a session waiting rather than a
    /// gate that cannot be answered yet), then the deepest (a step in a repeat rather than the repeat), then by key.
    static func waitingExecution(_ run: WorkflowRun) -> NodeExecution? {
        let waiting = run.executions.values.filter { $0.state == .needsUser }
        guard case .needsUser(let reason) = run.status else { return waiting.sorted(by: deepestFirst).first }
        return waiting.sorted { a, b in
            (a.needs == reason) != (b.needs == reason) ? a.needs == reason : deepestFirst(a, b)
        }.first
    }

    /// The innermost repeat a running execution is in ("code-loop pass 2 of 3"), else the running node's title.
    private static func runningDetail(_ run: WorkflowRun) -> String? {
        let running = run.executions.values.filter { $0.state == .running }.sorted(by: deepestFirst)
        for e in running {
            guard let (repeatKey, pass) = passes(in: e.key).last,
                  let id = repeatKey.split(separator: "/").last.map(String.init),
                  case .loop(let node)? = run.recipe.node(id) else { continue }
            return "\(node.title ?? node.id) \(passText(pass, of: node, execution: run.executions[repeatKey]))"
        }
        return running.first.flatMap { run.recipe.node($0.nodeID)?.displayTitle }
    }

    /// Deepest key first, then by key, so a running step is named rather than the sequence around it.
    private static func deepestFirst(_ a: NodeExecution, _ b: NodeExecution) -> Bool {
        let da = a.key.split(separator: "/").count, db = b.key.split(separator: "/").count
        return da != db ? da > db : a.key < b.key
    }
}

/// The text for where a run came from: `task` nil when the run started without one, `git` nil when neither a branch nor
/// a base commit is known, `tooltip` empty when there is nothing to list.
struct RunProvenance: Equatable {
    let task: String?
    let git: String?
    let tooltip: String
}
