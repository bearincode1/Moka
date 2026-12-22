import Foundation
import MokaCore

public enum ReviewProvider: String, Sendable {
    case github, gitlab

    public var cliName: String { self == .github ? "gh" : "glab" }
    public var displayName: String { self == .github ? "GitHub" : "GitLab" }
    public var requestNoun: String { self == .github ? "Pull Requests" : "Merge Requests" }

    /// Host part of a git remote URL (scp-like, ssh://, https://).
    public static func host(ofRemote url: String) -> String? {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if u.isEmpty { return nil }
        if let r = u.range(of: "://") {
            var rest = String(u[r.upperBound...])
            if let slash = rest.firstIndex(of: "/") { rest = String(rest[..<slash]) }
            if let at = rest.lastIndex(of: "@") { rest = String(rest[rest.index(after: at)...]) }
            if let colon = rest.firstIndex(of: ":") { rest = String(rest[..<colon]) }
            return rest.isEmpty ? nil : rest.lowercased()
        }
        // git@host:group/repo.git
        var rest = u
        if let at = rest.lastIndex(of: "@") { rest = String(rest[rest.index(after: at)...]) }
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let h = String(rest[..<colon])
        return h.isEmpty ? nil : h.lowercased()
    }

    /// Provider guessed purely from the remote URL; nil when the host is not recognisable.
    public static func detect(remoteURL: String) -> ReviewProvider? {
        guard let h = host(ofRemote: remoteURL) else { return nil }
        if h == "github.com" || h.contains("github") { return .github }
        if h.contains("gitlab") { return .gitlab }
        return nil
    }
}

public enum ReviewListFilter: String, Sendable, CaseIterable {
    case open, mine, reviewRequested, closed
    public var title: String {
        switch self {
        case .open: return "Open"
        case .mine: return "Mine"
        case .reviewRequested: return "Review requested"
        case .closed: return "Closed"
        }
    }
}

public enum MergeMethod: String, Sendable, CaseIterable {
    case merge, squash, rebase
}

public struct PullRequestSummary: Sendable, Hashable {
    public var number: Int
    public var title: String
    public var author: String
    public var sourceBranch: String
    public var targetBranch: String
    /// "open", "closed" or "merged".
    public var state: String
    public var isDraft: Bool
    public var url: String
    public var updatedAt: Date?
    /// "approved", "changes_requested", "review_required" or nil.
    public var reviewDecision: String?
    /// "success", "failure", "pending" or nil.
    public var checksStatus: String?
    public init(number: Int, title: String, author: String, sourceBranch: String, targetBranch: String,
                state: String, isDraft: Bool, url: String, updatedAt: Date? = nil,
                reviewDecision: String? = nil, checksStatus: String? = nil) {
        self.number = number; self.title = title; self.author = author
        self.sourceBranch = sourceBranch; self.targetBranch = targetBranch
        self.state = state; self.isDraft = isDraft; self.url = url; self.updatedAt = updatedAt
        self.reviewDecision = reviewDecision; self.checksStatus = checksStatus
    }
}

public struct ReviewComment: Sendable, Hashable {
    public var id: String
    public var author: String
    public var body: String
    public var path: String?
    /// One-based line in the PR head, when known.
    public var line: Int?
    public var createdAt: Date?
    public var isResolved: Bool?
    /// The thread a reply to this comment goes in (GitHub: the thread's first review comment), when known.
    public var threadID: String?
    /// The review this comment was submitted with, when it belongs to one.
    public var reviewID: String?
    public init(id: String, author: String, body: String, path: String? = nil, line: Int? = nil,
                createdAt: Date? = nil, isResolved: Bool? = nil, threadID: String? = nil, reviewID: String? = nil) {
        self.id = id; self.author = author; self.body = body; self.path = path; self.line = line
        self.createdAt = createdAt; self.isResolved = isResolved; self.threadID = threadID; self.reviewID = reviewID
    }
}

public struct ChangedPRFile: Sendable, Hashable {
    public var path: String
    /// "A", "M", "D" or "R".
    public var status: String
    public var additions: Int
    public var deletions: Int
    public init(path: String, status: String, additions: Int, deletions: Int) {
        self.path = path; self.status = status; self.additions = additions; self.deletions = deletions
    }
}

/// What Moka watches on an open PR/MR: its state, review, checks and conflicts.
public struct PullRequestStatus: Codable, Hashable, Sendable {
    public enum State: String, Codable, Sendable { case open, merged, closed }
    public var state: State
    public var title: String
    public var isDraft: Bool
    /// "approved", "changes_requested", "review_required" or nil.
    public var reviewDecision: String?
    /// "success", "failure", "pending" or nil.
    public var checksStatus: String?
    public var hasConflicts: Bool
    public var headSHA: String
    /// Unresolved review threads; nil when the forge could not be asked.
    public var unresolvedThreads: Int?

    public init(state: State, title: String, isDraft: Bool, reviewDecision: String?, checksStatus: String?,
                hasConflicts: Bool, headSHA: String, unresolvedThreads: Int?) {
        self.state = state; self.title = title; self.isDraft = isDraft; self.reviewDecision = reviewDecision
        self.checksStatus = checksStatus; self.hasConflicts = hasConflicts; self.headSHA = headSHA
        self.unresolvedThreads = unresolvedThreads
    }
}

/// One reviewer's review of a request. GitLab reports a reviewer's current state with no time: its id is
/// `<username>:<state>`, so a changed state is a new review.
public struct PullRequestReview: Sendable, Equatable {
    public enum State: String, Sendable { case approved, changesRequested, commented, dismissed }
    public var id: String
    public var author: String
    public var state: State
    public var submittedAt: Date?
    public var body: String
    public init(id: String, author: String, state: State, submittedAt: Date? = nil, body: String = "") {
        self.id = id; self.author = author; self.state = state; self.submittedAt = submittedAt; self.body = body
    }
}

public enum PullRequestRef {
    /// The PR/MR number in a GitHub `…/pull/<n>` or GitLab `…/merge_requests/<n>` URL (with or without `/-/`); nil otherwise.
    public static func number(fromURL url: String) -> Int? {
        let parts = url.split(separator: "/").map(String.init)
        for (i, p) in parts.enumerated() where (p == "pull" || p == "merge_requests") && i + 1 < parts.count {
            if let n = Int(parts[i + 1]), n > 0 { return n }
        }
        return nil
    }
}

public typealias PullRequestDetails = (summary: PullRequestSummary, body: String, comments: [ReviewComment], files: [ChangedPRFile])

public enum ReviewError: Error, LocalizedError, Equatable {
    case cliMissing(ReviewProvider)
    case notAuthenticated(ReviewProvider)
    case failed(String)
    case parse(String)
    public var errorDescription: String? {
        switch self {
        case .cliMissing(let p):
            return "The \(p.displayName) CLI (\(p.cliName)) was not found.\nInstall it with: brew install \(p.cliName)\nthen sign in with: \(p.cliName) auth login"
        case .notAuthenticated(let p):
            return "The \(p.displayName) CLI (\(p.cliName)) is not signed in.\nRun in a terminal: \(p.cliName) auth login"
        case .failed(let s): return s
        case .parse(let s): return "Could not parse CLI output: \(s)"
        }
    }
}

/// Abstraction over process execution so backends can be tested with canned output.
public protocol CLIRunner: Sendable {
    func run(_ executable: String, _ args: [String], cwd: String) async throws -> ShellResult
}

public struct ShellCLIRunner: CLIRunner {
    public init() {}
    public func run(_ executable: String, _ args: [String], cwd: String) async throws -> ShellResult {
        setenv("GH_PROMPT_DISABLED", "1", 1)
        setenv("NO_PROMPT", "1", 1)
        setenv("GLAB_NO_PROMPT", "1", 1)
        setenv("GIT_TERMINAL_PROMPT", "0", 1)
        return try await Shell.run(executable, args, cwd: cwd)
    }
}

/// One CI check of a request, for the reviewer's brief.
public struct ReviewCheck: Sendable, Equatable {
    public var name: String
    /// The forge's state, normalised where it has one (GitHub's bucket: pass, fail, pending, skipping, cancel).
    public var state: String
    /// The end of a failed job's log.
    public var logTail: String?
    public init(name: String, state: String, logTail: String? = nil) {
        self.name = name; self.state = state; self.logTail = logTail
    }

    /// How many lines of a failed job's log the brief keeps, and how many failed jobs' logs are fetched.
    public static let tailLines = 80
    public static let maxLogs = 3

    static func tail(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let trimmed = lines.last == "" ? lines.dropLast() : lines[...]
        return trimmed.suffix(tailLines).joined(separator: "\n")
    }
}

public protocol ReviewBackend: Sendable {
    var provider: ReviewProvider { get }
    func list(state: ReviewListFilter) async throws -> [PullRequestSummary]
    /// A single request by number, whatever its state.
    func summary(number: Int) async throws -> PullRequestSummary
    func details(number: Int) async throws -> PullRequestDetails
    func diff(number: Int) async throws -> String
    /// The forge's base and head revisions for a request; `base` is nil when the forge does not report one.
    func revisions(number: Int) async throws -> (base: String?, head: String)
    func comment(number: Int, body: String) async throws
    func lineComment(number: Int, path: String, line: Int, body: String) async throws
    /// A comment on a line the request removes; `line` counts in the base version.
    func removedLineComment(number: Int, path: String, line: Int, body: String) async throws
    func approve(number: Int) async throws
    func merge(number: Int, method: MergeMethod) async throws
    func checkout(number: Int) async throws
    /// Creates a PR/MR from `source` into `target` and returns its URL.
    func createRequest(title: String, body: String, source: String, target: String) async throws -> String
    /// The request's CI checks, with the log tails of failed ones; empty when the forge reports none.
    func checks(number: Int) async throws -> [ReviewCheck]
    /// State, review decision, checks, conflicts, head and unresolved threads of one request.
    func status(number: Int) async throws -> PullRequestStatus
    /// Closes the request without merging it.
    func close(number: Int) async throws
    /// Creates a draft PR/MR from `source` into `target` and returns its URL.
    func createDraftRequest(title: String, body: String, source: String, target: String) async throws -> String
    /// Replaces the request's title and description.
    func editRequest(number: Int, title: String, body: String) async throws
    /// Takes the request out of draft.
    func markReady(number: Int) async throws
    /// Every review submitted on the request, oldest first.
    func reviews(number: Int) async throws -> [PullRequestReview]
    /// Replies to `comment`: in its thread where the forge has one, else as a request comment quoting it.
    func postReply(number: Int, to comment: ReviewComment, body: String) async throws
}

public extension ReviewBackend {
    func checks(number: Int) async throws -> [ReviewCheck] { [] }
    func removedLineComment(number: Int, path: String, line: Int, body: String) async throws {
        throw ReviewError.failed("\(provider.displayName) does not support comments on removed lines here.")
    }
    func createDraftRequest(title: String, body: String, source: String, target: String) async throws -> String {
        throw ReviewError.failed("\(provider.displayName) does not support draft requests here.")
    }
    func editRequest(number: Int, title: String, body: String) async throws {
        throw ReviewError.failed("\(provider.displayName) does not support editing a request here.")
    }
    func markReady(number: Int) async throws {
        throw ReviewError.failed("\(provider.displayName) does not support marking a request ready here.")
    }
    func reviews(number: Int) async throws -> [PullRequestReview] {
        throw ReviewError.failed("\(provider.displayName) does not report reviews here.")
    }
    func postReply(number: Int, to comment: ReviewComment, body: String) async throws {
        try await self.comment(number: number, body: ReviewReply.quoted(comment, body))
    }
}

/// A reply posted as a plain request comment: it quotes the first line of what it answers.
public enum ReviewReply {
    public static func quoted(_ c: ReviewComment, _ body: String) -> String {
        var first = c.body.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        if first.count > 120 { first = String(first.prefix(120)) + "…" }
        return "> @\(c.author): \(first)\n\n\(body)"
    }
}

// MARK: - Shared helpers

enum ReviewDates {
    nonisolated(unsafe) private static let frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    nonisolated(unsafe) private static let plain = ISO8601DateFormatter()
    static func parse(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        return frac.date(from: s) ?? plain.date(from: s)
    }
}

/// Runs a CLI and converts failures into friendly `ReviewError`s.
struct CLIExec {
    let provider: ReviewProvider
    let worktree: String
    let runner: CLIRunner
    /// Self-hosted GitLab host, exported to `glab` as GITLAB_HOST.
    var host: String? = nil

    func run(_ args: [String]) async throws -> String {
        let r: ShellResult
        do {
            if let host, !host.isEmpty {
                r = try await runner.run("env", ["GITLAB_HOST=\(host)", provider.cliName] + args, cwd: worktree)
            } else {
                r = try await runner.run(provider.cliName, args, cwd: worktree)
            }
        }
        catch let e as ShellError {
            if case .launchFailed = e { throw ReviewError.cliMissing(provider) }
            throw ReviewError.failed(e.localizedDescription)
        }
        guard r.succeeded else {
            let err = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = err.lowercased()
            if low.contains("auth login") || low.contains("not logged in") || low.contains("401")
                || low.contains("authentication required") || low.contains("no token found") {
                // A 401 on one action (e.g. approving your own MR) does not mean the CLI is signed out.
                if await isSignedIn() { throw ReviewError.failed(err) }
                throw ReviewError.notAuthenticated(provider)
            }
            if Self.looksUnresolvable(err) {
                let hint = await accountHint()
                throw ReviewError.failed(err + "\n" + hint)
            }
            throw ReviewError.failed(err.isEmpty ? "\(provider.cliName) exited with code \(r.exitCode)" : err)
        }
        return r.stdout
    }

    /// Runs the CLI without treating a non-zero exit as failure (`gh pr checks` exits 1 when a check failed, 8 when one
    /// is pending); nil when it can't be launched.
    func runAllowingFailure(_ args: [String]) async -> ShellResult? {
        if let host, !host.isEmpty {
            return try? await runner.run("env", ["GITLAB_HOST=\(host)", provider.cliName] + args, cwd: worktree)
        }
        return try? await runner.run(provider.cliName, args, cwd: worktree)
    }

    private func isSignedIn() async -> Bool {
        var args = ["auth", "status"]
        if let host, !host.isEmpty { args += ["--hostname", host] }
        guard let r = try? await runner.run(provider.cliName, args, cwd: worktree) else { return false }
        return r.succeeded
    }

    /// The CLI could not find the repository: usually the signed-in account cannot see it, or the remote points at a
    /// host the CLI does not know.
    static func looksUnresolvable(_ message: String) -> Bool {
        let low = message.lowercased()
        return low.contains("could not resolve to a repository") || low.contains("not found") || low.contains("404")
    }

    /// Who the CLI is acting as, so the message says what to change.
    private func accountHint() async -> String {
        switch provider {
        case .github:
            let login = (try? await runner.run("gh", ["api", "user", "-q", ".login"], cwd: worktree))?.stdout
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return login.isEmpty
                ? "Check `gh auth status`."
                : "`gh` is signed in as \(login). If this repository belongs to another account, switch with: gh auth switch -u <account>"
        case .gitlab:
            return "Check `glab auth status`."
        }
    }
}

func jsonObject(_ s: String) throws -> Any {
    guard let d = s.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) else {
        throw ReviewError.parse(String(s.prefix(200)))
    }
    return o
}

func asString(_ v: Any?) -> String? {
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return n.stringValue }
    return nil
}
