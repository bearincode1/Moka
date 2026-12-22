import Foundation

public struct GitLabBackend: ReviewBackend {
    public let worktree: String
    public let runner: CLIRunner
    /// Self-hosted GitLab host (e.g. gitlab.example.com); nil lets `glab` infer it from the remote.
    public let host: String?
    public var provider: ReviewProvider { .gitlab }
    public init(worktree: String, runner: CLIRunner = ShellCLIRunner(), host: String? = nil) {
        self.worktree = worktree; self.runner = runner
        let h = host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.host = h.isEmpty ? nil : h
    }
    private var cli: CLIExec { CLIExec(provider: .gitlab, worktree: worktree, runner: runner, host: host) }

    // MARK: Argument construction
    static func listArguments(_ filter: ReviewListFilter, username: String?) -> [[String]] {
        let base = ["mr", "list", "-F", "json", "--per-page", "50"]
        switch filter {
        case .open: return [base]
        case .mine: return [base + ["--author", username ?? "@me"]]
        case .reviewRequested: return [base + ["--reviewer", username ?? "@me"]]
        case .closed: return [base + ["--closed"], base + ["--merged"]]
        }
    }
    static let userArguments = ["api", "user"]
    static func viewArguments(_ n: Int) -> [String] { ["mr", "view", String(n), "-F", "json"] }
    static func pipelinesArguments(_ n: Int) -> [String] { ["api", "projects/:id/merge_requests/\(n)/pipelines"] }
    static func jobsArguments(pipeline: Int) -> [String] { ["api", "projects/:id/pipelines/\(pipeline)/jobs?per_page=100"] }
    static func traceArguments(job: Int) -> [String] { ["api", "projects/:id/jobs/\(job)/trace"] }
    static func notesArguments(_ n: Int) -> [String] { ["api", "projects/:id/merge_requests/\(n)/notes?per_page=100&sort=asc"] }
    static func diffArguments(_ n: Int) -> [String] { ["mr", "diff", String(n), "--raw"] }
    static func discussionsArguments(_ n: Int) -> [String] { ["api", "projects/:id/merge_requests/\(n)/discussions?per_page=100"] }
    static func discussionReplyArguments(_ n: Int, discussion: String, body: String) -> [String] {
        ["api", "-X", "POST", "projects/:id/merge_requests/\(n)/discussions/\(discussion)/notes", "-f", "body=\(body)"]
    }
    /// The discussion holding note `noteID`.
    static func discussionID(containing noteID: String, in json: String) -> String? {
        guard let arr = (try? jsonObject(json)) as? [[String: Any]] else { return nil }
        for d in arr {
            let notes = (d["notes"] as? [[String: Any]]) ?? []
            if notes.contains(where: { asString($0["id"]) == noteID }) { return asString(d["id"]) }
        }
        return nil
    }
    static func commentArguments(_ n: Int, body: String) -> [String] { ["mr", "note", String(n), "-m", body] }
    static func createArguments(title: String, body: String, source: String, target: String) -> [String] {
        ["mr", "create", "--title", title, "--description", body, "--source-branch", source, "--target-branch", target, "--yes"]
    }
    static func createdURL(_ out: String) -> String? {
        let l = out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { $0.contains("http") }
        return l.flatMap { line in line.split(separator: " ").map(String.init).last { $0.hasPrefix("http") } }
    }
    static func approveArguments(_ n: Int) -> [String] { ["mr", "approve", String(n)] }
    static func mergeArguments(_ n: Int, method: MergeMethod) -> [String] {
        var a = ["mr", "merge", String(n), "--yes"]
        switch method {
        case .merge: break
        case .squash: a.append("--squash")
        case .rebase: a.append("--rebase")
        }
        return a
    }
    static func checkoutArguments(_ n: Int) -> [String] { ["mr", "checkout", String(n)] }
    static func lineCommentArguments(_ n: Int, base: String, start: String, head: String,
                                     path: String, line: Int, removed: Bool = false, body: String) -> [String] {
        ["api", "-X", "POST", "projects/:id/merge_requests/\(n)/discussions",
         "-f", "body=\(body)", "-f", "position[position_type]=text",
         "-f", "position[base_sha]=\(base)", "-f", "position[start_sha]=\(start)", "-f", "position[head_sha]=\(head)",
         "-f", "position[old_path]=\(path)", "-f", "position[new_path]=\(path)", "-F", "position[\(removed ? "old_line" : "new_line")]=\(line)"]
    }

    // MARK: Parsing
    static func parseSummary(_ o: [String: Any]) -> PullRequestSummary? {
        guard let number = (o["iid"] as? NSNumber)?.intValue else { return nil }
        let a = o["author"] as? [String: Any]
        let author = (a?["username"] as? String) ?? (a?["name"] as? String) ?? ""
        var state = ((o["state"] as? String) ?? "opened").lowercased()
        if state == "opened" { state = "open" }
        let pipeline = (o["head_pipeline"] as? [String: Any]) ?? (o["pipeline"] as? [String: Any])
        let draft = (o["draft"] as? Bool) ?? (o["work_in_progress"] as? Bool) ?? false
        var decision: String? = nil
        if (o["approved"] as? Bool) == true { decision = "approved" }
        else if let by = o["approved_by"] as? [Any], !by.isEmpty { decision = "approved" }
        return PullRequestSummary(
            number: number, title: (o["title"] as? String) ?? "", author: author,
            sourceBranch: (o["source_branch"] as? String) ?? "", targetBranch: (o["target_branch"] as? String) ?? "",
            state: state, isDraft: draft, url: (o["web_url"] as? String) ?? "",
            updatedAt: ReviewDates.parse(o["updated_at"] as? String),
            reviewDecision: decision, checksStatus: pipelineStatus(pipeline?["status"] as? String))
    }

    static func pipelineStatus(_ s: String?) -> String? {
        guard let s else { return nil }
        switch s {
        case "success": return "success"
        case "failed", "canceled", "cancelled": return "failure"
        case "skipped", "manual": return nil
        default: return "pending"   // running, pending, created, waiting_for_resource, preparing...
        }
    }

    static func parseList(_ json: String) throws -> [PullRequestSummary] {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "null" { return [] }
        guard let arr = try jsonObject(trimmed) as? [[String: Any]] else { throw ReviewError.parse("expected array") }
        return arr.compactMap(parseSummary)
    }

    static func parseNotes(_ json: String) -> [ReviewComment] {
        guard let arr = (try? jsonObject(json)) as? [[String: Any]] else { return [] }
        return arr.compactMap { n in
            if (n["system"] as? Bool) == true { return nil }
            let pos = n["position"] as? [String: Any]
            return ReviewComment(
                id: asString(n["id"]) ?? UUID().uuidString,
                author: ((n["author"] as? [String: Any])?["username"] as? String) ?? "",
                body: (n["body"] as? String) ?? "",
                path: (pos?["new_path"] as? String) ?? (pos?["old_path"] as? String),
                line: (pos?["new_line"] as? NSNumber)?.intValue ?? (pos?["old_line"] as? NSNumber)?.intValue,
                createdAt: ReviewDates.parse(n["created_at"] as? String),
                isResolved: n["resolvable"] as? Bool == true ? (n["resolved"] as? Bool) : nil)
        }
    }

    static func parseDetails(viewJSON: String, notesJSON: String, diff: String) throws -> PullRequestDetails {
        guard let o = try jsonObject(viewJSON) as? [String: Any], let s = parseSummary(o) else {
            throw ReviewError.parse("mr view")
        }
        return (s, (o["description"] as? String) ?? "", parseNotes(notesJSON), UnifiedDiff.files(diff))
    }

    // MARK: ReviewBackend
    public func list(state: ReviewListFilter) async throws -> [PullRequestSummary] {
        var username: String? = nil
        if state == .mine || state == .reviewRequested {
            let u = try await cli.run(Self.userArguments)
            guard let o = (try? jsonObject(u)) as? [String: Any], let name = o["username"] as? String, !name.isEmpty else {
                throw ReviewError.failed("Could not determine your GitLab username. Check `glab auth status`\(host.map { " --hostname \($0)" } ?? "").")
            }
            username = name
        }
        var all: [PullRequestSummary] = []
        for args in Self.listArguments(state, username: username) { all += try Self.parseList(try await cli.run(args)) }
        return state == .closed ? all.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) } : all
    }

    public func summary(number: Int) async throws -> PullRequestSummary {
        let out = try await cli.run(Self.viewArguments(number))
        guard let o = try jsonObject(out) as? [String: Any], let s = Self.parseSummary(o) else { throw ReviewError.parse("mr view") }
        return s
    }

    public func details(number: Int) async throws -> PullRequestDetails {
        let view = try await cli.run(Self.viewArguments(number))
        let notes = (try? await cli.run(Self.notesArguments(number))) ?? "[]"
        let diff = (try? await cli.run(Self.diffArguments(number))) ?? ""
        return try Self.parseDetails(viewJSON: view, notesJSON: notes, diff: diff)
    }

    public func diff(number: Int) async throws -> String { try await cli.run(Self.diffArguments(number)) }

    public func postReply(number: Int, to comment: ReviewComment, body: String) async throws {
        let json = (try? await cli.run(Self.discussionsArguments(number))) ?? "[]"
        if let d = Self.discussionID(containing: comment.id, in: json) {
            _ = try await cli.run(Self.discussionReplyArguments(number, discussion: d, body: body))
        } else {
            try await self.comment(number: number, body: ReviewReply.quoted(comment, body))
        }
    }
    /// The jobs of the request's latest pipeline, with the trace tails of failed ones.
    public func checks(number: Int) async throws -> [ReviewCheck] {
        guard let pipelines = (try? jsonObject(try await cli.run(Self.pipelinesArguments(number)))) as? [[String: Any]],
              let latest = pipelines.first.flatMap({ ($0["id"] as? NSNumber)?.intValue }),
              let jobs = (try? jsonObject(try await cli.run(Self.jobsArguments(pipeline: latest)))) as? [[String: Any]] else {
            return []
        }
        var checks: [ReviewCheck] = []
        var logs = 0
        for job in jobs {
            var check = ReviewCheck(name: job["name"] as? String ?? "job", state: (job["status"] as? String ?? "").lowercased())
            if check.state == "failed", logs < ReviewCheck.maxLogs, let id = (job["id"] as? NSNumber)?.intValue,
               let trace = try? await cli.run(Self.traceArguments(job: id)), !trace.isEmpty {
                check.logTail = ReviewCheck.tail(trace)
                logs += 1
            }
            checks.append(check)
        }
        return checks
    }

    public func revisions(number: Int) async throws -> (base: String?, head: String) {
        let view = try await cli.run(Self.viewArguments(number))
        guard let o = try jsonObject(view) as? [String: Any], let refs = o["diff_refs"] as? [String: Any],
              let head = refs["head_sha"] as? String else {
            throw ReviewError.failed("Merge request has no diff refs; cannot resolve its revision.")
        }
        return (refs["base_sha"] as? String, head)
    }
    public func comment(number: Int, body: String) async throws { _ = try await cli.run(Self.commentArguments(number, body: body)) }
    public func approve(number: Int) async throws { _ = try await cli.run(Self.approveArguments(number)) }
    public func merge(number: Int, method: MergeMethod) async throws { _ = try await cli.run(Self.mergeArguments(number, method: method)) }
    public func checkout(number: Int) async throws { _ = try await cli.run(Self.checkoutArguments(number)) }

    public func lineComment(number: Int, path: String, line: Int, body: String) async throws {
        try await lineComment(number: number, path: path, line: line, removed: false, body: body)
    }
    public func removedLineComment(number: Int, path: String, line: Int, body: String) async throws {
        try await lineComment(number: number, path: path, line: line, removed: true, body: body)
    }
    private func lineComment(number: Int, path: String, line: Int, removed: Bool, body: String) async throws {
        let view = try await cli.run(Self.viewArguments(number))
        guard let o = try jsonObject(view) as? [String: Any], let refs = o["diff_refs"] as? [String: Any],
              let base = refs["base_sha"] as? String, let head = refs["head_sha"] as? String else {
            throw ReviewError.failed("Merge request has no diff refs; cannot place a line comment.")
        }
        let start = (refs["start_sha"] as? String) ?? base
        _ = try await cli.run(Self.lineCommentArguments(number, base: base, start: start, head: head,
                                                        path: path, line: line, removed: removed, body: body))
    }

    public func createRequest(title: String, body: String, source: String, target: String) async throws -> String {
        let out = try await cli.run(Self.createArguments(title: title, body: body, source: source, target: target))
        guard let url = Self.createdURL(out) else { throw ReviewError.parse(String(out.prefix(200))) }
        return url
    }

    // MARK: Status

    /// `notesJSON` nil: the notes could not be read, so the unresolved count is unknown.
    static func parseStatus(_ viewJSON: String, notesJSON: String?) throws -> PullRequestStatus {
        guard let o = try jsonObject(viewJSON) as? [String: Any], let s = parseSummary(o) else { throw ReviewError.parse("mr view") }
        let state: PullRequestStatus.State = s.state == "merged" ? .merged : s.state == "closed" ? .closed : .open   // "locked": being merged, still open
        let unresolved = notesJSON.map { parseNotes($0).filter { $0.isResolved == false }.count }
        return PullRequestStatus(state: state, title: s.title, isDraft: s.isDraft, reviewDecision: s.reviewDecision,
                                 checksStatus: s.checksStatus, hasConflicts: (o["has_conflicts"] as? Bool) ?? false,
                                 headSHA: (o["sha"] as? String) ?? "", unresolvedThreads: unresolved)
    }

    public func status(number: Int) async throws -> PullRequestStatus {
        let view = try await cli.run(Self.viewArguments(number))
        let notes = try? await cli.run(Self.notesArguments(number))
        return try Self.parseStatus(view, notesJSON: notes)
    }

    public func close(number: Int) async throws { _ = try await cli.run(["mr", "close", String(number)]) }

    // MARK: Draft and reviews

    public func createDraftRequest(title: String, body: String, source: String, target: String) async throws -> String {
        var args = Self.createArguments(title: title, body: body, source: source, target: target)
        args.insert("--draft", at: args.count - 1)   // before --yes
        let out = try await cli.run(args)
        guard let url = Self.createdURL(out) else { throw ReviewError.parse(String(out.prefix(200))) }
        return url
    }

    public func editRequest(number: Int, title: String, body: String) async throws {
        _ = try await cli.run(["mr", "update", String(number), "--title", title, "--description", body])
    }

    public func markReady(number: Int) async throws { _ = try await cli.run(["mr", "update", String(number), "--ready"]) }

    /// The reviewers' current states; `unreviewed` is no review. GitLab gives no time, so the id is `<user>:<state>`.
    static func parseReviewers(_ json: String) throws -> [PullRequestReview] {
        guard let rows = try jsonObject(json) as? [[String: Any]] else { throw ReviewError.parse("reviewers") }
        return rows.compactMap { r in
            let user = ((r["user"] as? [String: Any])?["username"] as? String) ?? ""
            let raw = (r["state"] as? String) ?? ""
            let state: PullRequestReview.State
            switch raw {
            case "approved": state = .approved
            case "requested_changes": state = .changesRequested
            case "reviewed": state = .commented
            default: return nil
            }
            return PullRequestReview(id: "\(user):\(raw)", author: user, state: state)
        }
    }

    public func reviews(number: Int) async throws -> [PullRequestReview] {
        try Self.parseReviewers(try await cli.run(["api", "projects/:id/merge_requests/\(number)/reviewers"]))
    }
}

public enum ReviewBackendFactory {
    /// True when both hosts are the same name or siblings under one parent domain (a.example.org, b.example.org).
    static func sameInstance(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let pa = a.split(separator: ".").dropFirst(), pb = b.split(separator: ".").dropFirst()
        return pa.count >= 2 && pa == pb
    }

    /// Detects the hosting provider from `origin` and returns the matching backend (nil when unknown).
    public static func detect(worktree: String) async -> ReviewBackend? {
        await detect(worktree: worktree, runner: ShellCLIRunner())
    }

    public static func detect(worktree: String, gitlabHost: String) async -> ReviewBackend? {
        await detect(worktree: worktree, runner: ShellCLIRunner(), gitlabHost: gitlabHost)
    }

    /// `gitlabHost` is the user-configured self-hosted GitLab host; it wins over detection and is passed to `glab`.
    public static func detect(worktree: String, runner: CLIRunner, gitlabHost: String = "") async -> ReviewBackend? {
        let configured = gitlabHost.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard let r = try? await runner.run("git", ["remote", "get-url", "origin"], cwd: worktree), r.succeeded else { return nil }
        let url = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        var provider = ReviewProvider.detect(remoteURL: url)
        if !configured.isEmpty, provider == .gitlab || (provider == nil && ReviewProvider.host(ofRemote: url) == configured) {
            return GitLabBackend(worktree: worktree, runner: runner, host: configured)
        }
        // Many instances serve git over ssh from a sibling name (git-ssh.example.org for git.example.org).
        if !configured.isEmpty, provider == nil, let remoteHost = ReviewProvider.host(ofRemote: url),
           Self.sameInstance(remoteHost, configured) {
            return GitLabBackend(worktree: worktree, runner: runner, host: configured)
        }
        // The remote may use an ssh config alias (git@work-gitlab:group/repo.git): resolve it to the real hostname.
        if !configured.isEmpty, provider == nil, let alias = ReviewProvider.host(ofRemote: url),
           let g = try? await runner.run("ssh", ["-G", alias], cwd: worktree), g.succeeded,
           g.stdout.split(separator: "\n").contains(where: {
               $0.lowercased().split(separator: " ").map(String.init) == ["hostname", configured]
           }) {
            return GitLabBackend(worktree: worktree, runner: runner, host: configured)
        }
        if provider == nil, let host = ReviewProvider.host(ofRemote: url) {
            // Self-hosted: ask the CLIs which one is configured for this host.
            if let g = try? await runner.run("glab", ["auth", "status", "--hostname", host], cwd: worktree), g.succeeded {
                provider = .gitlab
            } else if let g = try? await runner.run("gh", ["auth", "status", "--hostname", host], cwd: worktree), g.succeeded {
                provider = .github
            }
        }
        let host = ReviewProvider.host(ofRemote: url)
        switch provider {
        case .github: return GitHubBackend(worktree: worktree, runner: runner)
        case .gitlab: return GitLabBackend(worktree: worktree, runner: runner, host: host)
        case nil: return nil
        }
    }
}
