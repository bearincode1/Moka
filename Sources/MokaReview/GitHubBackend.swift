import Foundation

public struct GitHubBackend: ReviewBackend {
    public let worktree: String
    public let runner: CLIRunner
    public var provider: ReviewProvider { .github }
    public init(worktree: String, runner: CLIRunner = ShellCLIRunner()) { self.worktree = worktree; self.runner = runner }
    private var cli: CLIExec { CLIExec(provider: .github, worktree: worktree, runner: runner) }

    static let listFields = "number,title,author,headRefName,baseRefName,state,isDraft,url,updatedAt,reviewDecision,statusCheckRollup"
    static let viewFields = listFields + ",body,comments,reviews,files"

    // MARK: Argument construction
    static func listArguments(_ filter: ReviewListFilter) -> [[String]] {
        let base = ["pr", "list", "--limit", "50", "--json", listFields]
        switch filter {
        case .open: return [base + ["--state", "open"]]
        case .mine: return [base + ["--state", "open", "--author", "@me"]]
        case .reviewRequested: return [base + ["--state", "open", "--search", "review-requested:@me"]]
        case .closed: return [base + ["--state", "closed"], base + ["--state", "merged"]]
        }
    }
    static func viewArguments(_ n: Int) -> [String] { ["pr", "view", String(n), "--json", viewFields] }
    static func checksArguments(_ n: Int) -> [String] { ["pr", "checks", String(n), "--json", "name,bucket,state,link"] }
    static func failedLogArguments(job: String) -> [String] { ["run", "view", "--job", job, "--log-failed"] }
    static func diffArguments(_ n: Int) -> [String] { ["pr", "diff", String(n), "--color", "never"] }
    static func commentArguments(_ n: Int, body: String) -> [String] { ["pr", "comment", String(n), "--body", body] }
    static func approveArguments(_ n: Int) -> [String] { ["pr", "review", String(n), "--approve"] }
    static func mergeArguments(_ n: Int, method: MergeMethod) -> [String] { ["pr", "merge", String(n), "--\(method.rawValue)"] }
    static func createArguments(title: String, body: String, source: String, target: String) -> [String] {
        ["pr", "create", "--title", title, "--body", body, "--head", source, "--base", target]
    }
    static func createdURL(_ out: String) -> String? {
        out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
    }
    static func checkoutArguments(_ n: Int) -> [String] { ["pr", "checkout", String(n)] }
    static func reviewCommentsArguments(_ n: Int) -> [String] { ["api", "repos/{owner}/{repo}/pulls/\(n)/comments", "--paginate"] }
    /// The logins of bots among the conversation's commenters and reviewers: `gh pr view` gives bots' logins without
    /// the "[bot]" the REST API (and the inline comments) carry.
    static func botsArguments(_ n: Int) -> [[String]] {
        ["issues/\(n)/comments", "pulls/\(n)/reviews"].map {
            ["api", "repos/{owner}/{repo}/\($0)", "--paginate", "--jq", ".[] | select(.user.type == \"Bot\") | .user.login"]
        }
    }
    static func headShaArguments(_ n: Int) -> [String] { ["pr", "view", String(n), "--json", "headRefOid", "-q", ".headRefOid"] }
    static func lineCommentArguments(_ n: Int, sha: String, path: String, line: Int, removed: Bool = false, body: String) -> [String] {
        ["api", "-X", "POST", "repos/{owner}/{repo}/pulls/\(n)/comments",
         "-f", "body=\(body)", "-f", "commit_id=\(sha)", "-f", "path=\(path)", "-F", "line=\(line)", "-f", "side=\(removed ? "LEFT" : "RIGHT")"]
    }

    // MARK: Parsing
    static func parseSummary(_ o: [String: Any]) -> PullRequestSummary? {
        guard let number = (o["number"] as? NSNumber)?.intValue else { return nil }
        let author = ((o["author"] as? [String: Any])?["login"] as? String) ?? ""
        return PullRequestSummary(
            number: number, title: (o["title"] as? String) ?? "", author: author,
            sourceBranch: (o["headRefName"] as? String) ?? "", targetBranch: (o["baseRefName"] as? String) ?? "",
            state: ((o["state"] as? String) ?? "OPEN").lowercased(), isDraft: (o["isDraft"] as? Bool) ?? false,
            url: (o["url"] as? String) ?? "", updatedAt: ReviewDates.parse(o["updatedAt"] as? String),
            reviewDecision: decision(o["reviewDecision"] as? String), checksStatus: checks(o["statusCheckRollup"] as? [[String: Any]]))
    }

    static func decision(_ raw: String?) -> String? {
        switch raw ?? "" {
        case "APPROVED": return "approved"
        case "CHANGES_REQUESTED": return "changes_requested"
        case "REVIEW_REQUIRED": return "review_required"
        default: return nil
        }
    }

    static func checks(_ rollup: [[String: Any]]?) -> String? {
        guard let rollup, !rollup.isEmpty else { return nil }
        var pending = false
        for c in rollup {
            let status = (c["status"] as? String)?.uppercased()
            let conclusion = (c["conclusion"] as? String)?.uppercased() ?? ""
            let state = (c["state"] as? String)?.uppercased()
            if let state { // StatusContext
                if ["FAILURE", "ERROR"].contains(state) { return "failure" }
                if ["PENDING", "EXPECTED"].contains(state) { pending = true }
            } else {
                if ["FAILURE", "TIMED_OUT", "CANCELLED", "STARTUP_FAILURE", "ACTION_REQUIRED"].contains(conclusion) { return "failure" }
                if let status, status != "COMPLETED" { pending = true }
            }
        }
        return pending ? "pending" : "success"
    }

    static func parseList(_ json: String) throws -> [PullRequestSummary] {
        guard let arr = try jsonObject(json) as? [[String: Any]] else { throw ReviewError.parse("expected array") }
        return arr.compactMap(parseSummary)
    }

    static func parseDetails(_ json: String) throws -> PullRequestDetails {
        guard let o = try jsonObject(json) as? [String: Any], let summary = parseSummary(o) else {
            throw ReviewError.parse("pr view")
        }
        var comments: [ReviewComment] = []
        for c in (o["comments"] as? [[String: Any]]) ?? [] {
            comments.append(ReviewComment(
                id: asString(c["id"]) ?? UUID().uuidString,
                author: ((c["author"] as? [String: Any])?["login"] as? String) ?? "",
                body: (c["body"] as? String) ?? "", createdAt: ReviewDates.parse(c["createdAt"] as? String)))
        }
        for r in (o["reviews"] as? [[String: Any]]) ?? [] {
            let body = (r["body"] as? String) ?? ""
            let state = (r["state"] as? String) ?? ""
            if body.isEmpty && state == "COMMENTED" { continue }
            let label: String
            switch state {
            case "APPROVED": label = "[Approved] "
            case "CHANGES_REQUESTED": label = "[Changes requested] "
            default: label = ""
            }
            comments.append(ReviewComment(
                id: asString(r["id"]) ?? UUID().uuidString,
                author: ((r["author"] as? [String: Any])?["login"] as? String) ?? "",
                body: label + body, createdAt: ReviewDates.parse((r["submittedAt"] as? String) ?? (r["createdAt"] as? String)),
                reviewID: asString(r["id"])))
        }
        var files: [ChangedPRFile] = []
        for f in (o["files"] as? [[String: Any]]) ?? [] {
            let status: String
            switch (f["changeType"] as? String)?.uppercased() {
            case "ADDED": status = "A"
            case "DELETED": status = "D"
            case "RENAMED": status = "R"
            default: status = "M"
            }
            files.append(ChangedPRFile(path: (f["path"] as? String) ?? "", status: status,
                                       additions: (f["additions"] as? NSNumber)?.intValue ?? 0,
                                       deletions: (f["deletions"] as? NSNumber)?.intValue ?? 0))
        }
        return (summary, (o["body"] as? String) ?? "", comments, files)
    }

    static func parseReviewComments(_ json: String) -> [ReviewComment] {
        guard let arr = (try? jsonObject(json)) as? [[String: Any]] else { return [] }
        return arr.map { c in
            ReviewComment(
                id: asString(c["id"]) ?? UUID().uuidString,
                author: ((c["user"] as? [String: Any])?["login"] as? String) ?? "",
                body: (c["body"] as? String) ?? "", path: c["path"] as? String,
                line: (c["line"] as? NSNumber)?.intValue ?? (c["original_line"] as? NSNumber)?.intValue,
                createdAt: ReviewDates.parse(c["created_at"] as? String),
                threadID: asString(c["in_reply_to_id"]) ?? asString(c["id"]),
                reviewID: asString(c["pull_request_review_id"]))
        }
    }

    // MARK: ReviewBackend
    public func list(state: ReviewListFilter) async throws -> [PullRequestSummary] {
        var all: [PullRequestSummary] = []
        for args in Self.listArguments(state) { all += try Self.parseList(try await cli.run(args)) }
        return state == .closed ? all.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) } : all
    }

    public func summary(number: Int) async throws -> PullRequestSummary {
        let out = try await cli.run(["pr", "view", String(number), "--json", Self.listFields])
        guard let o = try jsonObject(out) as? [String: Any], let s = Self.parseSummary(o) else { throw ReviewError.parse("pr view") }
        return s
    }

    public func details(number: Int) async throws -> PullRequestDetails {
        var d = try Self.parseDetails(try await cli.run(Self.viewArguments(number)))
        var bots = Set<String>()
        for args in Self.botsArguments(number) {
            guard let out = try? await cli.run(args) else { continue }
            for login in out.split(separator: "\n") {
                bots.insert(login.hasSuffix("[bot]") ? String(login.dropLast("[bot]".count)) : String(login))
            }
        }
        for i in d.comments.indices where bots.contains(d.comments[i].author) { d.comments[i].author += "[bot]" }
        if let extra = try? await cli.run(Self.reviewCommentsArguments(number)) {
            var inline = Self.parseReviewComments(extra)
            if let threads = try? await cli.run(Self.threadsArguments(number)), Self.parseUnresolvedThreads(threads) != nil {
                let resolved = Self.resolvedCommentIDs(threads)
                for i in inline.indices { inline[i].isResolved = resolved.contains(inline[i].id) }
            }
            d.comments += inline
        }
        return d
    }

    public func diff(number: Int) async throws -> String { try await cli.run(Self.diffArguments(number)) }

    public func checks(number: Int) async throws -> [ReviewCheck] {
        guard let r = await cli.runAllowingFailure(Self.checksArguments(number)),
              let rows = (try? jsonObject(r.stdout)) as? [[String: Any]] else {
            return []   // No checks on the branch, or no CLI: nothing to report.
        }
        var checks: [ReviewCheck] = []
        var logs = 0
        for row in rows {
            let name = row["name"] as? String ?? "check"
            let bucket = (row["bucket"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (row["state"] as? String ?? "")
            var check = ReviewCheck(name: name, state: bucket.lowercased())
            if check.state == "fail", logs < ReviewCheck.maxLogs, let job = Self.jobID(row["link"] as? String),
               let log = try? await cli.run(Self.failedLogArguments(job: job)), !log.isEmpty {
                check.logTail = ReviewCheck.tail(log)
                logs += 1
            }
            checks.append(check)
        }
        return checks
    }

    /// The Actions job id in a check's link (`…/actions/runs/<run>/job/<job>`).
    static func jobID(_ link: String?) -> String? {
        guard let link, let range = link.range(of: #"/actions/runs/\d+/job/(\d+)"#, options: .regularExpression) else { return nil }
        return link[range].split(separator: "/").last.map(String.init)
    }
    public func revisions(number: Int) async throws -> (base: String?, head: String) {
        let head = try await cli.run(Self.headShaArguments(number)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (nil, head)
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
        let sha = try await cli.run(Self.headShaArguments(number)).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await cli.run(Self.lineCommentArguments(number, sha: sha, path: path, line: line, removed: removed, body: body))
    }

    public func createRequest(title: String, body: String, source: String, target: String) async throws -> String {
        let out = try await cli.run(Self.createArguments(title: title, body: body, source: source, target: target))
        guard let url = Self.createdURL(out) else { throw ReviewError.parse(String(out.prefix(200))) }
        return url
    }

    // MARK: Status

    static let statusFields = "state,title,isDraft,reviewDecision,statusCheckRollup,mergeable,headRefOid"
    static let threadsQuery = "query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){reviewThreads(first:100){nodes{isResolved comments(first:100){nodes{databaseId}}}}}}}"
    static func threadsArguments(_ n: Int) -> [String] {
        ["api", "graphql", "-F", "owner={owner}", "-F", "name={repo}", "-F", "number=\(n)", "-f", "query=\(threadsQuery)"]
    }

    static func parseStatus(_ json: String, unresolved: Int?) throws -> PullRequestStatus {
        guard let o = try jsonObject(json) as? [String: Any] else { throw ReviewError.parse("pr view") }
        let state: PullRequestStatus.State
        switch ((o["state"] as? String) ?? "OPEN").uppercased() {
        case "MERGED": state = .merged
        case "CLOSED": state = .closed
        default: state = .open
        }
        return PullRequestStatus(state: state, title: (o["title"] as? String) ?? "", isDraft: (o["isDraft"] as? Bool) ?? false,
                                 reviewDecision: decision(o["reviewDecision"] as? String), checksStatus: checks(o["statusCheckRollup"] as? [[String: Any]]),
                                 hasConflicts: (o["mergeable"] as? String)?.uppercased() == "CONFLICTING",
                                 headSHA: (o["headRefOid"] as? String) ?? "", unresolvedThreads: unresolved)
    }

    static func parseUnresolvedThreads(_ json: String) -> Int? {
        guard let o = (try? jsonObject(json)) as? [String: Any],
              let pr = ((o["data"] as? [String: Any])?["repository"] as? [String: Any])?["pullRequest"] as? [String: Any],
              let nodes = (pr["reviewThreads"] as? [String: Any])?["nodes"] as? [[String: Any]] else { return nil }
        return nodes.filter { ($0["isResolved"] as? Bool) == false }.count
    }

    /// The review comments in resolved threads.
    static func resolvedCommentIDs(_ json: String) -> Set<String> {
        guard let o = (try? jsonObject(json)) as? [String: Any],
              let pr = ((o["data"] as? [String: Any])?["repository"] as? [String: Any])?["pullRequest"] as? [String: Any],
              let nodes = (pr["reviewThreads"] as? [String: Any])?["nodes"] as? [[String: Any]] else { return [] }
        var ids = Set<String>()
        for t in nodes where (t["isResolved"] as? Bool) == true {
            for c in ((t["comments"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? [] {
                if let id = asString(c["databaseId"]) { ids.insert(id) }
            }
        }
        return ids
    }

    static func replyArguments(_ n: Int, thread: String, body: String) -> [String] {
        ["api", "-X", "POST", "repos/{owner}/{repo}/pulls/\(n)/comments/\(thread)/replies", "-f", "body=\(body)"]
    }

    public func postReply(number: Int, to comment: ReviewComment, body: String) async throws {
        if comment.path != nil, let thread = comment.threadID {
            _ = try await cli.run(Self.replyArguments(number, thread: thread, body: body))
        } else {
            try await self.comment(number: number, body: ReviewReply.quoted(comment, body))
        }
    }

    public func status(number: Int) async throws -> PullRequestStatus {
        let view = try await cli.run(["pr", "view", String(number), "--json", Self.statusFields])
        let threads = (try? await cli.run(Self.threadsArguments(number))).flatMap(Self.parseUnresolvedThreads)
        return try Self.parseStatus(view, unresolved: threads)
    }

    public func close(number: Int) async throws { _ = try await cli.run(["pr", "close", String(number)]) }

    // MARK: Draft and reviews

    public func createDraftRequest(title: String, body: String, source: String, target: String) async throws -> String {
        let out = try await cli.run(Self.createArguments(title: title, body: body, source: source, target: target) + ["--draft"])
        guard let url = Self.createdURL(out) else { throw ReviewError.parse(String(out.prefix(200))) }
        return url
    }

    public func editRequest(number: Int, title: String, body: String) async throws {
        _ = try await cli.run(["pr", "edit", String(number), "--title", title, "--body", body])
    }

    public func markReady(number: Int) async throws { _ = try await cli.run(["pr", "ready", String(number)]) }

    static func parseReviews(_ json: String) throws -> [PullRequestReview] {
        guard let o = try jsonObject(json) as? [String: Any] else { throw ReviewError.parse("pr view reviews") }
        return ((o["reviews"] as? [[String: Any]]) ?? []).compactMap { r in
            let state: PullRequestReview.State
            switch (r["state"] as? String)?.uppercased() {
            case "APPROVED": state = .approved
            case "CHANGES_REQUESTED": state = .changesRequested
            case "DISMISSED": state = .dismissed
            case "COMMENTED": state = .commented
            default: return nil   // PENDING: not submitted yet
            }
            return PullRequestReview(id: asString(r["id"]) ?? UUID().uuidString,
                                     author: ((r["author"] as? [String: Any])?["login"] as? String) ?? "",
                                     state: state, submittedAt: ReviewDates.parse(r["submittedAt"] as? String),
                                     body: (r["body"] as? String) ?? "")
        }
    }

    public func reviews(number: Int) async throws -> [PullRequestReview] {
        try Self.parseReviews(try await cli.run(["pr", "view", String(number), "--json", "reviews"]))
    }
}
