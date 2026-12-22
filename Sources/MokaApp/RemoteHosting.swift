import AppKit
import MokaCore

/// GitHub / GitLab (incl. self-hosted GitLab) links: open file at line, copy link, create PR/MR.
struct RemoteRepo: Equatable {
    enum Host: Equatable { case github, gitlab, bitbucket, other }
    var webBase: String   // https://github.com/org/repo
    var host: Host

    /// Parses git remote URLs: git@host:org/repo.git, ssh://git@host[:port]/org/repo.git, https://host/org/repo(.git)
    static func parse(_ remote: String) -> RemoteRepo? {
        var r = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !r.isEmpty else { return nil }
        if r.hasSuffix(".git") { r.removeLast(4) }
        var hostAndPath: String
        if r.hasPrefix("git@") || (r.contains("@") && r.contains(":") && !r.contains("://")) {
            // scp-like: user@host:org/repo
            let afterAt = r.split(separator: "@", maxSplits: 1).last.map(String.init) ?? r
            hostAndPath = afterAt.replacingOccurrences(of: ":", with: "/", options: [], range: afterAt.range(of: ":"))
        } else if let schemeRange = r.range(of: "://") {
            hostAndPath = String(r[schemeRange.upperBound...])
            if let at = hostAndPath.firstIndex(of: "@"), hostAndPath[..<at].contains(":") || hostAndPath.hasPrefix("git") || true,
               hostAndPath.distance(from: hostAndPath.startIndex, to: at) < (hostAndPath.firstIndex(of: "/").map { hostAndPath.distance(from: hostAndPath.startIndex, to: $0) } ?? Int.max) {
                hostAndPath = String(hostAndPath[hostAndPath.index(after: at)...])
            }
            // drop ssh port
            if let slash = hostAndPath.firstIndex(of: "/") {
                var hostPart = String(hostAndPath[..<slash])
                if let colon = hostPart.firstIndex(of: ":") { hostPart = String(hostPart[..<colon]) }
                hostAndPath = hostPart + hostAndPath[slash...]
            }
        } else {
            return nil
        }
        let hostName = hostAndPath.split(separator: "/").first.map(String.init)?.lowercased() ?? ""
        let host: Host = hostName.contains("github") ? .github : hostName.contains("gitlab") ? .gitlab : hostName.contains("bitbucket") ? .bitbucket : .other
        return RemoteRepo(webBase: "https://" + hostAndPath, host: host)
    }

    func fileURL(branch: String, relativePath: String, line: Int?) -> String {
        let path = relativePath.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        let l = line.map { "#L\($0 + 1)" } ?? ""
        switch host {
        case .gitlab, .other: return "\(webBase)/-/blob/\(branch)/\(path)\(l)"
        case .bitbucket: return "\(webBase)/src/\(branch)/\(path)\(line.map { "#lines-\($0 + 1)" } ?? "")"
        case .github: return "\(webBase)/blob/\(branch)/\(path)\(l)"
        }
    }

    func newPullRequestURL(branch: String) -> String {
        let b = branch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? branch
        switch host {
        case .github: return "\(webBase)/compare/\(b)?expand=1"
        case .bitbucket: return "\(webBase)/pull-requests/new?source=\(b)"
        case .gitlab, .other: return "\(webBase)/-/merge_requests/new?merge_request%5Bsource_branch%5D=\(b)"
        }
    }

    var displayName: String {
        switch host { case .github: return "GitHub"; case .gitlab: return "GitLab"; case .bitbucket: return "Bitbucket"; case .other: return "Remote" }
    }
}

extension ProjectWindowController {
    private func remoteInfo() async -> (RemoteRepo, String)? {
        let root = current.path
        guard let url = try? await Shell.output("git", ["remote", "get-url", "origin"], cwd: root),
              let remote = RemoteRepo.parse(url) else {
            statusBar.progress.stringValue = "No 'origin' remote"
            return nil
        }
        let branch = (try? await Shell.output("git", ["rev-parse", "--abbrev-ref", "HEAD"], cwd: root))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "main"
        return (remote, branch)
    }

    @objc func openOnRemote(_ sender: Any?) {
        let doc = current.activeDocument
        Task {
            guard let (remote, branch) = await remoteInfo() else { return }
            let link = doc.map { remote.fileURL(branch: branch, relativePath: relativePath($0.path), line: $0.editor.cursorPosition.line) } ?? remote.webBase
            if let u = URL(string: link) { NSWorkspace.shared.open(u) }
        }
    }

    @objc func copyRemoteLink(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        Task {
            guard let (remote, branch) = await remoteInfo() else { return }
            let link = remote.fileURL(branch: branch, relativePath: relativePath(doc.path), line: doc.editor.cursorPosition.line)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link, forType: .string)
            statusBar.progress.stringValue = "Copied \(remote.displayName) link"
        }
    }

    @objc func createPullRequest(_ sender: Any?) {
        Task {
            guard let (remote, branch) = await remoteInfo() else { return }
            // Make sure the branch exists on the remote first.
            let upstream = try? await Shell.output("git", ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], cwd: current.path)
            if upstream == nil || upstream!.isEmpty {
                let a = NSAlert()
                a.messageText = "Push “\(branch)” to origin first?"
                a.informativeText = "The branch has no upstream yet. Moka will run `git push -u origin \(branch)` in the terminal, then open the \(remote.host == .github ? "pull request" : "merge request") page."
                a.addButton(withTitle: "Push and Open"); a.addButton(withTitle: "Just Open"); a.addButton(withTitle: "Cancel")
                let r = a.runInStyle()
                if r == .alertThirdButtonReturn { return }
                if r == .alertFirstButtonReturn {
                    runInTerminal("git push -u origin \(shellQuote(branch))", label: "Push")
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                }
            }
            if let u = URL(string: remote.newPullRequestURL(branch: branch)) { NSWorkspace.shared.open(u) }
        }
    }
}

import MokaGit

extension ProjectWindowController {
    @objc func showReviewTool(_ sender: Any?) { toggleBottomTool(.review) }

    /// "Check Out in Worktree" from the PR/MR window: fetch the branch and open it as a worktree in this window.
    func checkoutReviewBranch(_ branch: String, remoteRef: String) {
        guard let repo = repository else { NSSound.beep(); return }
        // Already checked out somewhere? Just switch to it.
        if let wt = worktrees.first(where: { $0.branch == branch }) { switchToWorktree(path: wt.path); return }
        statusBar.progress.stringValue = "Fetching \(branch)…"
        statusBar.setBusy(true)
        Task {
            _ = try? await Shell.run("git", ["fetch", "origin", "\(branch):refs/remotes/origin/\(branch)"], cwd: current.path)
            statusBar.setBusy(false)
            statusBar.progress.stringValue = ""
            let local = (try? await repo.localBranches()) ?? []
            let mode: WorktreeCreateRequest.Mode = local.contains(branch) ? .existingBranch(branch) : .remoteBranch(remoteRef)
            createWorktree(WorktreeCreateRequest(mode: mode), copyFiles: projectSettings.worktreeCopyFiles,
                           setupCommand: projectSettings.worktreeSetupCommand, saveDefaults: false)
        }
    }
}
