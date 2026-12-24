import AppKit
import MokaCore
import MokaGit
import MokaSyntax

/// What a Git tab asks to compare: the file (absolute path), the title to show (path in the repository) and both
/// versions. A version that could not be read is nil, which is not the same as an empty or a missing file.
public struct GitDiffRequest: Equatable, Sendable {
    public let path: String
    public let title: String
    public let leftTitle: String
    public private(set) var left: String?
    public let rightTitle: String
    public private(set) var right: String?
    /// Reads both versions again, for a diff that can change while it is on show (the working copy, the index). Nil
    /// when it compares two commits.
    public typealias Reload = @Sendable () async -> (left: String?, right: String?)
    let reload: Reload?
    /// Starts at the last change: the reader came backwards from the next file.
    var atLastChange = false
    /// Goes to the next or the previous file of the list this one was chosen in; false when there is none.
    var step: (@MainActor @Sendable (_ forward: Bool) -> Bool)?

    /// Set for a file whose changes can go into the commit one by one.
    struct Partial: Sendable {
        /// What the index has of the file.
        var staged: @Sendable () async -> String?
        var apply: @MainActor @Sendable (PartialChanges) async -> Void
    }
    var partial: Partial?
    /// What the index had when the versions were read.
    var staged: String?

    public init(path: String, title: String, leftTitle: String, left: String?, rightTitle: String, right: String?, reload: Reload? = nil) {
        self.path = path; self.title = title
        self.leftTitle = leftTitle; self.left = left
        self.rightTitle = rightTitle; self.right = right
        self.reload = reload
    }

    public static func == (a: Self, b: Self) -> Bool {
        (a.path, a.title, a.leftTitle, a.rightTitle) == (b.path, b.title, b.leftTitle, b.rightTitle) && a.left == b.left && a.right == b.right
    }

    func with(left: String?, right: String?) -> Self {
        var copy = self
        copy.left = left; copy.right = right
        return copy
    }
}

/// A Git diff shown in place of the editor (the Commit tab's selected file, a Log file): the shared diff viewer plus
/// Close. Escape closes it.
@MainActor public final class GitDiffPreview: NSView {
    public var onClose: (() -> Void)?
    /// Opens the file (absolute path) in the editor at a line, one-based.
    public var onOpenFile: ((String, Int) -> Void)?
    public private(set) var request: GitDiffRequest?
    private let diff: FileDiffView
    var diffForTesting: FileDiffView { diff }

    public init(settings: AppSettings) {
        let close = FolioIconButton(symbol: "xmark", tip: "Close Diff (Esc)", target: nil, action: nil)
        diff = FileDiffView(title: "", leftTitle: "", left: "", rightTitle: "", right: "", language: .plain,
                            settings: settings, trailingItems: [close])
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        close.target = self; close.action = #selector(closeClicked)
        diff.onOpenInEditor = { [weak self] line in if let path = self?.request?.path { self?.onOpenFile?(path, line) } }
        GitKit.fill(diff, in: self)
    }
    public required init?(coder: NSCoder) { fatalError() }

    public func show(_ r: GitDiffRequest) { show(r, keepingPosition: false) }

    /// Clicks on the boxes are written one after the other. `writes` counts them: what was read before one is old.
    private var writing: Task<Void, Never>?
    private var writes = 0, pendingWrites = 0

    private func include(_ changes: PartialChanges, _ partial: GitDiffRequest.Partial) {
        writes += 1; pendingWrites += 1
        let before = writing
        writing = Task { [weak self] in
            await before?.value
            await partial.apply(changes)
            guard let self else { return }
            self.pendingWrites -= 1
            if self.pendingWrites == 0 { await self.refresh() }
        }
    }
    /// Returns once every click is in the index.
    func settleForTesting() async { await writing?.value }

    private func show(_ r: GitDiffRequest, keepingPosition: Bool) {
        request = r
        diff.onNavigatePastEnd = r.step.map { step in { forward in if !step(forward) { NSSound.beep() } } }
        guard let left = r.left, let right = r.right else {
            return diff.showMessage(UncomparedFile.unreadable.message, title: r.title, canOpen: r.right != nil)
        }
        diff.show(title: r.title, leftTitle: r.leftTitle, left: left, rightTitle: r.rightTitle, right: right,
                  language: Language.detect(path: r.path), atLastChange: r.atLastChange, keepingPosition: keepingPosition)
        diff.staged = r.partial == nil ? nil : r.staged ?? left
        diff.onInclude = r.partial.map { partial in { [weak self] in self?.include($0, partial) } }
    }

    /// Reads the compared versions again and shows them when they changed, at the same place.
    public func refresh() async {
        guard let shown = request, let reload = shown.reload else { return }
        let writes = self.writes
        let now = await reload(), staged = await shown.partial?.staged()
        guard request == shown else { return }
        if now.left != shown.left || now.right != shown.right {
            var next = shown.with(left: now.left, right: now.right)
            next.staged = staged
            show(next, keepingPosition: true)
        } else if shown.partial != nil, writes == self.writes, pendingWrites == 0, let old = staged ?? now.left {
            request?.staged = staged
            diff.staged = old
        }
    }

    @objc private func closeClicked() { onClose?() }
    public override func cancelOperation(_ sender: Any?) { onClose?() }
}
