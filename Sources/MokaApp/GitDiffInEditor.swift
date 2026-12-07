import AppKit
import MokaCore
import MokaGitUI

/// The Git tool's diffs (the Commit tab's selected file, a Log file) shown in the editor area, over the active editor,
/// instead of a separate window. The tab strip stays usable: choosing a tab, opening a file, switching worktree, the
/// Close button or Escape bring the editor back.
extension ProjectWindowController {
    func showGitDiff(_ request: GitDiffRequest) {
        displayConversation(false)   // the diff shows in the editor area
        let preview = gitDiffPreview ?? makeGitDiffPreview()
        preview.show(request)
        gitDiffPreview = preview
        syncReviewCompare()
    }

    func closeGitDiff() {
        guard gitDiffPreview != nil else { return }
        gitDiffPreview = nil
        syncReviewCompare()
    }

    private func makeGitDiffPreview() -> GitDiffPreview {
        let preview = GitDiffPreview(settings: settings)
        preview.onClose = { [weak self] in self?.closeGitDiff() }
        preview.onOpenFile = { [weak self] path in self?.openFile(path) }
        return preview
    }
}
