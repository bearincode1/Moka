import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore
import MokaTasks

/// A run: the header (recipe and title, status, base and branch, controls), the spec strip (artifacts and their
/// approval marks; clicking one opens it), and two tabs: Steps (the outline with live state above the selected node's detail) and Activity
/// (the event log). Follows the runner and updates in place, keeping the outline's selection, scroll and passes. When
/// the run comes to need the user, the node that needs them is selected (once: a later choice of the user's stays).
@MainActor final class RunView: ThemedView {
    var onOpenSession: ((UUID) -> Void)?
    /// Open a file (absolute path) at a 1-based line.
    var onOpenFile: ((String, Int) -> Void)?
    /// Makes the run's worktree Moka's active one.
    var onSwitchWorktree: ((String) -> Void)?
    /// The worktree Moka is on (the panel keeps it up to date).
    var currentWorktree: String? { didSet { if currentWorktree != oldValue { refreshWorktreeButton() } } }
    /// Finish the run: receives its anchor session, once the run's worktree is writable again.
    var onFinish: ((UUID) -> Void)?
    /// Opens the run's pull/merge request (Open PR while in review).
    var onOpenURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var makeSessionView: ((UUID) -> NSView?)?
    /// After the run is deleted: its sessions to delete, and whether to remove its worktree and branch.
    var onDeleted: ((WorkflowRunDeletion) -> Void)?
    /// Asks whether to also remove the worktree and branch: true yes, false no; not called back on Cancel. Tests
    /// replace it.
    var confirmDelete: (@escaping (Bool) -> Void) -> Void = { _ in }

    let runID: UUID
    let outline: RecipeOutlineView
    private let runner: WorkflowRunner
    private let git: WorkflowGit
    private var observerToken: ObserverToken?

    private let titleLabel = lineLabel(font: UI.Font.heading(38), color: RV.text)
    private let recipeLabel = lineLabel(font: UI.Font.ui(13.5), color: RV.secondary)
    /// The run's state as a tilted stamp beside the title ("NEEDS YOU").
    let stamp = StatusStamp()
    /// The status as the old pill read it ("◐ Running"), for the tests.
    private var pillText = ""
    private let detailLabel = lineLabel(font: UI.Font.ui(13.5), color: RV.secondary)
    /// Where the run came from: its task (the key a link when the origin has a web URL), then its branch and base commit.
    private let provenanceLabel = lineLabel(font: UI.Font.ui(13.5), color: RV.secondary)
    /// The provenance as text ("Jira ABC-12 · Fix login   ⎇ branch @ base"), for the tests and VoiceOver.
    private var provenanceString = ""
    /// The task's link, when the origin has an http or https URL.
    private(set) var taskLinkURL: URL?
    /// Tokens per step and in all, as Flows showed them per stage; hidden until some of the run's work reports counts.
    private let usageLabel = WrapLabel("", font: WF.mono(11.5), color: RV.secondary)
    private let buttons: [Control: WorkflowButton]
    private let deleteButton = WorkflowButton(title: "", symbol: "trash", target: nil, action: nil)
    /// Switch to Worktree; its icon alone below `worktreeTitleWidth`.
    let worktreeButton = WorkflowButton(title: "", symbol: "folder", target: nil, action: nil)
    static let worktreeTitleWidth: CGFloat = 1080
    /// The secondary actions (Switch to Worktree, Delete Run…) when the header is too narrow for their buttons.
    let moreButton = WFIconButton(symbol: "more", label: "More", side: 30, target: nil, action: nil)
    /// Below this header width the secondary actions move into the More menu.
    static let compactWidth: CGFloat = 760
    private let specStrip = NSStackView()
    private let tabBar = PillTabBar(titles: RunView.tabTitles, symbols: ["steps", "map", "pulse"])
    static let tabTitles = ["Steps", "Map", "Activity"]
    /// The header (title, stamp, metadata, tabs and controls) and its decorative moka pot.
    private let header = NSView()
    private let headerStack = NSStackView()
    private let tabRow = NSStackView()
    private let controlsRow = NSStackView()
    let headerArt = HeaderArtView()
    /// The tab row stops short of the picture.
    private lazy var tabRowTrailing = tabRow.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -Self.headerInset.width)
    static let headerInset = NSSize(width: 25, height: 24)
    /// The Map tab: the recipe as a picture across the top, the selected node's detail under it. The outline keeps
    /// the selection and the chosen passes; the map shows them.
    let map = RecipeMapView()
    /// The split's first pane: the timeline, or the map in its place.
    private let leftPane = NSView()
    /// The timeline with its "Progress" heading and count.
    private let stepsColumn = NSView()
    private let progressCount = lineLabel(font: UI.Font.display(13, weight: 560), color: RV.text)
    /// The timeline's share of the split while the Map tab has it, to give back.
    private var stepsShare: CGFloat?
    /// On the Map tab the upper pane is as tall as the picture (up to half the room): the rest is the detail's.
    private lazy var mapHeight = leftPane.heightAnchor.constraint(equalToConstant: 200).withPriority(.init(480))
    private let split = ThemedSplitView()
    /// The split's right (or lower) pane: the selected node's detail, in a card.
    private let detailHost = NSView()
    private let detailCard = WFCard(fill: { $0.document })
    private let activityCard = WFCard(fill: { $0.document })
    private let detailPlaceholder = WrapLabel("Select a step to see its output, prompt, transcript and files.",
                                              font: RV.sans(UI.Font.base), color: RV.secondary)
    private let activity = RunActivityView(frame: .zero)
    private(set) var detailView: NSView?
    private(set) var specStripTexts: [String] = []
    private var artifactPopover: NSPopover?
    /// The run's status at the last refresh, to see it come to need the user.
    private var shownStatus: RunStatus?

    private enum Control: String, CaseIterable {
        case pause = "Pause", resume = "Resume", stop = "Stop", retry = "Retry", finish = "Finish…", openPR = "Open PR"

        var symbol: String {
            switch self {
            case .pause: return "pause.fill"
            case .resume: return "play.fill"
            case .stop: return "stop.fill"
            case .retry: return "arrow.clockwise"
            case .finish: return "checkmark.circle.fill"
            case .openPR: return "arrow.up.right.square"
            }
        }
    }

    init(runner: WorkflowRunner, runID: UUID, git: WorkflowGit) {
        self.runner = runner
        self.runID = runID
        self.git = git
        let recipe = runner.run(runID)?.recipe ?? WorkflowRecipe(version: 1, name: "", description: nil, inputs: [:], steps: [])
        outline = RecipeOutlineView(recipe: recipe, mode: .edit)
        buttons = Dictionary(uniqueKeysWithValues: Control.allCases.map {
            ($0, WorkflowButton(title: $0.rawValue, symbol: $0.symbol, style: $0 == .finish ? .primary : .secondary,
                                target: nil, action: nil))
        })
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        confirmDelete = { [weak self] done in self?.deleteAlert(done) }
        build()
        refresh()
        observerToken = runner.addObserver { [weak self] id in
            guard let self, id == self.runID else { return }
            self.refresh()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let token = observerToken {
            let runner = runner
            Task { @MainActor in runner.removeObserver(token) }
        }
    }

    /// Selects a node in the outline and shows its detail.
    func select(node id: String) {
        outline.selectedNodeID = id
        map.selectedNodeID = id
        refreshDetail()
    }

    /// 0 Steps, 1 Map, 2 Activity.
    func selectTab(_ i: Int) { tabBar.select(i) }
    var selectedTab: Int { tabBar.selectedIndex }

    // MARK: Test hooks

    var headerTitle: String { "\(recipeLabel.stringValue) · \(titleLabel.stringValue)" }
    var headerDetail: String { detailLabel.stringValue }
    /// The provenance row's text (tests).
    var provenanceText: String { provenanceString }
    var statusPill: String { pillText }
    /// The tokens line under the header (tests).
    var usageText: String { usageLabel.isHidden ? "" : usageLabel.stringValue }
    var headerButtonTitles: [String] { Control.allCases.filter { buttons[$0]?.isHidden == false }.map(\.rawValue) }
    /// Delete is offered by its button, or in the More menu when the header is narrow.
    var canDelete: Bool { deleteButton.isEnabled && (!deleteButton.isHidden || !moreButton.isHidden) }
    /// The More menu's items (tests).
    var moreMenuTitles: [String] { moreMenu().items.map(\.title) }
    /// The progress count over the steps ("2 of 6").
    var progressText: String { progressCount.stringValue }
    var specStripHidden: Bool { specStrip.isHidden }
    var activityText: String { activity.plainText }
    private(set) var shownExecutionKey: String?

    func tapHeaderButton(_ title: String) {
        guard let control = Control(rawValue: title), let button = buttons[control], !button.isHidden else { return }
        controlTapped(button)
    }

    func tapDelete() { deleteTapped() }

    /// The artifact last shown in a preview, for an artifact no approval gate lists.
    private(set) var previewedArtifact: String?
    func tapArtifact(_ name: String) { openArtifact(name) }

    // MARK: Refresh

    private func refresh() {
        guard let run = runner.run(runID) else { return }
        titleLabel.stringValue = run.title
        recipeLabel.stringValue = run.recipe.name
        pillText = "\(WorkflowStyle.glyph(for: run.status)) \(Self.statusWord(run.status))"
        stamp.text = Self.statusWord(run.status)
        stamp.icon = WorkflowStyle.mark(for: run.status).icon
        stamp.tint = Self.stampTint(run.status)
        stamp.toolTip = WorkflowStyle.statusText(run)
        let steps = run.recipe.allNodes.filter {
            switch $0 { case .step, .command, .review: return true; default: return false }
        }.count
        let cost = runner.cost(runID)
        let usage = runner.usage(runID)
        detailLabel.stringValue = ["\(steps) \(steps == 1 ? "step" : "steps")", cost.map(Self.costText),
                                   usage.map { Self.tokensText($0.total) }]
            .compactMap { $0 }.joined(separator: " · ")
        refreshProvenance(run)
        detailLabel.toolTip = [cost.map(Self.costTip), usage.map { Self.tokensTip($0.total) }].compactMap { $0 }.joined(separator: "\n")
        usageLabel.stringValue = usage.map(Self.usageLine) ?? ""
        usageLabel.isHidden = usage == nil
        let shown = Self.controls(for: run.status)
        for (control, button) in buttons { button.isHidden = !shown.contains(control) }
        refreshWorktreeButton()
        refreshSpecStrip(run)
        outline.update(recipe: run.recipe, mode: .run(run))
        let progress = outline.progress
        progressCount.stringValue = "\(progress.done) of \(progress.total)"
        progressCount.setAccessibilityLabel("\(progress.done) of \(progress.total) steps done")
        activity.update(events: run.events)
        if case .needsUser = run.status, run.status != shownStatus { selectWaitingNode(run) }
        shownStatus = run.status
        refreshMap(run)
        refreshDetail()
    }

    private func refreshWorktreeButton() {
        guard let run = runner.run(runID) else { return }
        let s = WorktreeSwitch(path: run.worktree, branch: run.branch, current: currentWorktree)
        let title = bounds.width >= Self.worktreeTitleWidth ? s.title : ""
        if worktreeButton.title != title { worktreeButton.title = title }
        if worktreeButton.symbol != s.symbol { worktreeButton.symbol = s.symbol }
        worktreeButton.isEnabled = s.isEnabled
        worktreeButton.toolTip = s.toolTip
        worktreeButton.setAccessibilityLabel(s.title)
        worktreeButton.needsDisplay = true
    }

    @objc private func worktreeTapped() {
        if let path = runner.run(runID)?.worktree { onSwitchWorktree?(path) }
    }

    /// The provenance row: "Jira ABC-12 · Fix login   ⎇ moka/fix-login @ a1b2c3d", or "Started without a task" for a run
    /// with no task origin. The key links to the task's URL when it is http or https.
    /// Shown compactly, as the reference's metadata line: the task's key (a link when it has a web URL) and the branch,
    /// each after its icon; the task's title and the base commit are in the tooltip. `provenanceText` keeps the full
    /// line ("Jira ABC-12 · Fix login   ⎇ branch @ base", or "Started without a task   …").
    private func refreshProvenance(_ run: WorkflowRun) {
        let p = WorkflowStyle.provenance(run)
        provenanceString = [p.task ?? "Started without a task", p.git].compactMap { $0 }.joined(separator: "   ")
        let font = UI.Font.ui(13.5)
        let text = NSMutableAttributedString()
        func append(_ s: String, color: NSColor = RV.secondary, attributes: [NSAttributedString.Key: Any] = [:]) {
            text.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color].merging(attributes) { $1 }))
        }
        func icon(_ name: String) {
            guard let image = WF.symbol(name, size: 11, weight: .regular, color: RV.secondary, for: self) else { return }
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = NSRect(x: 0, y: font.descender + 1, width: image.size.width, height: image.size.height)
            text.append(NSAttributedString(attachment: attachment))
            append("  ")
        }
        taskLinkURL = nil
        if let origin = run.taskOrigin {
            icon("tasks")
            if let url = origin.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                append(origin.key, color: RV.accent, attributes: [.link: url])
                taskLinkURL = url
            } else {
                append(origin.key)
            }
        }
        if let branch = run.branch, !branch.isEmpty {
            if text.length > 0 { append("  ·  ", color: RV.dim) }
            icon("branch")
            append(branch)
        } else if let git = p.git {
            if text.length > 0 { append("  ·  ", color: RV.dim) }
            append(git)
        }
        provenanceLabel.attributedStringValue = text
        provenanceLabel.isSelectable = taskLinkURL != nil
        provenanceLabel.isHidden = text.length == 0
        provenanceLabel.toolTip = p.tooltip.isEmpty ? nil : p.tooltip
        provenanceLabel.setAccessibilityLabel(provenanceString)
    }

    /// Selects the node that needs the user, showing the passes of the repeats it is in (their latest pass, as
    /// usual, unless it waits in an earlier one).
    /// The map shows what the timeline shows: the run's states, the passes chosen there, its selection.
    private func refreshMap(_ run: WorkflowRun? = nil) {
        guard let run = run ?? runner.run(runID) else { return }
        map.update(recipe: run.recipe, run: run, selectedPass: outline.selectedPass)
        map.selectedNodeID = outline.selectedNodeID
    }

    private func selectWaitingNode(_ run: WorkflowRun) {
        guard let waiting = WorkflowStyle.waitingExecution(run) else { return }
        for (repeatKey, pass) in WorkflowStyle.passes(in: waiting.key) {
            guard let id = repeatKey.split(separator: "/").last.map(String.init) else { continue }
            let shown: Int? = pass == WorkflowStyle.latestPass(ofRepeat: repeatKey, in: run) ? nil : pass
            if outline.selectedPass[id] != shown { outline.selectedPass[id] = shown }
        }
        outline.reveal(node: waiting.nodeID)
        outline.selectedNodeID = waiting.nodeID
    }

    /// `$0.42`, or `≥ $0.42` when some step sessions report no cost. Same format as the Agents tab's session rows.
    static func costText(_ cost: WorkflowRunCost) -> String {
        let usd = cost.usd > 0 && cost.usd < 0.01 ? String(format: "$%.3f", cost.usd) : String(format: "$%.2f", cost.usd)
        return cost.complete ? usd : "≥ \(usd)"
    }

    /// `7,350 tokens`, or `≥ 7,350 tokens` when some of the work reported none.
    static func tokensText(_ u: WorkflowUsage) -> String {
        (u.isPartial ? "≥ " : "") + "\(SessionFormat.grouped(u.tokens.total)) tokens"
    }

    static func tokensTip(_ u: WorkflowUsage) -> String {
        "Tokens the agents reported: input \(SessionFormat.grouped(u.tokens.input)) · output \(SessionFormat.grouped(u.tokens.output))"
            + (u.tokens.cachedInput > 0 ? " · of the input cached \(SessionFormat.grouped(u.tokens.cachedInput))" : "")
            + (u.isPartial ? "\n\(u.unreported) of \(u.reported + u.unreported) sessions or reviews reported no counts, so the total is partial." : "")
    }

    /// `plan 1,350  ·  review Unavailable  ·  Total 7,350 (partial)`.
    static func usageLine(_ usage: WorkflowRunUsage) -> String {
        func value(_ u: WorkflowUsage) -> String {
            (u.isUnavailable ? "Unavailable" : SessionFormat.grouped(u.tokens.total)) + (u.isPartial ? " (partial)" : "")
        }
        return (usage.steps.map { "\($0.title) \(value($0.usage))" } + ["Total \(value(usage.total))"]).joined(separator: "  ·  ")
    }

    static func costTip(_ cost: WorkflowRunCost) -> String {
        "Spend reported by the agents of this run's step sessions"
            + (cost.complete ? "." : "; some sessions report none, so the run cost at least this.")
            + " Review steps are not included."
    }

    private static func statusWord(_ status: RunStatus) -> String { WorkflowStyle.statusWord(status) }

    /// The stamp's ink: the accent while the run needs the user, else its state's colour.
    private static func stampTint(_ status: RunStatus) -> NSColor {
        switch status {
        case .needsUser: return RV.accent
        case .running: return RV.orange
        case .failed: return RV.red
        case .finished, .completed: return RV.green
        case .paused: return RV.yellow
        case .inReview: return RV.blue
        case .stopped: return RV.secondary
        }
    }

    private static func controls(for status: RunStatus) -> Set<Control> {
        switch status {
        case .running, .needsUser: return [.pause, .stop]
        case .paused: return [.resume, .stop]
        case .stopped: return [.resume]
        case .failed: return [.retry]
        case .completed: return [.finish]
        case .inReview: return [.openPR]
        case .finished: return []
        }
    }

    // MARK: Spec strip

    private func refreshSpecStrip(_ run: WorkflowRun) {
        let marks = artifactMarks(run)
        let texts = marks.map { m in m.approved ? (m.changed ? "\(m.name) ✓ changed since approval" : "\(m.name) ✓") : m.name }
        guard texts != specStripTexts || specStrip.views.isEmpty else { return }
        specStripTexts = texts
        let views: [NSView] = marks.map { m in
                let text = NSMutableAttributedString(attributedString: RV.attributed(m.name, UI.Font.ui(13), RV.text))
                if m.approved { text.append(RV.attributed(" ✓", UI.Font.ui(13, .semibold), RV.green)) }
                if m.changed { text.append(RV.attributed(" changed since approval", UI.Font.ui(12), RV.orange)) }
                let label = lineLabel()
                label.attributedStringValue = text
                label.setContentCompressionResistancePriority(.init(760), for: .horizontal)
                let chip = ChipView(label, symbol: "doc")
                chip.setAccessibilityLabel("Spec \(m.name)" + (m.approved ? ", approved" : "") + (m.changed ? ", changed since approval" : ""))
                chip.toolTip = m.path
                chip.identifier = NSUserInterfaceItemIdentifier(m.name)
                chip.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(artifactClicked(_:))))
                return chip
            }
        specStrip.setViews(views, in: .leading)
        specStrip.isHidden = marks.isEmpty
    }

    /// The recipe's declared artifacts in recipe order: approved when an approval records it, changed when the runner
    /// finds its file no longer matches the latest approval (or missing).
    private func artifactMarks(_ run: WorkflowRun) -> [(name: String, path: String?, approved: Bool, changed: Bool)] {
        WorkflowRunner.declaredArtifacts(run).map { a in
            let approved = run.approvals.contains { $0.artifact == a.name }
            return (a.name, a.path, approved, approved && runner.artifactChangedSinceApproval(run.id, artifact: a.name))
        }
    }

    @objc private func artifactClicked(_ sender: NSClickGestureRecognizer) {
        if let name = sender.view?.identifier?.rawValue { openArtifact(name) }
    }

    /// Shows the approval gate that lists the artifact, else a preview of it below its place in the strip.
    private func openArtifact(_ name: String) {
        guard let run = runner.run(runID) else { return }
        let gate = run.recipe.allNodes.lazy.compactMap { node -> ApprovalNode? in
            if case .approval(let a) = node, a.artifacts.contains(name) { return a }
            return nil
        }.first
        if let gate {
            if tabBar.selectedIndex == 2 { tabBar.select(0) }
            select(node: gate.id)
            (detailView as? ApprovalDetailView)?.selectArtifact(name)
            return
        }
        previewedArtifact = name
        let preview = ArtifactPreviewView(name: name, url: WorkflowRunner.artifactURL(run, name))
        preview.onOpenFile = { [weak self] path, line in
            self?.artifactPopover?.close()
            self?.onOpenFile?(path, line)
        }
        guard let anchor = specStrip.views.first(where: { $0.identifier?.rawValue == name }), anchor.window != nil else { return }
        let controller = NSViewController()
        controller.view = preview
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        artifactPopover = popover
    }

    // MARK: Detail

    /// Shows the selected node's execution (for the passes chosen in the outline), keeping the view when it is the
    /// same execution so its tab and scroll survive updates.
    private func refreshDetail() {
        guard let run = runner.run(runID), let id = outline.selectedNodeID, let node = run.recipe.node(id),
              let key = outline.executionKey(of: id) else {
            shownExecutionKey = nil
            show(nil)
            return
        }
        shownExecutionKey = key
        let execution = run.executions[key]
        if execution?.state == .needsUser, execution?.needs == .sessionWaiting {
            let view = (detailView as? SessionWaitingView).flatMap { $0.key == key ? $0 : nil }
                ?? SessionWaitingView(key: key, title: node.displayTitle)
            view.onOpenSession = { [weak self] sid in self?.onOpenSession?(sid) }
            // A gate waiting for its revise step's session to settle has not recorded it yet.
            var reviseSession: UUID? {
                guard case .approval(let gate) = node, let stepKey = run.latest[gate.reviseStep] else { return nil }
                return run.executions[stepKey]?.sessionID
            }
            view.update(sessionID: execution?.sessionID ?? reviseSession)
            show(view)
        } else if case .step = node, let execution, execution.state == .needsUser, execution.needs == .questions,
                  let questions = execution.questions {
            // A new round of questions is a new pane.
            let view = (detailView as? QuestionsDetailView).flatMap { $0.key == key && $0.questions == questions ? $0 : nil }
                ?? QuestionsDetailView(runner: runner, runID: runID, key: key, title: node.displayTitle,
                                       execution: execution)
            show(view)
            view.update()
        } else if case .loop(let loop) = node, let execution, execution.state == .needsUser,
                  execution.needs == .loopCap {
            let view = (detailView as? CapDetailView).flatMap { $0.key == key ? $0 : nil }
                ?? CapDetailView(runner: runner, runID: runID, key: key, node: loop)
            show(view)
            view.update(execution: execution)
        } else if case .approval(let gate) = node {
            let view = (detailView as? ApprovalDetailView).flatMap { $0.key == key ? $0 : nil }
                ?? ApprovalDetailView(runner: runner, runID: runID, key: key, node: gate)
            view.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
            view.onOpenURL = { [weak self] url in self?.onOpenURL(url) }
            show(view)
            view.update(run: run, execution: execution)
        } else if case .command(let command) = node {
            let view = (detailView as? CommandDetailView).flatMap { $0.key == key ? $0 : nil }
                ?? CommandDetailView(runner: runner, runID: runID, key: key, node: command)
            show(view)
            view.update(execution: execution)
        } else if case .review(let review) = node {
            let view = (detailView as? ReviewDetailView).flatMap { $0.key == key ? $0 : nil }
                ?? ReviewDetailView(runner: runner, runID: runID, key: key, node: review)
            view.onOpenSession = { [weak self] sid in self?.onOpenSession?(sid) }
            view.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
            show(view)
            view.update(run: run, execution: execution)
        } else if case .step(let step) = node, execution?.ranCommand == true {
            // A step that ran its command: no session to open, the command's result instead.
            let command = CommandNode(id: step.id, title: step.title, run: step.command ?? "",
                                      timeoutSec: step.commandTimeoutSec ?? StepNode.defaultCommandTimeout)
            let view = (detailView as? CommandDetailView).flatMap { $0.key == key ? $0 : nil }
                ?? CommandDetailView(runner: runner, runID: runID, key: key, node: command)
            show(view)
            view.update(execution: execution)
        } else if case .step = node {
            let previous = detailView as? StepDetailView
            let view = previous.flatMap { $0.key == key ? $0 : nil } ?? {
                let v = StepDetailView(runner: runner, git: git, runID: runID, key: key, title: node.displayTitle)
                if let previous { v.selectTab(previous.selectedTab) }
                return v
            }()
            view.onOpenSession = { [weak self] sid in self?.onOpenSession?(sid) }
            view.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
            view.makeSessionView = { [weak self] sid in self?.makeSessionView?(sid) }
            show(view)
            view.update(run: run, execution: execution)
        } else {
            let view = (detailView as? NodeStateView).flatMap { $0.key == key ? $0 : nil }
                ?? NodeStateView(key: key, title: node.displayTitle)
            view.update(execution: execution)
            show(view)
        }
    }

    private func show(_ view: NSView?) {
        detailPlaceholder.isHidden = view != nil
        guard view !== detailView else { return }
        detailView?.removeFromSuperview()
        detailView = view
        guard let view else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        detailCard.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: detailCard.topAnchor), view.bottomAnchor.constraint(equalTo: detailCard.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: detailCard.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: detailCard.trailingAnchor),
        ])
    }

    // MARK: Actions

    @objc private func controlTapped(_ sender: WorkflowButton) {
        guard let control = Control(rawValue: sender.title), let run = runner.run(runID) else { return }
        switch control {
        case .pause: runner.pause(runID)
        case .resume: runner.resume(runID)
        case .stop: runner.stop(runID)
        case .retry:
            // The innermost failed execution; retrying it resets the containers around it.
            let failed = run.executions.values.filter { $0.state == .failed }
                .max { $0.key.split(separator: "/").count < $1.key.split(separator: "/").count }
            if let failed { runner.retry(runID, key: failed.key) } else { runner.resume(runID) }
        case .finish:
            // The finish sheet commits, merges or removes the worktree: write access comes back first.
            guard let anchor = run.anchorSession, !finishing else { return }
            finishing = true
            Task { @MainActor [weak self, runner, runID] in
                await runner.prepareForFinish(runID)
                self?.finishing = false
                self?.onFinish?(anchor)
            }
        case .openPR:
            if case .inReview(let url) = run.status, let u = URL(string: url) { onOpenURL(u) }
        }
    }

    /// Set while Finish… waits for the worktree to be writable again.
    private var finishing = false

    /// Deleting the run drops this view (the panel lets go of a deleted run's view), so everything the deletion needs
    /// afterwards is captured strongly. The button stays disabled from the confirmation on, so the run is deleted once.
    @objc private func deleteTapped() {
        guard !deleting, let anchor = runner.run(runID).map({ $0.anchorSession }) else { return }
        confirmDelete { [weak self, runner, runID] removeWorktree in
            guard let self, !self.deleting else { return }
            self.deleting = true
            let onDeleted = self.onDeleted
            Task { @MainActor in
                let sessions = await runner.delete(runID)
                onDeleted?(WorkflowRunDeletion(anchor: anchor, sessions: sessions, removeWorktree: removeWorktree))
            }
        }
    }

    /// Set from the delete confirmation on.
    private var deleting = false { didSet { deleteButton.isEnabled = !deleting } }

    private func deleteAlert(_ done: @escaping (Bool) -> Void) {
        guard let run = runner.run(runID) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete run “\(run.title)”?"
        alert.informativeText = "Also remove the run's worktree and branch?"
            + (run.branch.map { " Removing them deletes \($0) and any uncommitted changes." } ?? "")
        alert.addButton(withTitle: "Delete Run and Worktree")
        alert.addButton(withTitle: "Delete Run Only")
        alert.addButton(withTitle: "Cancel")
        let go: (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .alertFirstButtonReturn: done(true)
            case .alertSecondButtonReturn: done(false)
            default: break
            }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: go) } else { go(alert.runModal()) }
    }

    // MARK: Layout

    private func build() {
        fill = { $0.editor }
        outline.onSelect = { [weak self] _ in
            self?.refreshMap()
            self?.refreshDetail()
        }
        map.onSelect = { [weak self] id in
            self?.outline.reveal(node: id)
            self?.select(node: id)
        }
        for button in buttons.values {
            button.target = self
            button.action = #selector(controlTapped(_:))
        }
        worktreeButton.target = self
        worktreeButton.action = #selector(worktreeTapped)
        deleteButton.target = self
        deleteButton.action = #selector(deleteTapped)
        deleteButton.toolTip = "Delete Run…"
        deleteButton.setAccessibilityLabel("Delete Run…")
        moreButton.target = self
        moreButton.action = #selector(moreTapped)
        moreButton.isHidden = true

        // Header: the title and its stamp; the recipe, task, branch and counts; the tabs, with the run's controls at
        // the end of their row; the moka pot bottom-right, behind nothing and in nobody's way.
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setAccessibilityRole(.staticText)
        let titleRow = NSStackView(views: [titleLabel, stamp])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 14
        for v in [recipeLabel, detailLabel, provenanceLabel] {
            v.lineBreakMode = .byTruncatingTail
            v.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        }
        recipeLabel.setContentCompressionResistancePriority(.init(260), for: .horizontal)
        specStrip.orientation = .horizontal
        specStrip.alignment = .centerY
        specStrip.spacing = 6
        specStrip.setClippingResistancePriority(.init(760), for: .horizontal)
        let metaRow = NSStackView(views: [provenanceLabel, Self.dot(), recipeLabel, Self.dot(), detailLabel, specStrip])
        metaRow.orientation = .horizontal
        metaRow.alignment = .centerY
        metaRow.spacing = 9
        controlsRow.orientation = .horizontal
        controlsRow.alignment = .centerY
        controlsRow.spacing = 8
        controlsRow.setViews([worktreeButton] + Control.allCases.compactMap { buttons[$0] } + [deleteButton, moreButton], in: .leading)
        controlsRow.setHuggingPriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        tabRow.setViews([tabBar, spacer, controlsRow], in: .leading)
        tabRow.orientation = .horizontal
        tabRow.alignment = .centerY
        tabRow.spacing = 12
        headerStack.setViews([titleRow, metaRow, usageLabel], in: .leading)
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 8
        headerStack.setCustomSpacing(10, after: titleRow)
        headerArt.translatesAutoresizingMaskIntoConstraints = true
        header.addSubview(headerArt)
        for v in [headerStack, tabRow] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(v)
        }
        let inset = Self.headerInset
        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: header.topAnchor, constant: inset.height),
            headerStack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: inset.width),
            headerStack.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -inset.width),
            titleRow.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor, constant: -2 * inset.width),
            metaRow.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor, constant: -2 * inset.width),
            usageLabel.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -2 * inset.width).withPriority(.init(700)),
            tabRow.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 16),
            tabRow.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: inset.width),
            tabRowTrailing,
            header.bottomAnchor.constraint(equalTo: tabRow.bottomAnchor, constant: 16),
        ])

        // The steps column: "Progress" and its count over the timeline.
        let progressTitle = lineLabel("Progress", font: UI.Font.heading(17), color: RV.text)
        let progressSpacer = NSView()
        progressSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let progressRow = NSStackView(views: [progressTitle, progressSpacer, progressCount])
        progressRow.orientation = .horizontal
        progressRow.alignment = .firstBaseline
        progressRow.edgeInsets = NSEdgeInsets(top: 0, left: 11, bottom: 0, right: 6)
        for v in [progressRow, outline] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            stepsColumn.addSubview(v)
        }
        NSLayoutConstraint.activate([
            progressRow.topAnchor.constraint(equalTo: stepsColumn.topAnchor),
            progressRow.heightAnchor.constraint(equalToConstant: 40),
            progressRow.leadingAnchor.constraint(equalTo: stepsColumn.leadingAnchor),
            progressRow.trailingAnchor.constraint(equalTo: stepsColumn.trailingAnchor),
            outline.topAnchor.constraint(equalTo: progressRow.bottomAnchor),
            outline.leadingAnchor.constraint(equalTo: stepsColumn.leadingAnchor, constant: 4),
            outline.trailingAnchor.constraint(equalTo: stepsColumn.trailingAnchor, constant: -4),
            outline.bottomAnchor.constraint(equalTo: stepsColumn.bottomAnchor),
        ])

        // Steps: the timeline beside the selected node's document (above it when the panel is narrow), 14 pt apart.
        detailHost.translatesAutoresizingMaskIntoConstraints = true
        detailCard.addSubview(detailPlaceholder)
        detailPlaceholder.alignment = .center
        pin(detailCard, to: detailHost)
        NSLayoutConstraint.activate([
            detailPlaceholder.centerYAnchor.constraint(equalTo: detailCard.centerYAnchor),
            detailPlaceholder.leadingAnchor.constraint(equalTo: detailCard.leadingAnchor, constant: 24),
            detailPlaceholder.trailingAnchor.constraint(equalTo: detailCard.trailingAnchor, constant: -24),
        ])
        split.isVertical = true
        split.islandGap = Self.columnGap
        split.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        leftPane.frame = NSRect(x: 0, y: 0, width: 260, height: 500)
        map.isHidden = true
        for v in [stepsColumn, map] as [NSView] { pin(v, to: leftPane) }
        detailHost.frame = NSRect(x: 274, y: 0, width: 526, height: 500)
        split.addArrangedSubview(leftPane)
        split.addArrangedSubview(detailHost)
        // The timeline holds its size above what the detail's contents prefer (the changes list's file column asks for
        // its width at 400): switching tabs never moves the divider.
        split.setHoldingPriority(.init(450), forSubviewAt: 0)
        split.setHoldingPriority(.init(240), forSubviewAt: 1)
        NSLayoutConstraint.activate([
            leftPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
            leftPane.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
            detailHost.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
            detailHost.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
        ])
        activity.translatesAutoresizingMaskIntoConstraints = false
        activityCard.addSubview(activity)
        activityCard.isHidden = true
        NSLayoutConstraint.activate([
            activity.topAnchor.constraint(equalTo: activityCard.topAnchor, constant: 6),
            activity.leadingAnchor.constraint(equalTo: activityCard.leadingAnchor, constant: 8),
            activity.trailingAnchor.constraint(equalTo: activityCard.trailingAnchor),
            activity.bottomAnchor.constraint(equalTo: activityCard.bottomAnchor, constant: -6),
        ])
        tabBar.onSelect = { [weak self] i in self?.showTab(i) }

        for v in [header, split, activityCard] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let body = Self.bodyInsets
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor), header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: header.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: leadingAnchor, constant: body.left),
            split.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -body.right),
            split.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -body.bottom),
            activityCard.topAnchor.constraint(equalTo: header.bottomAnchor),
            activityCard.leadingAnchor.constraint(equalTo: leadingAnchor, constant: body.left),
            activityCard.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -body.right),
            activityCard.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -body.bottom),
        ])
    }

    /// The quiet "·" between metadata.
    private static func dot() -> NSTextField { lineLabel("·", font: UI.Font.ui(13.5), color: RV.dim) }

    /// The body's margins and the gap between the steps and the document (Folio II).
    static let bodyInsets = NSEdgeInsets(top: 0, left: 17, bottom: 15, right: 17)
    static let columnGap: CGFloat = 14
    /// The steps column's share of the body, side by side.
    static let stepsShare: CGFloat = 0.27

    // MARK: Header room

    /// Fits the header to its width: the picture takes up to 37 % of it (400 × 170 at most) right of everything else,
    /// and shrinks, then hides, before anything else gives way; below `compactWidth` the secondary actions move into
    /// the More menu. Title, stamp, state and the primary action always stay.
    private func fitHeader() {
        let width = header.bounds.width
        guard width > 0 else { return }
        let compact = width < Self.compactWidth
        let deleteShown = !compact
        if deleteButton.isHidden == deleteShown || worktreeButton.isHidden == deleteShown || moreButton.isHidden != deleteShown {
            deleteButton.isHidden = !deleteShown
            worktreeButton.isHidden = !deleteShown
            moreButton.isHidden = deleteShown
        }
        let inset = Self.headerInset.width
        let content = max(headerStack.arrangedSubviews.filter { !$0.isHidden && $0 !== usageLabel }
                            .map { $0.fittingSize.width }.max() ?? 0,
                          tabBar.fittingSize.width + tabRow.spacing + controlsRow.fittingSize.width)
        let room = width - inset - content - 16
        var art = min(HeaderArtView.maxSize.width, (width * 0.37).rounded(.down), room)
        if art < 150 || header.bounds.height < 60 { art = 0 }
        let artFrame = NSRect(x: width - art, y: 0, width: art, height: header.bounds.height)
        if headerArt.frame != artFrame { headerArt.frame = artFrame; headerArt.needsDisplay = true }
        headerArt.isHidden = art == 0
        let trailing = -(art > 0 ? art + 12 : inset)
        if tabRowTrailing.constant != trailing { tabRowTrailing.constant = trailing }
    }

    @objc private func moreTapped() {
        moreMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 4), in: moreButton)
    }

    /// The secondary actions folded into More: Switch to Worktree and Delete Run…, as their buttons would offer them.
    func moreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let worktree = NSMenuItem(title: worktreeButton.accessibilityLabel() ?? "Switch to Worktree",
                                  action: #selector(worktreeTapped), keyEquivalent: "")
        worktree.target = self
        worktree.isEnabled = worktreeButton.isEnabled
        worktree.toolTip = worktreeButton.toolTip
        menu.addItem(worktree)
        menu.addItem(.separator())
        let delete = NSMenuItem(title: "Delete Run…", action: #selector(deleteTapped), keyEquivalent: "")
        delete.target = self
        delete.isEnabled = deleteButton.isEnabled
        menu.addItem(delete)
        return menu
    }

    /// Side by side from this width; the timeline above the detail below it.
    static let sideBySideWidth: CGFloat = 720

    /// Steps and Map share the split: the timeline beside the detail (above it when narrow), or the map above it.
    private func showTab(_ i: Int) {
        split.isHidden = i == 2
        activityCard.isHidden = i != 2
        guard i != 2 else { return }
        let showMap = i == 1
        guard showMap == map.isHidden else { return }
        if showMap {
            let total = split.isVertical ? split.bounds.width : split.bounds.height
            if total > 0 { stepsShare = (split.isVertical ? leftPane.frame.width : leftPane.frame.height) / total }
        }
        map.isHidden = !showMap
        stepsColumn.isHidden = showMap
        outline.isHidden = showMap
        if !showMap { mapHeight.isActive = false }
        arrange(force: true)
    }

    /// Lays the timeline beside the detail when there is room, above it otherwise; the map always above it, at its
    /// own height up to half the room. Done as the frame changes, outside the layout pass.
    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        // After the layout pass that is setting this frame: changing the split inside it leaves this view with a stale
        // frame (its contents draw, but the part outside the old frame takes no clicks).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.arrange(force: false)
            if widthChanged { self.refreshWorktreeButton() }
            if !self.map.isHidden, widthChanged { self.placeMapDivider() }
        }
    }

    private func arrange(force: Bool) {
        let mapShown = !map.isHidden
        let sideBySide = !mapShown && bounds.width >= Self.sideBySideWidth
        guard force || split.isVertical != sideBySide else { return }
        split.isVertical = sideBySide
        split.adjustSubviews()
        if mapShown { placeMapDivider(); return }
        let share: CGFloat = stepsShare ?? (sideBySide ? Self.stepsShare : 0.42)
        stepsShare = nil
        let total = sideBySide ? split.bounds.width : split.bounds.height
        if total > 0 { split.setPosition(sideBySide ? max(220, (total * share).rounded()) : (total * share).rounded(), ofDividerAt: 0) }
    }

    private func placeMapDivider() {
        guard !map.isHidden, split.bounds.height > 0 else { return }
        split.layoutSubtreeIfNeeded()
        let wanted = max(80, min(map.intrinsicContentSize.height, (split.bounds.height / 2).rounded()))
        mapHeight.constant = wanted
        mapHeight.isActive = true
        split.setPosition(wanted, ofDividerAt: 0)
    }

    override func layout() {
        super.layout()
        fitHeader()
        // The first time the split has its size, give the timeline its share (later the user's divider stays).
        guard !placedDivider, split.bounds.width > 0, split.bounds.height > 0 else { return }
        placedDivider = true
        if !map.isHidden {
            DispatchQueue.main.async { [weak self] in self?.placeMapDivider() }
            return
        }
        let total = split.isVertical ? split.bounds.width + Self.columnGap : split.bounds.height
        let share: CGFloat = split.isVertical ? max(220, total * Self.stepsShare) : total * 0.42
        DispatchQueue.main.async { [weak self] in self?.split.setPosition(share.rounded(), ofDividerAt: 0) }
    }
    private var placedDivider = false
}

// MARK: - Activity

/// The Activity tab: the run's events as a terminal-style log in the Flows activity style. Events the runner writes as
/// "● …" are top-level lines; everything else ("└ …", "▶ Resumed", …) hangs under them.
@MainActor final class RunActivityView: NSView {
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private var shown: [RunEvent]?
    private static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 27, height: 22)
        text.isVerticallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    var plainText: String { text.string }

    func update(events: [RunEvent]) {
        guard events != shown else { return }
        shown = events
        text.textStorage?.setAttributedString(Self.render(events))
        text.scrollToEndOfDocument(nil)
    }

    static func color(_ level: String) -> NSColor {
        switch level {
        case "ok": return RV.green
        case "warn": return RV.orange
        case "error": return RV.red
        default: return RV.text
        }
    }

    static func render(_ events: [RunEvent]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        para.headIndent = 112 // wrapped lines align with the text, past the time and bullet
        for (i, e) in events.enumerated() {
            let milestone = e.text.hasPrefix("● ")
            let body = milestone || e.text.hasPrefix("└ ") ? String(e.text.dropFirst(2)) : e.text
            if i > 0 { out.append(RV.attributed(milestone ? "\n\n" : "\n", UI.Font.ui(7), RV.dim)) }
            out.append(RV.attributed(time.string(from: e.at) + "   ", UI.Font.monoUI(11.5), RV.dim))
            let bulletColor = e.level == "info" ? (milestone ? RV.accent : RV.dim) : color(e.level)
            out.append(RV.attributed(milestone ? "●  " : "  └ ", RV.mono(11, bold: milestone), bulletColor))
            out.append(RV.attributed(body, UI.Font.ui(14, milestone ? .semibold : .regular), milestone && e.level == "info" ? RV.text : color(e.level)))
        }
        out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
        if events.isEmpty { out.append(RV.attributed("No activity yet.", UI.Font.ui(14), RV.secondary)) }
        return out
    }
}
