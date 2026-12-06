import AppKit
import IDEmCore
import IDEmGitUI
import IDEmTasks

/// Something attached to the first prompt of a session.
public struct Attachment: Hashable {
    public enum Kind: String, Hashable { case file, selection, symbol, commit }
    public var kind: Kind
    public var label: String
    public var block: ContentBlock
    public init(kind: Kind, label: String, block: ContentBlock) { self.kind = kind; self.label = label; self.block = block }

    static func relative(_ path: String, root: String?) -> String {
        guard let root, path.hasPrefix(root + "/") else { return (path as NSString).abbreviatingWithTildeInPath }
        return String(path.dropFirst(root.count + 1))
    }

    /// A file: `resource_link` to its `file://` URL.
    public static func file(path: String, root: String?) -> Attachment {
        let rel = relative(path, root: root)
        return Attachment(kind: .file, label: rel, block: .resourceLink(uri: URL(fileURLWithPath: path).absoluteString, name: rel))
    }

    /// An editor selection: an embedded `resource` with the text, labelled `@relpath#Lx-y`.
    public static func selection(path: String, root: String?, text: String, startLine: Int, endLine: Int) -> Attachment {
        let label = "@\(relative(path, root: root))#L\(startLine)-\(endLine)"
        return Attachment(kind: .selection, label: label,
                          block: .resource(uri: URL(fileURLWithPath: path).absoluteString, text: text, mimeType: nil))
    }

    /// A symbol: `resource_link` to the file with a `#L<line>` fragment (1-based line).
    public static func symbol(name: String, path: String, line: Int) -> Attachment {
        Attachment(kind: .symbol, label: name, block: .resourceLink(uri: URL(fileURLWithPath: path).absoluteString + "#L\(line)", name: name))
    }

    /// A commit: `resource` with the text of `git show --stat <sha>`.
    public static func commit(sha: String, subject: String, showStat: String) -> Attachment {
        Attachment(kind: .commit, label: "\(sha.prefix(8)) \(subject)",
                   block: .resource(uri: "git:commit/\(sha)", text: showStat, mimeType: "text/plain"))
    }
}

public struct NewSessionRequest: Equatable {
    public var prompt: String
    public var attachments: [Attachment]
    public var profileID: String
    public var isolate: Bool
    public var mode: String?
    public var provider: String?
    public var model: String?
    /// The worktree the user is viewing: where a "current worktree" (non-isolated) session works.
    public var root: String?
    public var initialTitle: String?
    public var branchTitle: String?
    public var taskOrigin: TaskOrigin?
    public init(prompt: String, attachments: [Attachment], profileID: String, isolate: Bool = true, mode: String? = nil, provider: String? = nil, model: String? = nil, root: String? = nil,
                initialTitle: String? = nil, branchTitle: String? = nil, taskOrigin: TaskOrigin? = nil) {
        self.prompt = prompt; self.attachments = attachments; self.profileID = profileID; self.isolate = isolate; self.mode = mode
        self.provider = provider; self.model = model
        self.root = root; self.initialTitle = initialTitle; self.branchTitle = branchTitle; self.taskOrigin = taskOrigin
    }
}

public extension AgentProfile {
    /// True when the profile's executable resolves on the user PATH.
    var isInstalled: Bool { Shell.which(command) != nil }
}

/// Configures the session before its chat opens.
@MainActor
public final class NewSessionSheet: NSObject {
    public var onStart: ((NewSessionRequest) -> Void)?
    /// Worktree currently open in the project window.
    public var projectRoot: String?
    /// Branch checked out in `projectRoot` (nil when detached); used to label the "Current worktree" option.
    public var currentBranch: String? { didSet { updateRadioTitles() } }

    static func newRadioTitle() -> String { "New worktree — branch agent/<slug>" }
    static let workspaceTitles = ["New worktree", "Current worktree"]
    static func currentRadioTitle(root: String?, branch: String?) -> String {
        let folder = root.map { ($0 as NSString).lastPathComponent } ?? "project"
        return "Current worktree — \(folder) (\(branch ?? "detached HEAD"))"
    }
    private func updateRadioTitles() { refreshIsolationCaption() }
    var currentWorktreeRadioTitle: String { Self.currentRadioTitle(root: projectRoot, branch: currentBranch) }
    var newWorktreeRadioTitle: String { Self.newRadioTitle() }
    /// Overridable for tests; defaults to a PATH lookup.
    public var isInstalled: (AgentProfile) -> Bool = { $0.isInstalled } { didSet { refreshAgent() } }

    private let profiles: [AgentProfile]
    private let attachments: [Attachment]
    private let nameBox = FieldTextBox(placeholder: "Session name (optional)")
    private var nameField: NSTextField { nameBox.field }
    private let initialPrompt: String
    private let branchTitle: String?
    private let taskOrigin: TaskOrigin?
    let panel: NSPanel
    private let agentPopUp = FieldPopUpButton()
    private let modelPopUp = FieldPopUpButton()
    private let warning = NSTextField(wrappingLabelWithString: "")
    private let workspace = QuietSegmentedControl(titles: NewSessionSheet.workspaceTitles)
    private var isolate = true
    /// The models offered for a profile. Defaults to the ones its agent advertised last time.
    public var advertisedModels: (AgentProfile) -> [AgentConfigChoice] = { AgentModelCatalog.advertised(profileID: $0.id) }
    /// Asks the agent for its models when none are known yet (the app wires the session manager's lookup).
    public var loadModels: ((AgentProfile) async -> [AgentConfigChoice])?
    private var loadingModelsFor: Set<String> = []
    /// The model value of each item of the model pop-up; nil is the agent's own default.
    private var modelValues: [String?] = []
    private var sectionLabels: [NSTextField] = []
    private let isolationWarning = NSTextField(wrappingLabelWithString: "")
    private let isolationCaption = NSTextField(wrappingLabelWithString: "")
    private let startButton: FlatButton
    var startTwin: RoastButtonTwin!
    var cancelTwin: RoastButtonTwin!
    var headingLabel: NSTextField!
    private var roastObserver: RoastAppearanceObserver?
    /// Controls only hold weak references to their target: keep the sheet alive while it is on screen.
    private static var presented: [NewSessionSheet] = []
    static var presentedSheets: [NewSessionSheet] { presented }

    public init(profiles: [AgentProfile], defaultProfileID: String, initialAttachments: [Attachment], initialPrompt: String = "",
                initialTitle: String? = nil, branchTitle: String? = nil, taskOrigin: TaskOrigin? = nil) {
        self.profiles = profiles
        self.attachments = initialAttachments
        self.initialPrompt = initialPrompt
        self.branchTitle = branchTitle
        self.taskOrigin = taskOrigin
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        startButton = FlatButton(title: "Start", style: .primary, target: nil, action: nil)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.title = "New Agent Session"
        for p in profiles {
            agentPopUp.addItem(withTitle: p.name)
            agentPopUp.lastItem?.representedObject = p.id
        }
        if let i = profiles.firstIndex(where: { $0.id == defaultProfileID }) { agentPopUp.selectItem(at: i) }
        nameField.stringValue = initialTitle ?? ""
        build()
        refreshAgent()
    }

    // MARK: Pure logic

    public var selectedProfile: AgentProfile? {
        let i = agentPopUp.indexOfSelectedItem
        guard profiles.indices.contains(i) else { return nil }
        return profiles[i]
    }

    /// The request the sheet would start right now.
    public var request: NewSessionRequest? {
        guard let p = selectedProfile else { return nil }
        return NewSessionRequest(prompt: initialPrompt, attachments: attachments,
                                 profileID: p.id, isolate: isolate, mode: nil, model: selectedModel,
                                 root: projectRoot,
                                 initialTitle: nameText.isEmpty ? nil : nameText, branchTitle: branchTitle, taskOrigin: taskOrigin)
    }

    // MARK: UI

    static let sheetWidth: CGFloat = 520

    private func build() {
        let root = RoastSheetRoot()
        root.fill = { $0.panel }
        panel.contentView = root
        roastObserver = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
        root.roastObserver = roastObserver

        let heading = label("New Agent Session", size: 15, weight: .semibold)
        headingLabel = heading

        agentPopUp.target = self; agentPopUp.action = #selector(agentChanged)
        agentPopUp.setAccessibilityLabel("Agent")
        modelPopUp.target = self; modelPopUp.action = #selector(modelChanged)
        modelPopUp.setAccessibilityLabel("Model")
        nameField.setAccessibilityLabel("Session name")
        warning.font = UI.Font.ui(UI.Font.body)
        warning.maximumNumberOfLines = 3

        workspace.onSelect = { [weak self] i in self?.setIsolate(i == 0) }
        workspace.setAccessibilityLabel("Workspace")
        isolationWarning.font = UI.Font.ui(UI.Font.body)
        isolationWarning.textColor = UI.Status.warning
        isolationWarning.stringValue = Self.currentWorktreeWarning
        isolationWarning.isHidden = true
        isolationCaption.font = UI.Font.ui(UI.Font.body); isolationCaption.textColor = .secondaryLabelColor
        isolationCaption.maximumNumberOfLines = 2
        refreshIsolationCaption()

        let cancel = FlatButton(title: "Cancel", style: .secondary, target: self, action: #selector(cancelTapped))
        cancelTwin = RoastButtonTwin(native: cancel, kind: .text(quiet: false), title: "Cancel", key: "\u{1b}", target: self, action: #selector(cancelTapped))
        startTwin = RoastButtonTwin(native: startButton, kind: .primary(shortcut: "⌘↩"), title: "Start", key: "\r", modifiers: [.command],
                                    target: self, action: #selector(startTapped))
        let buttons = NSStackView(views: [NSView()] + cancelTwin.views + startTwin.views)
        buttons.spacing = 8

        // Agent and model side by side, each under its own small label.
        func column(_ title: String, _ field: NSView) -> NSStackView {
            let l = sectionLabel(title)
            let c = NSStackView(views: [l, field])
            c.orientation = .vertical; c.alignment = .leading; c.spacing = 6
            field.widthAnchor.constraint(equalTo: c.widthAnchor).isActive = true
            return c
        }
        let agentColumn = column("Agent", agentPopUp)
        let modelColumn = column("Model", modelPopUp)
        let pickers = NSStackView(views: [agentColumn, modelColumn])
        pickers.distribution = .fillEqually; pickers.spacing = 12; pickers.alignment = .top

        let nameColumn = column("Name", nameBox)
        let workspaceColumn = column("Workspace", workspace)
        workspace.heightAnchor.constraint(equalToConstant: QuietSegmentedControl.height + 4).isActive = true

        let stack = NSStackView(views: [heading, pickers, warning, nameColumn, workspaceColumn, isolationCaption, isolationWarning, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(18, after: heading)
        stack.setCustomSpacing(16, after: pickers)
        stack.setCustomSpacing(16, after: warning)
        stack.setCustomSpacing(8, after: workspaceColumn)
        stack.setCustomSpacing(6, after: isolationCaption)
        stack.setCustomSpacing(22, after: isolationWarning)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            root.widthAnchor.constraint(equalToConstant: Self.sheetWidth),
        ])
        for v in [pickers, nameColumn, workspaceColumn, buttons, warning, isolationCaption, isolationWarning] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        refreshAgentImages()
        fitToContent()
        refreshRoast()
    }

    /// The sheet sizes itself to its content (warnings come and go).
    private func fitToContent() {
        guard let root = panel.contentView else { return }
        for _ in 0..<2 {
            root.layoutSubtreeIfNeeded()
            panel.setContentSize(root.fittingSize)
        }
    }

    private func label(_ s: String, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = UI.Font.ui(size, weight)
        return l
    }
    private func sectionLabel(_ s: String) -> NSTextField {
        let l = label(s, size: 12, weight: .medium)
        l.textColor = .secondaryLabelColor
        sectionLabels.append(l)
        return l
    }

    /// Each agent's badge, dimmed (and marked) when its executable is missing.
    private func refreshAgentImages() {
        for (i, p) in profiles.enumerated() {
            guard let item = agentPopUp.item(at: i) else { continue }
            let installed = isInstalled(p)
            item.image = SessionBadgeView.image(provider: p.id, symbol: p.icon, diameter: 22, muted: !installed)
            item.toolTip = installed ? p.command : (p.installHint.isEmpty ? "“\(p.command)” is not on your PATH" : p.installHint)
            item.attributedTitle = installed ? nil : NSAttributedString(string: "\(p.name)  — not installed",
                attributes: [.font: UI.Font.ui(13), .foregroundColor: NSColor.secondaryLabelColor])
        }
        agentPopUp.needsDisplay = true
    }

    private func refreshAgent() {
        refreshAgentImages()
        refreshModels()
        guard let p = selectedProfile else { warning.stringValue = ""; updateStart(); return }
        if isInstalled(p) {
            warning.textColor = .secondaryLabelColor
            warning.stringValue = p.command == "npx" && !p.installHint.isEmpty ? "Fetched on first run if needed: \(p.installHint)" : ""
        } else {
            warning.textColor = UI.Status.danger
            warning.stringValue = "“\(p.command)” was not found on your PATH." + (p.installHint.isEmpty ? "" : " Install: \(p.installHint)")
        }
        warning.isHidden = warning.stringValue.isEmpty
        updateStart()
        if panel.contentView?.subviews.isEmpty == false { fitToContent() }
    }

    static let defaultModelTitle = "Default"
    static let loadingModelsTitle = "Loading models…"

    /// Fills the model pop-up for the chosen agent: its default, then the models it advertises. When none are known
    /// yet, a disabled "Loading models…" line shows while the agent is asked, and the list refills when it answers.
    private func refreshModels() {
        let previous = selectedModel
        modelPopUp.removeAllItems()
        modelValues = []
        modelPopUp.autoenablesItems = false
        modelPopUp.addItem(withTitle: Self.defaultModelTitle)
        modelValues.append(nil)
        guard let p = selectedProfile else { modelPopUp.isEnabled = false; return }
        let choices = advertisedModels(p)
        for c in choices {
            modelPopUp.addItem(withTitle: c.name)
            modelPopUp.lastItem?.toolTip = c.description
            modelValues.append(c.value)
        }
        if choices.isEmpty, p.runner != .xalHeadless, isInstalled(p), let loadModels, !loadingModelsFor.contains(p.id) {
            loadingModelsFor.insert(p.id)
            modelPopUp.addItem(withTitle: Self.loadingModelsTitle)
            modelPopUp.lastItem?.isEnabled = false
            modelValues.append(nil)
            Task { @MainActor [weak self] in
                let found = await loadModels(p)
                guard let self else { return }
                if !found.isEmpty { let known = self.advertisedModels; self.advertisedModels = { $0.id == p.id ? found : known($0) } }
                if self.selectedProfile?.id == p.id { self.refreshModels() }
            }
        }
        modelPopUp.isEnabled = modelPopUp.numberOfItems > 1 || choices.isEmpty
        if let previous, let i = modelValues.firstIndex(of: previous) { modelPopUp.selectItem(at: i) } else { modelPopUp.selectItem(at: 0) }
    }

    /// The chosen model; nil for the agent's own default.
    var selectedModel: String? {
        let i = modelPopUp.indexOfSelectedItem
        return modelValues.indices.contains(i) ? modelValues[i] : nil
    }

    @objc private func agentChanged() { refreshAgent() }
    @objc private func modelChanged() {}

    private func updateStart() {
        let ok = selectedProfile.map(isInstalled) ?? false
        startTwin?.isEnabled = ok
        startButton.needsDisplay = true
    }

    // MARK: Actions

    static let newWorktreeCaption = "The agent works on its own branch, agent/<slug>, in a new Git worktree. Your checkout stays untouched."
    static let currentWorktreeCaption = "The agent works on your current branch in this worktree folder, not in any other checkout of the repository."
    static let currentWorktreeWarning = "The agent will edit your working copy directly, and while the session is open your own edits to those files will also appear in its Review Changes list."

    private func setIsolate(_ on: Bool) {
        isolate = on
        if workspace.selectedSegment != (on ? 0 : 1) { workspace.select(on ? 0 : 1, notify: false) }
        isolationWarning.isHidden = on
        refreshIsolationCaption()
        if panel.contentView?.subviews.isEmpty == false { fitToContent() }
    }
    /// What the chosen workspace means, naming the branch: the new one's pattern, or the current folder and branch.
    private func refreshIsolationCaption() {
        let place = Self.currentRadioTitle(root: projectRoot, branch: currentBranch).replacingOccurrences(of: "Current worktree — ", with: "")
        isolationCaption.stringValue = isolate ? Self.newWorktreeCaption : "\(place): " + Self.currentWorktreeCaption
        isolationCaption.toolTip = isolationCaption.stringValue
    }
    var isolationCaptionText: String { isolationCaption.stringValue }

    @objc private func cancelTapped() { close() }

    @objc private func startTapped() {
        guard startTwin.isEnabled, let r = request else { return }
        let handler = onStart
        close()
        handler?(r)
    }

    /// The sheet's content view, for snapshot tests.
    var snapshotView: NSView { panel.contentView! }

    public func present(in window: NSWindow) {
        Self.presented.append(self)
        window.beginSheet(panel) { [weak self] _ in
            guard let self else { return }
            Self.presented.removeAll { $0 === self }
        }
        panel.makeFirstResponder(nameField)
        refreshModels()
        updateStart()
    }

    private func close() {
        panel.sheetParent?.endSheet(panel)
    }

    // MARK: Test hooks

    var nameText: String {
        get { nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        set { nameField.stringValue = newValue }
    }
    func selectProfile(_ id: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        agentPopUp.selectItem(at: i)
        refreshAgent()
    }
    /// The agents offered, in the order they are shown.
    var agentNames: [String] { profiles.map(\.name) }
    var selectedAgentName: String? { selectedProfile?.name }
    var installedStates: [Bool] { profiles.map(isInstalled) }
    func chooseCurrentWorktree(_ current: Bool) { setIsolate(!current) }
    var modelTitles: [String] { modelPopUp.itemTitles }
    func selectModel(title: String) { modelPopUp.selectItem(withTitle: title) }
    var agentPopUpForTesting: FieldPopUpButton { agentPopUp }
    var nameBoxForTesting: FieldTextBox { nameBox }
    var isolationWarningVisible: Bool { !isolationWarning.isHidden }
    var isolationWarningText: String { isolationWarning.stringValue }
    var isStartEnabled: Bool { startTwin.isEnabled }
    var warningText: String { warning.stringValue }
    var attachmentLabels: [String] { attachments.map(\.label) }
    func clickStart() { startTwin.visible.performClick(nil) }
}
