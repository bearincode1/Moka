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
    /// Overridable for tests; defaults to a PATH lookup.
    public var isInstalled: (AgentProfile) -> Bool = { $0.isInstalled } { didSet { refreshAgent() } }

    private let profiles: [AgentProfile]
    private let attachments: [Attachment]
    private let nameField = NSTextField()
    private let initialPrompt: String
    private let branchTitle: String?
    private let taskOrigin: TaskOrigin?
    let panel: NSPanel
    private let agentPicker: AgentPickerView
    private let warning = NSTextField(wrappingLabelWithString: "")
    private let newRadio = FlatToggleButton(title: "New worktree — branch agent/<slug>", radio: true, target: nil, action: nil)
    private let currentRadio = FlatToggleButton(title: "Current worktree", radio: true, target: nil, action: nil)
    private let isolationWarning = NSTextField(wrappingLabelWithString: "")
    private let isolationCaption = NSTextField(labelWithString: "")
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
        agentPicker = AgentPickerView(profiles: profiles)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.title = "New Agent Session"
        if let i = profiles.firstIndex(where: { $0.id == defaultProfileID }) { agentPicker.select(i, notify: false) }
        nameField.stringValue = initialTitle ?? ""
        build()
        refreshAgent()
    }

    // MARK: Pure logic

    public var selectedProfile: AgentProfile? {
        guard let i = agentPicker.selectedIndex, profiles.indices.contains(i) else { return nil }
        return profiles[i]
    }

    /// The request the sheet would start right now.
    public var request: NewSessionRequest? {
        guard let p = selectedProfile else { return nil }
        return NewSessionRequest(prompt: initialPrompt, attachments: attachments,
                                 profileID: p.id, isolate: newRadio.state == .on, mode: nil,
                                 root: projectRoot,
                                 initialTitle: nameText.isEmpty ? nil : nameText, branchTitle: branchTitle, taskOrigin: taskOrigin)
    }

    // MARK: UI

    private func build() {
        let root = RoastSheetRoot()
        root.fill = { $0.panel }
        panel.contentView = root
        roastObserver = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
        root.roastObserver = roastObserver

        let heading = label("New Agent Session", size: 15, weight: .semibold)
        headingLabel = heading

        agentPicker.onSelect = { [weak self] _ in self?.refreshAgent() }
        nameField.placeholderString = "Session name (optional)"
        warning.font = UI.Font.ui(UI.Font.body)
        warning.maximumNumberOfLines = 3

        newRadio.target = self; newRadio.action = #selector(isolationChanged(_:))
        currentRadio.target = self; currentRadio.action = #selector(isolationChanged(_:))
        newRadio.state = .on
        isolationWarning.font = UI.Font.ui(UI.Font.body)
        isolationWarning.textColor = UI.Status.warning
        isolationWarning.stringValue = Self.currentWorktreeWarning
        isolationWarning.isHidden = true
        isolationCaption.font = UI.Font.ui(UI.Font.caption); isolationCaption.textColor = .secondaryLabelColor
        isolationCaption.stringValue = Self.newWorktreeCaption

        let cancel = FlatButton(title: "Cancel", style: .secondary, target: self, action: #selector(cancelTapped))
        cancelTwin = RoastButtonTwin(native: cancel, kind: .text(quiet: false), title: "Cancel", key: "\u{1b}", target: self, action: #selector(cancelTapped))
        startTwin = RoastButtonTwin(native: startButton, kind: .primary(shortcut: "⌘↩"), title: "Start", key: "\r", modifiers: [.command],
                                    target: self, action: #selector(startTapped))
        let buttons = NSStackView(views: [NSView()] + cancelTwin.views + startTwin.views)
        buttons.spacing = 8

        let stack = NSStackView(views: [heading, label("Agent", size: 13, weight: .regular), agentPicker, warning, nameField, newRadio, currentRadio, isolationCaption, isolationWarning, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            root.widthAnchor.constraint(equalToConstant: 560),
            agentPicker.widthAnchor.constraint(equalTo: stack.widthAnchor),
            nameField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            warning.widthAnchor.constraint(equalTo: stack.widthAnchor),
            isolationWarning.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        // The sheet sizes itself to its content: the picker wraps at the sheet's width and reports its height as it lays out.
        for _ in 0..<2 {
            root.layoutSubtreeIfNeeded()
            panel.setContentSize(root.fittingSize)
        }
        refreshRoast()
    }

    private func label(_ s: String, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = UI.Font.ui(size, weight)
        return l
    }

    private func refreshAgent() {
        agentPicker.setInstalled(isInstalled)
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
        startTwin.isEnabled = ok
        startButton.needsDisplay = true
    }

    // MARK: Actions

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
        agentPicker.select(i, notify: false)
        refreshAgent()
    }
    /// The agents offered, in the order they are shown.
    var agentNames: [String] { agentPicker.tileNames }
    var selectedAgentName: String? { selectedProfile?.name }
    var installedStates: [Bool] { agentPicker.installedStates }
    func chooseCurrentWorktree(_ current: Bool) { isolationChanged(current ? currentRadio : newRadio) }
    var isolationWarningVisible: Bool { !isolationWarning.isHidden }
    var isolationWarningText: String { isolationWarning.stringValue }
    var isStartEnabled: Bool { startTwin.isEnabled }
    var warningText: String { warning.stringValue }
    var attachmentLabels: [String] { attachments.map(\.label) }
    func clickStart() { startTwin.visible.performClick(nil) }
}
