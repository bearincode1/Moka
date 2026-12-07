import Foundation
import MokaCore
import MokaGit
import MokaReview
import MokaAgents

public struct ReviewProgress: Sendable, Equatable {
    public enum Stage: String, Sendable {
        case preparing, checkout, analyzing, validating, saving

        public var label: String {
            switch self {
            case .preparing: return "Preparing review"
            case .checkout: return "Preparing repository worktree"
            case .analyzing: return "Analyzing diff"
            case .validating: return "Validating findings"
            case .saving: return "Saving review"
            }
        }
    }

    public var stage: Stage
    public var completedBatches: Int
    public var totalBatches: Int
    public var message: String

    public init(stage: Stage, completedBatches: Int = 0, totalBatches: Int = 0, message: String = "") {
        self.stage = stage; self.completedBatches = completedBatches; self.totalBatches = totalBatches
        self.message = message
    }

    public var displayMessage: String {
        if !message.isEmpty { return message }
        if stage == .analyzing, totalBatches > 0 {
            return "Analyzed \(completedBatches) of \(totalBatches) diff batch(es)"
        }
        return stage.label
    }
}

public enum ReviewEngineError: Error, LocalizedError {
    case notARepository(String)
    case fetchFailed(String)
    case revisionMissing(String)
    case diffFailed(String)
    case worktreeFailed(String)
    case noReviewableFiles
    case unparsableReply(String)

    public var errorDescription: String? {
        switch self {
        case .notARepository(let path): return "\(path) is not inside a git repository."
        case .fetchFailed(let detail): return "Could not fetch the review revision: \(detail)"
        case .revisionMissing(let ref): return "The repository does not contain revision \(ref)."
        case .diffFailed(let detail): return "Could not build the diff: \(detail)"
        case .worktreeFailed(let detail): return "Could not create the review worktree: \(detail)"
        case .noReviewableFiles: return "This request has no reviewable text changes."
        case .unparsableReply(let text): return "The agent did not return a review object: \(text)"
        }
    }
}

/// One review run: resolve the exact revision, check it out read-only, ask the agent, validate what comes back,
/// score it and persist the result. Every exit path removes the worktree.
public struct ReviewEngine: Sendable {
    public let backend: (any ReviewBackend)?
    public let projectRoot: String
    public let projectID: String
    public let profile: AgentProfile
    /// The model the review should run with; nil keeps the agent's own default.
    public let model: String?
    public let runner: any ReviewAgentRunner
    public let store: ReviewStore
    public let guidelines: String
    public let batchBudget: Int
    public let readOnlyWorktree: Bool
    public let worktreeRoot: URL
    /// The Moka executable that serves the review tools; nil uses the running one (no tools when that isn't Moka).
    public let toolsExecutable: String?
    /// How picky the review is: stated in the prompt, and applied to the findings afterwards.
    public let level: ReviewLevel
    /// Where a PR review looks up its ticket; nil when no task manager is set up.
    public let tickets: (any ReviewTicketSource)?
    /// Whether the project's instruction files and steering go into the brief (`ProjectSettings.projectInstructions`).
    public let projectInstructions: Bool

    public init(backend: (any ReviewBackend)?, projectRoot: String, projectID: String, profile: AgentProfile,
                model: String? = nil, runner: (any ReviewAgentRunner)? = nil, store: ReviewStore, guidelines: String? = nil,
                batchBudget: Int = 80_000, readOnlyWorktree: Bool = true, worktreeRoot: URL? = nil,
                toolsExecutable: String? = nil, level: ReviewLevel = .balanced,
                tickets: (any ReviewTicketSource)? = nil, projectInstructions: Bool = true) {
        self.backend = backend
        self.projectRoot = projectRoot
        self.projectID = projectID
        self.profile = profile
        self.model = model
        self.runner = runner ?? (profile.runner == .xalHeadless
            ? XalReviewAgent(profile: profile, model: model)
            : ACPReviewAgent(profile: profile, model: model))
        self.store = store
        self.guidelines = guidelines ?? ReviewGuidelines.load()
        self.batchBudget = batchBudget
        self.readOnlyWorktree = readOnlyWorktree
        self.worktreeRoot = worktreeRoot ?? Self.defaultWorktreeRoot
        self.toolsExecutable = toolsExecutable
        self.level = level
        self.tickets = tickets
        self.projectInstructions = projectInstructions
    }

    public static var defaultWorktreeRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moka", isDirectory: true)
            .appendingPathComponent("review-worktrees", isDirectory: true)
    }

    public func run(number: Int, summary request: PullRequestSummary, brief: ReviewBrief? = nil,
                    onProgress: @escaping @Sendable (ReviewProgress) -> Void,
                    onUsage: @escaping @Sendable (TokenUsage) -> Void = { _ in }) async throws -> StoredReview {
        guard let backend else { throw ReviewEngineError.fetchFailed("No forge for this project.") }
        let startedAt = Date()
        let runID = UUID().uuidString
        let provider = backend.provider

        onProgress(ReviewProgress(stage: .preparing, message: "Resolving revisions"))
        let revisions = try await backend.revisions(number: number)
        try Task.checkCancellation()

        onProgress(ReviewProgress(stage: .checkout, message: "Fetching \(request.sourceBranch)"))
        let head = try await Self.resolveHead(provider: provider, number: number, sourceBranch: request.sourceBranch,
                                              forgeHead: revisions.head, root: projectRoot)
        let targetTip = try await Self.fetchRef(request.targetBranch, root: projectRoot)
        let base = try await Self.resolveBase(forgeBase: revisions.base, targetTip: targetTip, head: head,
                                              root: projectRoot)
        try Task.checkCancellation()

        guard let repo = await GitRepository.discover(path: projectRoot) else {
            throw ReviewEngineError.notARepository(projectRoot)
        }
        let worktree = worktreeRoot.appendingPathComponent(projectID, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true).path
        try? FileManager.default.createDirectory(atPath: (worktree as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        do {
            _ = try await repo.createWorktree(WorktreeCreateRequest(mode: .detached(head), path: worktree),
                                              settings: ProjectSettings())
        } catch {
            throw ReviewEngineError.worktreeFailed(error.localizedDescription)
        }
        if readOnlyWorktree { await Self.chmod(["-R", "a-w"], worktree) }

        do {
            try Task.checkCancellation()
            let raw = try await Self.git(["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--unified=3",
                                          base, head], cwd: projectRoot) { .diffFailed($0) }
            let reviewBrief: ReviewBrief
            if let brief { reviewBrief = brief } else {
                reviewBrief = await pullRequestBrief(backend: backend, number: number, request: request, base: base,
                                                     head: head, onProgress: onProgress)
            }
            let stored = try await review(rawDiff: raw, key: StoredReview.key(provider: provider.rawValue, number: number),
                                          provider: provider.rawValue, number: number, head: head, base: base,
                                          worktree: worktree, ciStatus: request.checksStatus, isolated: true,
                                          startedAt: startedAt, runID: runID,
                                          brief: reviewBrief, onProgress: onProgress, onUsage: onUsage)
            await Self.cleanup(repo: repo, worktree: worktree)
            return stored
        } catch {
            await Self.cleanup(repo: repo, worktree: worktree)
            throw error
        }
    }

    /// How long the forge may take to report a request's details or its checks.
    static let forgeTimeout: TimeInterval = 30

    /// The PR's description, discussion, CI and ticket, and the project's rules as of `base`. What can't be fetched
    /// is a limitation, never a failure.
    private func pullRequestBrief(backend: any ReviewBackend, number: Int, request: PullRequestSummary, base: String,
                                  head: String, onProgress: @escaping @Sendable (ReviewProgress) -> Void) async -> ReviewBrief {
        onProgress(ReviewProgress(stage: .preparing, message: "Gathering context"))
        var limitations: [String] = []
        var details: PullRequestDetails?
        do {
            details = try await withThrowingTimeout(Self.forgeTimeout) { try await backend.details(number: number) }
        } catch {
            limitations.append("The PR's description and discussion could not be fetched: \(error.localizedDescription)")
        }
        var checks: [ReviewCheck] = []
        do {
            checks = try await withThrowingTimeout(Self.forgeTimeout) { try await backend.checks(number: number) }
        } catch {
            limitations.append("CI results could not be fetched: \(error.localizedDescription)")
        }
        let changed = (try? await Self.git(["diff", "--name-only", "--no-renames", "-z", base, head], cwd: projectRoot) {
            .diffFailed($0)
        })?.split(separator: "\0").map(String.init) ?? []
        var brief = await ReviewBriefBuilder.forPullRequest(details: details, summary: request, checks: checks, base: base,
                                                            changedFiles: changed, root: projectRoot, tickets: tickets,
                                                            projectInstructions: projectInstructions)
        brief.limitations = limitations + brief.limitations
        return brief
    }

    /// Reviews a local checkout (committed, uncommitted and untracked changes) against `base`. The agent runs in
    /// `worktree` itself: no extra worktree is made and nothing in the checkout, index included, is modified.
    /// `excluding`: credential files Moka copied into the worktree (.env, auth.json …). They are not the agent's work
    /// and their contents never reach the review model or the stored review, committed or not.
    /// `onUsage`: the token counts the review agent reported so far, after every prompt — corrective ones and failed
    /// batches included — so a caller keeps them even when the review does not finish.
    public func runLocal(key: String, title: String, base: String, worktree: String,
                         excluding: CopiedFileSet = .none, brief: ReviewBrief? = nil,
                         onProgress: @escaping @Sendable (ReviewProgress) -> Void,
                         onUsage: @escaping @Sendable (TokenUsage) -> Void = { _ in }) async throws -> StoredReview {
        let startedAt = Date()
        onProgress(ReviewProgress(stage: .preparing, message: "Collecting changes"))
        let changed = try await Self.git(["diff", "--name-only", "--no-renames", "-z", base], cwd: worktree) { .diffFailed($0) }
        let hidden = changed.split(separator: "\0").map(String.init).filter(excluding.contains)
        let pathspec = hidden.isEmpty ? [] : ["--", "."] + hidden.map { ":(exclude,literal)\($0)" }
        var raw = try await Self.git(["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--unified=3", base] + pathspec,
                                     cwd: worktree) { .diffFailed($0) }
        // Untracked files are diffed against /dev/null (exit code 1 just means "differs"), so the index stays untouched.
        let untracked = try await Self.git(["ls-files", "--others", "--exclude-standard", "-z"], cwd: worktree) { .diffFailed($0) }
        for path in untracked.split(separator: "\0").map(String.init) where !excluding.contains(path) {
            try Task.checkCancellation()
            let result = try await Shell.run("git", ["diff", "--no-index", "--no-ext-diff", "--no-textconv",
                                                     "--unified=3", "--", "/dev/null", path], cwd: worktree)
            guard result.exitCode == 0 || result.exitCode == 1 else {
                throw ReviewEngineError.diffFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if !raw.isEmpty, !raw.hasSuffix("\n") { raw += "\n" }
            raw += result.stdout
        }
        return try await review(rawDiff: raw, key: key, provider: "flow", number: 0, head: "worktree", base: base,
                                worktree: worktree, ciStatus: nil, isolated: false, startedAt: startedAt, runID: UUID().uuidString,
                                brief: brief ?? ReviewBrief(goal: title), onProgress: onProgress, onUsage: onUsage)
    }

    // MARK: The run

    private func review(rawDiff raw: String, key: String, provider: String, number: Int, head: String, base: String,
                        worktree: String, ciStatus: String?, isolated: Bool, startedAt: Date, runID: String,
                        brief: ReviewBrief, onProgress: @escaping @Sendable (ReviewProgress) -> Void,
                        onUsage: @escaping @Sendable (TokenUsage) -> Void) async throws -> StoredReview {
        let diff = ReviewDiffParser.parse(raw)
        let plan = Self.plan(diff, budget: batchBudget)
        guard !plan.batches.isEmpty else { throw ReviewEngineError.noReviewableFiles }

        onProgress(ReviewProgress(stage: .analyzing, completedBatches: 0, totalBatches: plan.batches.count,
                                  message: "Analyzing diff"))
        // Moka's review tools log each call here (outside the worktree, which may be read-only).
        let toolLog = FileManager.default.temporaryDirectory.appendingPathComponent("moka-review-tools-\(runID).jsonl")
        defer { try? FileManager.default.removeItem(at: toolLog) }
        let tools = toolsExecutable.map { ReviewTools.spec(root: worktree, logURL: toolLog, executable: $0) }
            ?? ReviewTools.spec(root: worktree, logURL: toolLog)
        let attached = runner.attachesTools ? tools : nil
        var brief = brief
        if brief.guidelines.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { brief.guidelines = guidelines }
        let session = try await runner.open(cwd: worktree, tools: attached) { detail in
            onProgress(ReviewProgress(stage: .analyzing, message: detail))
        }
        defer { session.close() }
        let usedModel = await session.model
        var reported = TokenUsage()
        /// Reports the session's counts whenever they grew: after every prompt, corrective ones and failed batches
        /// included, so a run that fails or is interrupted still leaves what its agent reported.
        func report() async {
            guard let usage = await session.usage, usage != reported else { return }
            reported = usage
            onUsage(usage)
        }

        var candidates: [FindingCandidate] = []
        var summaries: [ReviewSummary] = []
        var risks: [Int] = []
        var rationales: [String] = []
        var failed: [String] = []
        var inputCharacters = 0

        for (index, batch) in plan.batches.enumerated() {
            try Task.checkCancellation()
            onProgress(ReviewProgress(stage: .analyzing, completedBatches: index, totalBatches: plan.batches.count,
                                      message: "Analyzing batch \(index + 1) of \(plan.batches.count)"))
            let prompt = ReviewContract.prompt(diffBatch: batch.text,
                                               manifest: "Changed files in this batch: " + batch.files.joined(separator: ", "),
                                               brief: index == 0 ? brief.render() : nil, level: level,
                                               base: base, head: head, tools: attached != nil)
            inputCharacters += prompt.count
            do {
                let reply = try await Self.reply(session: session, prompt: prompt)
                await report()
                candidates += reply.findings
                summaries.append(reply.summary)
                risks.append(reply.risk)
                if !reply.riskRationale.isEmpty { rationales.append(reply.riskRationale) }
            } catch is CancellationError {
                await report()
                throw CancellationError()
            } catch {
                await report()
                failed.append("Batch \(index + 1): \(error.localizedDescription)")
            }
        }

        onProgress(ReviewProgress(stage: .validating, completedBatches: plan.batches.count,
                                  totalBatches: plan.batches.count, message: "Validating findings"))
        func kept(_ candidates: [FindingCandidate]) -> [ReviewFinding] {
            candidates.map { ReviewAnchor.anchor($0, diff: diff, worktree: worktree) }.filter { level.admits($0) }
        }
        var findings = ReviewAnchor.dedupe(kept(candidates))

        // The change as a whole: the overall verdict, goal coverage, risks across files.
        var final: ReviewReply?
        var finalFailure: String?
        if failed.count < plan.batches.count {
            onProgress(ReviewProgress(stage: .validating, completedBatches: plan.batches.count,
                                      totalBatches: plan.batches.count, message: "Assessing the whole change"))
            let prompt = ReviewContract.finalPrompt(level: level, batchSummaries: summaries, findings: findings)
            inputCharacters += prompt.count
            do {
                final = try await Self.reply(session: session, prompt: prompt)
                await report()
            } catch is CancellationError {
                await report()
                throw CancellationError()
            } catch {
                await report()
                finalFailure = error.localizedDescription
            }
        }
        if let final {
            findings = ReviewAnchor.dedupe(findings + kept(final.findings))
            risks.append(final.risk)
        }

        var toolCalls = Self.toolCalls(log: toolLog)
        let ownReads = await session.observedReads
        if ownReads > 0 { toolCalls[ReviewRunMetadata.agentReadKey] = ownReads }
        let repositoryAccess = !toolCalls.isEmpty

        var limitations = final.map(\.summary.limitations) ?? summaries.flatMap(\.limitations)
        if !repositoryAccess {
            limitations.insert("The reviewer did not read the repository beyond the diff; findings rest on the changed lines alone.", at: 0)
        }
        limitations += brief.limitations
        if let finalFailure {
            limitations.append("The final pass over the whole change failed: \(finalFailure)")
        }
        if plan.batches.count > 1, final == nil {
            limitations.append("Cross-batch interactions were not assessed together.")
        }
        if !plan.skipped.isEmpty {
            limitations.append("\(plan.skipped.count) file(s) were skipped: \(plan.skipped.prefix(3).map(\.path).joined(separator: ", "))")
        }
        if !failed.isEmpty { limitations.append("\(failed.count) review batch(es) failed.") }
        if isolated, let status = try? await Shell.run("git", ["status", "--porcelain"], cwd: worktree), status.succeeded,
           !status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            limitations.append("The agent modified the review worktree; those changes were discarded.")
        }
        limitations.append("Static source analysis; no runtime tests or security scanners were executed.")

        let mergedVerdict = summaries.max(by: { $0.verdict.rank < $1.verdict.rank })?.verdict ?? .unknown
        let merged: ReviewSummary
        if let overall = final?.summary {
            merged = ReviewSummary(
                verdict: overall.verdict == .unknown ? mergedVerdict : overall.verdict,
                headline: overall.headline.isEmpty
                    ? summaries.first(where: { !$0.headline.isEmpty })?.headline ?? "" : overall.headline,
                changeOverview: overall.changeOverview.isEmpty
                    ? Self.union(summaries.flatMap(\.changeOverview)) : overall.changeOverview,
                risks: Self.union(overall.risks + summaries.flatMap(\.risks)),
                testGaps: Self.union(overall.testGaps + summaries.flatMap(\.testGaps)),
                limitations: Self.union(limitations))
        } else {
            merged = ReviewSummary(
                verdict: mergedVerdict,
                headline: summaries.first(where: { !$0.headline.isEmpty })?.headline ?? "",
                changeOverview: Self.union(summaries.flatMap(\.changeOverview)),
                risks: Self.union(summaries.flatMap(\.risks)),
                testGaps: Self.union(summaries.flatMap(\.testGaps)),
                limitations: Self.union(limitations))
        }
        if let rationale = final?.riskRationale, !rationale.isEmpty { rationales.insert(rationale, at: 0) }

        onProgress(ReviewProgress(stage: .saving, completedBatches: plan.batches.count,
                                  totalBatches: plan.batches.count, message: "Saving review"))
        let stored = StoredReview(
            key: key, provider: provider, number: number, headSHA: head, baseSHA: base,
            summary: merged, risk: risks.max() ?? 0, riskRationale: rationales.joined(separator: "\n\n"),
            findings: findings,
            coverage: ReviewCoverage(totalFiles: diff.files.count, reviewedFiles: plan.reviewedFiles,
                                     skipped: plan.skipped, failedBatches: failed,
                                     additions: plan.additions, deletions: plan.deletions),
            stats: ReviewDiffStats(files: diff.files.count, additions: diff.additions, deletions: diff.deletions,
                                   testFiles: diff.files.filter { ReviewScorecardBuilder.isTestFile($0.path) }.count),
            run: ReviewRunMetadata(runID: runID, profileID: profile.id, profileName: profile.name,
                                   startedAt: startedAt, completedAt: Date(), batchCount: plan.batches.count,
                                   contextMode: "worktree_agent", inputCharacters: inputCharacters,
                                   model: usedModel, toolCalls: toolCalls, repositoryAccess: repositoryAccess),
            ciStatus: ciStatus)
        try store.save(stored)
        return stored
    }

    /// How often each review tool was called, from the tool server's log (one JSON object per line).
    static func toolCalls(log: URL) -> [String: Int] {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [:] }
        var counts: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let tool = entry["tool"] as? String else { continue }
            counts[tool, default: 0] += 1
        }
        return counts
    }

    /// Asks for a review object, retrying once in the same session when the first reply cannot be parsed.
    static func reply(session: any ReviewAgentSession, prompt: String) async throws -> ReviewReply {
        let first = try await session.ask(prompt)
        if let reply = try? ReviewContract.decode(first) { return reply }
        let retry = try await session.ask(ReviewContract.retryPrompt)
        do { return try ReviewContract.decode(retry) }
        catch { throw ReviewEngineError.unparsableReply(String(retry.prefix(300))) }
    }

    // MARK: Batching

    struct Batch: Sendable { var text: String; var files: [String] }
    struct Plan: Sendable {
        var batches: [Batch]
        var skipped: [ReviewCoverage.Skipped]
        var reviewedFiles: Int
        var additions: Int
        var deletions: Int
    }

    /// Groups whole files into batches that fit the budget. Files are never split: a file that does not fit is skipped.
    static func plan(_ diff: ReviewDiff, budget: Int) -> Plan {
        var batches: [Batch] = []
        var skipped: [ReviewCoverage.Skipped] = []
        var current = "", currentFiles: [String] = []
        var reviewed = 0, additions = 0, deletions = 0

        func flush() {
            guard !current.isEmpty else { return }
            batches.append(Batch(text: current, files: currentFiles))
            current = ""; currentFiles = []
        }

        for file in diff.files {
            if file.isBinary {
                skipped.append(.init(path: file.path, reason: "binary file")); continue
            }
            if file.hunks.isEmpty {
                skipped.append(.init(path: file.path, reason: "no textual changes")); continue
            }
            let chunk = "FILE: \(file.path)\n\(file.section)\n"
            if chunk.count > budget {
                skipped.append(.init(path: file.path, reason: "diff too large")); continue
            }
            if !current.isEmpty, current.count + chunk.count > budget { flush() }
            current += chunk
            currentFiles.append(file.path)
            reviewed += 1
            additions += file.additions
            deletions += file.deletions
        }
        flush()
        return Plan(batches: batches, skipped: skipped, reviewedFiles: reviewed, additions: additions, deletions: deletions)
    }

    static func union(_ lines: [String], limit: Int = 8) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for line in lines {
            let normalized = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }
            let key = normalized.lowercased().replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            guard seen.insert(key).inserted else { continue }
            out.append(normalized)
            if out.count == limit { break }
        }
        return out
    }

    // MARK: Git

    @discardableResult
    static func git(_ args: [String], cwd: String, failure: (String) -> ReviewEngineError) async throws -> String {
        let result: ShellResult
        do { result = try await Shell.run("git", args, cwd: cwd) }
        catch { throw failure(error.localizedDescription) }
        guard result.succeeded else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw failure(detail.isEmpty ? "git \(args.first ?? "") exited with \(result.exitCode)" : detail)
        }
        return result.stdout
    }

    static func resolveHead(provider: ReviewProvider, number: Int, sourceBranch: String, forgeHead: String,
                            root: String) async throws -> String {
        var refs = [provider == .github ? "refs/pull/\(number)/head" : "refs/merge-requests/\(number)/head"]
        if !sourceBranch.isEmpty { refs.append(sourceBranch) }
        var fetched: String?
        for ref in refs {
            guard let sha = try? await fetchPrivately(ref, root: root).get(), !sha.isEmpty else { continue }
            fetched = sha
            break
        }
        // The forge's head is what the UI shows and what line comments must match, so prefer it when we have it.
        if !forgeHead.isEmpty, await commitExists(forgeHead, root: root) { return forgeHead }
        if let fetched { return fetched }
        throw ReviewEngineError.fetchFailed("origin has no head revision for this \(provider.requestNoun.lowercased()).")
    }

    static func fetchRef(_ branch: String, root: String) async throws -> String {
        guard !branch.isEmpty else { throw ReviewEngineError.fetchFailed("The target branch is unknown.") }
        switch try await fetchPrivately(branch, root: root) {
        case .success(let sha): return sha
        case .failure(let failure):
            let detail = failure.detail
            throw ReviewEngineError.fetchFailed("origin/\(branch): \(detail.isEmpty ? "fetch failed" : detail)")
        }
    }

    struct FetchFailure: Error { let detail: String }

    /// Fetches `ref` from origin into a ref of its own and returns its commit. FETCH_HEAD is shared by every fetch in the
    /// repository (a review, the Changes tab, the user's terminal), so reading it could return another fetch's revision.
    /// The refspec starts with "+", so a branch name can never be read as a git option.
    static func fetchPrivately(_ ref: String, root: String) async throws -> Result<String, FetchFailure> {
        let local = "refs/moka/review-fetch/\(UUID().uuidString)"
        let result = try await Shell.run("git", ["fetch", "--no-tags", "--quiet", "origin", "+\(ref):\(local)"], cwd: root)
        guard result.succeeded else {
            return .failure(FetchFailure(detail: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        let sha = try? await revParse(local, root: root)
        _ = try? await Shell.run("git", ["update-ref", "-d", local], cwd: root)
        guard let sha else { throw ReviewEngineError.revisionMissing(ref) }
        return .success(sha)
    }

    static func resolveBase(forgeBase: String?, targetTip: String, head: String, root: String) async throws -> String {
        if let forgeBase, !forgeBase.isEmpty, await commitExists(forgeBase, root: root) { return forgeBase }
        let result = try await Shell.run("git", ["merge-base", targetTip, head], cwd: root)
        let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, !sha.isEmpty else {
            throw ReviewEngineError.revisionMissing("the merge base of \(targetTip) and \(head)")
        }
        return sha
    }

    static func revParse(_ ref: String, root: String) async throws -> String {
        let result = try await Shell.run("git", ["rev-parse", ref], cwd: root)
        guard result.succeeded else { throw ReviewEngineError.revisionMissing(ref) }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func commitExists(_ sha: String, root: String) async -> Bool {
        (try? await Shell.run("git", ["cat-file", "-e", "\(sha)^{commit}"], cwd: root))?.succeeded ?? false
    }

    static func chmod(_ flags: [String], _ path: String) async {
        _ = try? await Shell.run("chmod", flags + [path], cwd: nil)
    }

    static func cleanup(repo: GitRepository, worktree: String) async {
        await chmod(["-R", "u+w"], worktree)
        try? await repo.removeWorktree(path: worktree, force: true)
        try? await repo.prune()
        try? FileManager.default.removeItem(atPath: worktree)
    }
}
