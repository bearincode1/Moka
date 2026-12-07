import AppKit
import MokaCore
import MokaSyntax

/// What a Git tab asks to compare: the file (absolute path), the title to show (path in the repository) and both versions.
public struct GitDiffRequest: Equatable, Sendable {
    public let path: String
    public let title: String
    public let leftTitle: String, left: String
    public let rightTitle: String, right: String

    public init(path: String, title: String, leftTitle: String, left: String, rightTitle: String, right: String) {
        self.path = path; self.title = title
        self.leftTitle = leftTitle; self.left = left
        self.rightTitle = rightTitle; self.right = right
    }
}

/// A Git diff shown in place of the editor (the Commit tab's selected file, a Log file): the shared diff viewer plus
/// Open in Editor and Close. Escape closes it.
@MainActor public final class GitDiffPreview: NSView {
    public var onClose: (() -> Void)?
    public var onOpenFile: ((String) -> Void)?
    public private(set) var request: GitDiffRequest?
    private let diff: FileDiffView
    var diffForTesting: FileDiffView { diff }

    public init(settings: AppSettings) {
        let open = ToolbarIconButton(symbol: "arrow.up.forward.square", tip: "Open in the Editor", target: nil, action: nil)
        let close = ToolbarIconButton(symbol: "xmark", tip: "Close Diff (Esc)", target: nil, action: nil)
        diff = FileDiffView(title: "", leftTitle: "", left: "", rightTitle: "", right: "", language: .plain,
                            settings: settings, trailingItems: [open, close])
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        open.target = self; open.action = #selector(openInEditor)
        close.target = self; close.action = #selector(closeClicked)
        GitKit.fill(diff, in: self)
    }
    public required init?(coder: NSCoder) { fatalError() }

    public func show(_ r: GitDiffRequest) {
        request = r
        diff.show(title: r.title, leftTitle: r.leftTitle, left: r.left, rightTitle: r.rightTitle, right: r.right,
                  language: Language.detect(path: r.path))
    }

    @objc func openInEditor() { if let p = request?.path { onOpenFile?(p) } }
    @objc private func closeClicked() { onClose?() }
    public override func cancelOperation(_ sender: Any?) { onClose?() }
}
