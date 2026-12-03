import AppKit
import IDEmCore
import IDEmGit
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

/// "New Agent Session" sheet: prompt, attachments, agent and isolation choice.
@MainActor
public final class NewSessionSheet: NSObject {
    public var onStart: ((NewSessionRequest) -> Void)?
    /// Project folder (file picker start, git log); nil disables Commit.
    public var projectRoot: String?
    /// Branch checked out in `projectRoot` (nil when detached); used to label the "Current worktree" option.
    public var currentBranch: String? { didSet { updateRadioTitles() } }

    static func newRadioTitle() -> String { "New worktree — branch agent/<slug>" }
    static func currentRadioTitle(root: String?, branch: String?) -> String {
        let folder = root.map { ($0 as NSString).lastPathComponent } ?? "project"
        return "Current worktree — \(folder) (\(branch ?? "detached HEAD"))"
    }
    private func updateRadioTitles() {
        newRadio.title = Self.newRadioTitle()
        currentRadio.title = Self.currentRadioTitle(root: projectRoot, branch: currentBranch)
    }
    var currentWorktreeRadioTitle: String { currentRadio.title }
    var newWorktreeRadioTitle: String { newRadio.title }
    /// Current editor selection as an attachment (nil when there is none).
    public var selectionProvider: (() -> Attachment?)?
    /// Opens the app's symbol palette and reports the chosen symbol.
    public var symbolPicker: ((@escaping (Attachment) -> Void) -> Void)? { didSet { symbolButton.isHidden = symbolPicker == nil } }
    /// Overridable for tests; defaults to a PATH lookup.
    public var isInstalled: (AgentProfile) -> Bool = { $0.isInstalled } { didSet { refreshAgent() } }

    private let profiles: [AgentProfile]
    private var attachments: [Attachment]
    private let initialTitle: String?
    private let branchTitle: String?
    private let taskOrigin: TaskOrigin?
    private let panel: NSPanel
    private let promptView = NSTextView()
    private let chipStack = NSStackView()
    private let xalProviderField = NSTextField()
    private let xalModelField = NSTextField()
    private var xalConfigRow: NSStackView?
    private var xalConfigNote: NSTextField?
    private let agentPopup = FlatPopUpButton(frame: .zero, pullsDown: false)
    private let warning = NSTextField(wrappingLabelWithString: "")
    private let newRadio = FlatToggleButton(title: "New worktree — branch agent/<slug>", radio: true, target: nil, action: nil)
    private let currentRadio = FlatToggleButton(title: "Current worktree", radio: true, target: nil, action: nil)
    private let isolationWarning = NSTextField(wrappingLabelWithString: "")
    private let isolationCaption = NSTextField(labelWithString: "")
    private let selectionButton: FlatButton
    private let symbolButton: FlatButton
    private let startButton: FlatButton
    /// Controls only hold weak references to their target: keep the sheet alive while it is on screen.
    private static var presented: [NewSessionSheet] = []
    static var presentedSheets: [NewSessionSheet] { presented }

    public init(profiles: [AgentProfile], defaultProfileID: String, initialAttachments: [Attachment], initialPrompt: String = "",
                initialTitle: String? = nil, branchTitle: String? = nil, taskOrigin: TaskOrigin? = nil) {
        self.profiles = profiles
        self.attachments = initialAttachments
        self.initialTitle = initialTitle
        self.branchTitle = branchTitle
        self.taskOrigin = taskOrigin
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
        selectionButton = FlatButton(title: "＋ Selection", style: .secondary, target: nil, action: nil)
        symbolButton = FlatButton(title: "＋ Symbol…", style: .secondary, target: nil, action: nil)
        startButton = FlatButton(title: "Start", style: .primary, target: nil, action: nil)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.title = "New Agent Session"
        for p in profiles { agentPopup.addItem(withTitle: p.name); agentPopup.lastItem?.representedObject = p.id }
        if let i = profiles.firstIndex(where: { $0.id == defaultProfileID }) { agentPopup.selectItem(at: i) }
        promptView.string = initialPrompt
        build()
        refreshChips()
        refreshAgent()
    }

    // MARK: Pure logic

    public var selectedProfile: AgentProfile? {
        guard let id = agentPopup.selectedItem?.representedObject as? String else { return nil }
        return profiles.first { $0.id == id }
    }

    /// The request the sheet would start right now.
    public var request: NewSessionRequest? {
        guard let p = selectedProfile else { return nil }
        let isXal = p.runner == .xalHeadless
        let provider = xalProviderText.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = xalModelText.trimmingCharacters(in: .whitespacesAndNewlines)
        return NewSessionRequest(prompt: promptView.string.trimmingCharacters(in: .whitespacesAndNewlines), attachments: attachments,
                                 profileID: p.id, isolate: newRadio.state == .on, mode: nil,
                                 provider: isXal && !provider.isEmpty ? provider : nil,
                                 model: isXal && !model.isEmpty ? model : nil, root: projectRoot,
                                 initialTitle: initialTitle, branchTitle: branchTitle, taskOrigin: taskOrigin)
    }

    var xalProviderText: String {
        get { xalProviderField.stringValue }
        set { xalProviderField.stringValue = newValue }
    }
    var xalModelText: String {
        get { xalModelField.stringValue }
        set { xalModelField.stringValue = newValue }
    }
    var xalOptionsVisible: Bool { xalConfigRow?.isHidden == false }

    // MARK: UI

    private func build() {
        let root = ThemedView()
        root.fill = { $0.panel }
        panel.contentView = root

        let heading = label("New Agent Session", size: 15, weight: .semibold)

        promptView.isRichText = false
        promptView.font = .systemFont(ofSize: UI.Font.base)
        promptView.isAutomaticQuoteSubstitutionEnabled = false
        promptView.isAutomaticDashSubstitutionEnabled = false
        promptView.textContainerInset = NSSize(width: 6, height: 6)
        promptView.isVerticallyResizable = true
        promptView.autoresizingMask = [.width]
        promptView.delegate = self
        let scroll = FlatScrollView()
        promptView.drawsBackground = false
        scroll.documentView = promptView
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 5 * 17 + 12).isActive = true

        chipStack.orientation = .vertical
        chipStack.alignment = .leading
        chipStack.spacing = 4

        let file = FlatButton(title: "＋ File…", style: .secondary, target: self, action: #selector(addFile))
        selectionButton.target = self; selectionButton.action = #selector(addSelection)
        symbolButton.target = self; symbolButton.action = #selector(addSymbol)
        symbolButton.isHidden = symbolPicker == nil
        let commit = FlatButton(title: "＋ Commit…", style: .secondary, target: self, action: #selector(addCommit(_:)))
        let attachRow = NSStackView(views: [file, selectionButton, symbolButton, commit])
        attachRow.spacing = 6

        agentPopup.target = self
        agentPopup.action = #selector(agentChanged)
        let agentRow = NSStackView(views: [label("Agent", size: 13, weight: .regular), agentPopup])
        agentRow.spacing = 8
        xalProviderField.placeholderString = "Xal default"
        xalModelField.placeholderString = "Xal default"
        let xalRow = NSStackView(views: [label("Provider", size: 12, weight: .regular), xalProviderField,
                                         label("Model", size: 12, weight: .regular), xalModelField])
        xalConfigRow = xalRow
        xalRow.spacing = 8
        xalProviderField.widthAnchor.constraint(greaterThanOrEqualToConstant: 130).isActive = true
        xalModelField.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        let xalNote = label("Blank values use Xal defaults. Thinking effort is controlled by Xal settings.", size: 11, weight: .regular)
        xalNote.textColor = .secondaryLabelColor
        xalConfigNote = xalNote
        warning.font = .systemFont(ofSize: UI.Font.body)
        warning.maximumNumberOfLines = 3

        newRadio.target = self; newRadio.action = #selector(isolationChanged(_:))
        currentRadio.target = self; currentRadio.action = #selector(isolationChanged(_:))
        newRadio.state = .on
        isolationWarning.font = .systemFont(ofSize: UI.Font.body)
        isolationWarning.textColor = UI.Status.warning
        isolationWarning.stringValue = Self.currentWorktreeWarning
        isolationWarning.isHidden = true
        isolationCaption.font = .systemFont(ofSize: UI.Font.caption); isolationCaption.textColor = .secondaryLabelColor
        isolationCaption.stringValue = Self.newWorktreeCaption

        let cancel = FlatButton(title: "Cancel", style: .secondary, target: self, action: #selector(cancelTapped))
        cancel.keyEquivalent = "\u{1b}"
        startButton.target = self
        startButton.action = #selector(startTapped)
        startButton.keyEquivalent = "\r"
        startButton.keyEquivalentModifierMask = [.command]
        let buttons = NSStackView(views: [NSView(), cancel, startButton])
        buttons.spacing = 8

        let stack = NSStackView(views: [heading, scroll, attachRow, chipStack, agentRow, xalRow, xalNote, warning, newRadio, currentRadio, isolationCaption, isolationWarning, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setCustomSpacing(16, after: chipStack)
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            root.widthAnchor.constraint(equalToConstant: 560),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            warning.widthAnchor.constraint(equalTo: stack.widthAnchor),
            isolationWarning.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    private func label(_ s: String, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: size, weight: weight)
        return l
    }

    private func refreshChips() {
        chipStack.arrangedSubviews.forEach { chipStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        for (i, a) in attachments.enumerated() {
            let name = label("\(icon(a.kind))  \(a.label)", size: 12, weight: .regular)
            name.lineBreakMode = .byTruncatingMiddle
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let x = NSButton(title: "✕", target: self, action: #selector(removeAttachment(_:)))
            x.isBordered = false
            x.tag = i
            x.toolTip = "Remove"
            let row = NSStackView(views: [name, x])
            row.spacing = 6
            chipStack.addArrangedSubview(row)
        }
        chipStack.isHidden = attachments.isEmpty
        updateStart()
    }

    private func icon(_ k: Attachment.Kind) -> String {
        switch k { case .file: return "📄"; case .selection: return "✂︎"; case .symbol: return "ƒ"; case .commit: return "⎇" }
    }

    private func refreshAgent() {
        let showXal = selectedProfile?.runner == .xalHeadless
        xalConfigRow?.isHidden = !showXal
        xalConfigNote?.isHidden = !showXal
        guard let p = selectedProfile else { warning.stringValue = ""; updateStart(); return }
        if isInstalled(p) {
            warning.textColor = .secondaryLabelColor
            warning.stringValue = p.command == "npx" && !p.installHint.isEmpty ? "Fetched on first run if needed: \(p.installHint)" : ""
        } else {
            warning.textColor = UI.Status.danger
            warning.stringValue = "“\(p.command)” was not found on your PATH." + (p.installHint.isEmpty ? "" : " Install: \(p.installHint)")
        }
        updateStart()
    }

    private func updateStart() {
        let ok = selectedProfile.map(isInstalled) ?? false
        let hasPrompt = !promptView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        startButton.isEnabled = ok && hasPrompt
        startButton.needsDisplay = true
    }

    // MARK: Actions

    @objc private func agentChanged() { refreshAgent() }


    static let newWorktreeCaption = "The agent works on its own branch in a new Git worktree; your checkout stays untouched."
    static let currentWorktreeCaption = "The agent works on your current branch in this worktree folder, not in any other checkout of the repository."
    static let currentWorktreeWarning = "The agent will edit your working copy directly, and while the session is open your own edits to those files will also appear in its Review Changes list."

    @objc private func isolationChanged(_ sender: NSButton) {
        newRadio.state = sender === newRadio ? .on : .off
        currentRadio.state = sender === currentRadio ? .on : .off
        isolationWarning.isHidden = currentRadio.state != .on
        isolationCaption.stringValue = currentRadio.state == .on ? Self.currentWorktreeCaption : Self.newWorktreeCaption
    }
    var isolationCaptionText: String { isolationCaption.stringValue }

    @objc private func removeAttachment(_ sender: NSButton) {
        guard attachments.indices.contains(sender.tag) else { return }
        attachments.remove(at: sender.tag)
        refreshChips()
    }

    @objc private func addFile() {
        let open = NSOpenPanel()
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowsMultipleSelection = true
        if let r = projectRoot { open.directoryURL = URL(fileURLWithPath: r) }
        open.beginSheetModal(for: panel) { [weak self] resp in
            guard let self, resp == .OK else { return }
            let root = self.projectRoot.map(canonicalPath)
            for u in open.urls {
                let p = canonicalPath(u.path)
                if let root, !(p == root || p.hasPrefix(root + "/")) { continue }   // inside the project only
                self.add(.file(path: p, root: root))
            }
        }
    }

    @objc private func addSelection() {
        if let a = selectionProvider?() { add(a) }
    }

    @objc private func addSymbol() {
        symbolPicker? { [weak self] a in self?.add(a) }
    }

    @objc private func addCommit(_ sender: NSButton) {
        guard let root = projectRoot else { return }
        Task { @MainActor [weak self] in
            let commits = (try? await GitOperations(root: root).log(limit: 50)) ?? []
            guard let self else { return }
            let menu = NSMenu()
            if commits.isEmpty { menu.addItem(withTitle: "No commits", action: nil, keyEquivalent: "") }
            for c in commits {
                let item = NSMenuItem(title: "\(c.shortSha)  \(c.subject)", action: #selector(self.commitChosen(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = [c.sha, c.subject]
                menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
        }
    }

    @objc private func commitChosen(_ item: NSMenuItem) {
        guard let parts = item.representedObject as? [String], parts.count == 2, let root = projectRoot else { return }
        Task { @MainActor [weak self] in
            let text = (try? await Shell.output("git", ["show", "--stat", parts[0]], cwd: root)) ?? parts[1]
            self?.add(.commit(sha: parts[0], subject: parts[1], showStat: text))
        }
    }

    func add(_ a: Attachment) {
        guard !attachments.contains(a) else { return }
        attachments.append(a)
        refreshChips()
    }

    @objc private func cancelTapped() { close() }

    @objc private func startTapped() {
        guard startButton.isEnabled, let r = request else { return }
        let handler = onStart
        close()
        handler?(r)
    }

    /// The sheet's content view, for snapshot tests.
    var snapshotView: NSView { panel.contentView! }

    public func present(in window: NSWindow) {
        selectionButton.isEnabled = selectionProvider?() != nil
        Self.presented.append(self)
        window.beginSheet(panel) { [weak self] _ in
            guard let self else { return }
            Self.presented.removeAll { $0 === self }
        }
        panel.makeFirstResponder(promptView)
        updateStart()
    }

    private func close() {
        panel.sheetParent?.endSheet(panel)
    }

    // MARK: Test hooks

    var promptText: String { get { promptView.string } set { promptView.string = newValue; updateStart() } }
    func selectProfile(_ id: String) {
        if let i = profiles.firstIndex(where: { $0.id == id }) { agentPopup.selectItem(at: i); refreshAgent() }
    }
    func chooseCurrentWorktree(_ current: Bool) { isolationChanged(current ? currentRadio : newRadio) }
    var isolationWarningVisible: Bool { !isolationWarning.isHidden }
    var isolationWarningText: String { isolationWarning.stringValue }
    var isStartEnabled: Bool { startButton.isEnabled }
    var warningText: String { warning.stringValue }
    var attachmentLabels: [String] { attachments.map(\.label) }
    func clickStart() { startButton.performClick(nil) }
}

extension NewSessionSheet: NSTextViewDelegate {
    public func textDidChange(_ notification: Notification) { updateStart() }
}
