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
    /// There are changes, but none of them could be sent to the reviewer.
    case nothingReviewed([ReviewCoverage.Skipped])
    /// The agent answered none of the review's prompts: why, per batch.
    case reviewFailed([String])
    case unparsableReply(String)

    public var errorDescription: String? {
        switch self {
        case .notARepository(let path): return "\(path) is not inside a git repository."
        case .fetchFailed(let detail): return "Could not fetch the review revision: \(detail)"
        case .revisionMissing(let ref): return "The repository does not contain revision \(ref)."
        case .diffFailed(let detail): return "Could not build the diff: \(detail)"
        case .worktreeFailed(let detail): return "Could not create the review worktree: \(detail)"
        case .noReviewableFiles: return "This request has no reviewable text changes."
        case .nothingReviewed(let skipped):
            return "None of the changed files could be reviewed: \(ReviewCoverage.list(skipped))."
        case .reviewFailed(let batches): return "The review did not finish. \(batches.joined(separator: " "))"
        case .unparsableReply(let text): return "The agent did not return a review object: \(text)"
        }
    }
}

/// One review run: resolve the exact revision, check it out read-only, ask the agent, have what comes back checked
/// against the code, and persist the result. Every exit path removes the worktree.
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
        self.runner = runner ?? ACPReviewAgent(profile: profile, model: model)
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
            let raw = try await Self.git(GitPatch.arguments([base, head]), cwd: projectRoot) { .diffFailed($0) }
            let reviewBrief: ReviewBrief
            if let brief { reviewBrief = brief } else {
                reviewBrief = await pullRequestBrief(backend: backend, number: number, request: request, base: base,
                                                     head: head, onProgress: onProgress)
            }
            var job = Job(key: StoredReview.key(provider: provider.rawValue, number: number), provider: provider.rawValue,
                          number: number, head: head, base: base, worktree: worktree, ciStatus: request.checksStatus,
                          isIsolated: true, startedAt: startedAt, runID: runID, brief: reviewBrief,
                          diff: ReviewDiffParser.parse(raw))
            job.previous = store.review(key: job.key)
            if let previous = job.previous, previous.headSHA != head {
                job.isFollowUp = previous.run.level.map { $0 == level.rawValue } ?? true
                job.since = await changes(since: previous, in: job.diff, head: head)
            }
            let stored = try await review(job, onProgress: onProgress, onUsage: onUsage)
            await Self.cleanup(repo: repo, worktree: worktree)
            return stored
        } catch {
            await Self.cleanup(repo: repo, worktree: worktree)
            throw error
        }
    }

    /// What changed in the request since `previous` read it, when only that has to be read again: nil when the last review
    /// did not cover everything, was made at another level, or read a revision that is not here any more. After a rebase
    /// the two revisions also differ in what others changed, so only what the request itself still changes counts.
    private func changes(since previous: StoredReview, in diff: ReviewDiff, head: String) async -> Job.Since? {
        guard previous.coverage.isComplete, previous.run.level == level.rawValue, !previous.headSHA.isEmpty,
              await Self.commitExists(previous.headSHA, root: projectRoot),
              let raw = try? await Self.git(GitPatch.arguments([previous.headSHA, head]), cwd: projectRoot, failure: { .diffFailed($0) })
        else { return nil }
        let files = ReviewDiffParser.parse(raw).files.compactMap { file -> ReviewDiffFile? in
            guard let whole = diff.file(path: file.path) else { return nil }
            let own = whole.hunks.compactMap(\.headRange)
            var file = file
            file.hunks = file.hunks.filter { hunk in hunk.headRange.map { range in own.contains { $0.overlaps(range) } } ?? whole.isDeleted }
            file.additions = file.hunks.flatMap(\.lines).filter { $0.kind == .addition }.count
            file.deletions = file.hunks.flatMap(\.lines).filter { $0.kind == .deletion }.count
            return file.hunks.isEmpty ? nil : file
        }
        return files.isEmpty ? nil : Job.Since(revision: previous.headSHA, diff: ReviewDiff(files: files))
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
    /// and their contents never reach the review model or the stored review, committed or not: they are left out of the
    /// diff, and the review's tools and file requests refuse them.
    /// `onUsage`: the token counts the review agent reported so far, after every prompt — corrective ones and failed
    /// batches included — so a caller keeps them even when the review does not finish.
    public func runLocal(key: String, title: String, base: String, worktree: String,
                         excluding: CopiedFileSet = .none, brief: ReviewBrief? = nil,
                         onProgress: @escaping @Sendable (ReviewProgress) -> Void,
                         onUsage: @escaping @Sendable (TokenUsage) -> Void = { _ in }) async throws -> StoredReview {
        let startedAt = Date()
        onProgress(ReviewProgress(stage: .preparing, message: "Collecting changes"))
        let raw = try await Self.localPatch(base: base, worktree: worktree, excluding: excluding)
        var job = Job(key: key, provider: "flow", number: 0, head: "worktree", base: base, worktree: worktree,
                      excluding: excluding, isIsolated: false, startedAt: startedAt, brief: brief ?? ReviewBrief(goal: title),
                      diff: ReviewDiffParser.parse(raw))
        // Which version of the worktree the last review read is not recorded, so all of it is read again; the open
        // findings are still checked for whether they were fixed.
        job.previous = store.review(key: key) ?? job.brief.previousReview.flatMap(store.review(key:))
        job.isFollowUp = job.previous.map { $0.run.level.map { $0 == level.rawValue } ?? true } ?? false
        return try await review(job, onProgress: onProgress, onUsage: onUsage)
    }

    /// What the checkout changes against `base`, as one patch. Git only pairs a moved file with where it went when it
    /// knows both, so new files are announced to a copy of the index; the real one stays as it is.
    static func localPatch(base: String, worktree: String, excluding: CopiedFileSet) async throws -> String {
        let place = try await Self.git(["rev-parse", "--git-path", "index"], cwd: worktree) { .diffFailed($0) }
            .trimmingCharacters(in: .newlines)
        let index = URL(fileURLWithPath: place, relativeTo: URL(fileURLWithPath: worktree, isDirectory: true))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moka-review-index-\(UUID().uuidString)", isDirectory: true)
        let copy = folder.appendingPathComponent("index")
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: index.path) { try FileManager.default.copyItem(at: index, to: copy) }
        } catch { throw ReviewEngineError.diffFailed(error.localizedDescription) }
        func indexed(_ args: [String], stdin: String? = nil) async throws -> String {
            try await Self.git(args, cwd: worktree, index: copy.path, stdin: stdin) { .diffFailed($0) }
        }

        // A folder in this list is a repository of its own.
        let untracked = try await indexed(["ls-files", "--others", "--exclude-standard", "-z"]).split(separator: "\0").map(String.init)
            .filter { !excluding.contains($0) && !$0.hasSuffix("/") }
        try Task.checkCancellation()
        if !untracked.isEmpty {
            _ = try await indexed(["--literal-pathspecs", "add", "--intent-to-add", "--pathspec-from-file=-", "--pathspec-file-nul"],
                              stdin: untracked.map { $0 + "\0" }.joined())
        }
        let changed = try await indexed(["diff", "--name-only", "--no-renames", "-z", base])
        let hidden = changed.split(separator: "\0").map(String.init).filter(excluding.contains)
        let pathspec = hidden.isEmpty ? [] : ["--", "."] + hidden.map { ":(exclude,literal)\($0)" }
        return try await indexed(GitPatch.arguments([base] + pathspec))
    }

    // MARK: The run

    /// What one run works on.
    private struct Job: Sendable {
        /// The part of the change to read when the rest was read before.
        struct Since: Sendable { var revision: String, diff: ReviewDiff }

        var key: String, provider: String, number: Int
        var head: String, base: String, worktree: String
        var excluding = CopiedFileSet.none
        var ciStatus: String?
        /// The worktree was made for this run, so nobody else changes it.
        var isIsolated: Bool
        var startedAt: Date, runID = UUID().uuidString
        var brief: ReviewBrief
        var diff: ReviewDiff
        /// The last review of the same request.
        var previous: StoredReview?
        /// Whether this review builds on the last one: its open findings are checked instead of found again.
        var isFollowUp = false
        var since: Since?
    }

    private func review(_ job: Job, onProgress: @escaping @Sendable (ReviewProgress) -> Void,
                        onUsage: @escaping @Sendable (TokenUsage) -> Void) async throws -> StoredReview {
        var job = job
        let access = ReviewFileAccess(root: job.worktree, excluding: job.excluding)
        let worktree = job.worktree
        /// The head version of a file the reviewer may read. A link is its target's name, not what the target holds.
        let lines: @Sendable (String) -> [String]? = { path in
            guard case .inside = access.place(path),
                  (try? FileManager.default.destinationOfSymbolicLink(atPath: worktree + "/" + path)) == nil else { return nil }
            return ReviewAnchor.headLines(of: path, in: worktree)
        }
        var plan = ReviewPlan(job.diff, reading: job.since?.diff, budget: batchBudget, source: lines)
        if plan.batches.isEmpty, job.since != nil {
            job.since = nil
            plan = ReviewPlan(job.diff, budget: batchBudget, source: lines)
        }
        guard !plan.batches.isEmpty else {
            let unread = ReviewCoverage(totalFiles: job.diff.files.count, reviewedFiles: 0, skipped: plan.skipped).unread
            throw unread.isEmpty ? ReviewEngineError.noReviewableFiles : .nothingReviewed(unread)
        }

        onProgress(ReviewProgress(stage: .analyzing, completedBatches: 0, totalBatches: plan.batches.count,
                                  message: "Analyzing diff"))
        // Moka's review tools log each call here (outside the worktree, which may be read-only).
        let toolLog = FileManager.default.temporaryDirectory.appendingPathComponent("moka-review-tools-\(job.runID).jsonl")
        defer { try? FileManager.default.removeItem(at: toolLog) }
        let excluding = job.excluding
        let tools = toolsExecutable.map { ReviewTools.spec(root: worktree, logURL: toolLog, excluding: excluding, executable: $0) }
            ?? ReviewTools.spec(root: worktree, logURL: toolLog, excluding: excluding)
        let attached = runner.attachesTools ? tools : nil
        if job.brief.guidelines.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { job.brief.guidelines = guidelines }
        let conversation = ReviewConversation { [runner] in
            try await runner.open(cwd: worktree, tools: attached, excluding: excluding) { detail in
                onProgress(ReviewProgress(stage: .analyzing, message: detail))
            }
        }
        try await conversation.start()
        do {
            let stored = try await ask(conversation, job: job, plan: plan, lines: lines, tools: attached != nil, toolLog: toolLog,
                                       onProgress: onProgress, onUsage: onUsage)
            await conversation.end()
            return stored
        } catch {
            await conversation.end()
            throw error
        }
    }

    /// Asks `conversation` about every batch, then about the change as a whole if it took several, has the findings checked
    /// and stores what holds up.
    private func ask(_ conversation: ReviewConversation, job: Job, plan: ReviewPlan, lines: @escaping @Sendable (String) -> [String]?,
                     tools: Bool, toolLog: URL, onProgress: @escaping @Sendable (ReviewProgress) -> Void,
                     onUsage: @escaping @Sendable (TokenUsage) -> Void) async throws -> StoredReview {
        let diff = job.diff, total = plan.batches.count
        let report = UsageReport(conversation: conversation, onUsage: onUsage)
        var candidates: [FindingCandidate] = []
        var summaries: [ReviewSummary] = []
        var risks: [Int] = []
        var rationales: [String] = []
        var failed: [String] = []
        var unanswered = Set<String>()

        let context = [job.brief.render(),
                       job.previous.map { ReviewContract.previousText($0, isFollowUp: job.isFollowUp, since: job.since?.revision) } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        for (index, batch) in plan.batches.enumerated() {
            try Task.checkCancellation()
            onProgress(ReviewProgress(stage: .analyzing, completedBatches: index, totalBatches: total,
                                      message: "Analyzing batch \(index + 1) of \(total)"))
            do {
                let reply = try await conversation.reply { [level] new in
                    ReviewContract.prompt(diffBatch: batch.text,
                                          manifest: new ? ReviewPlan.list(diff, batch: batch, skipped: plan.skipped, unchanged: plan.unchanged)
                                              : "Changed files in this batch: " + Self.union(batch.files, limit: .max).joined(separator: ", "),
                                          context: new ? context : nil, level: level, base: job.base, head: job.head, tools: tools)
                }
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
                try Task.checkCancellation()
                failed.append("Batch \(index + 1): \(error.localizedDescription)")
                unanswered.formUnion(batch.files)
            }
        }
        // No answer at all is a failure, not a review without findings; what was stored before stays.
        guard failed.count < total else { throw ReviewEngineError.reviewFailed(failed) }

        onProgress(ReviewProgress(stage: .validating, completedBatches: total, totalBatches: total, message: "Validating findings"))
        func kept(_ candidates: [FindingCandidate]) -> [ReviewFinding] {
            candidates.map { ReviewAnchor.anchor($0, diff: diff, worktree: job.worktree) }.filter { level.admits($0) }
        }
        var findings = ReviewAnchor.dedupe(kept(candidates))

        // The change as a whole: the overall verdict, goal coverage, risks across files. A single batch was the whole.
        var final: ReviewReply?
        var finalFailure: String?
        if total > 1 {
            onProgress(ReviewProgress(stage: .validating, completedBatches: total, totalBatches: total, message: "Assessing the whole change"))
            let finalPrompt = ReviewContract.finalPrompt(level: level, batchSummaries: summaries, findings: findings)
            do {
                final = try await conversation.reply { _ in finalPrompt }
                await report()
            } catch is CancellationError {
                await report()
                throw CancellationError()
            } catch {
                await report()
                try Task.checkCancellation()
                finalFailure = error.localizedDescription
            }
        }
        if let final {
            findings = ReviewAnchor.dedupe(findings + kept(final.findings))
            risks.append(final.risk)
        }

        let checked = try await check(findings, conversation: conversation, job: job, lines: lines, tools: tools, report: report,
                                      onProgress: onProgress)

        var toolCalls = Self.toolCalls(log: toolLog)
        let ownReads = await conversation.observedReads
        if ownReads > 0 { toolCalls[ReviewRunMetadata.agentReadKey] = ownReads }
        let repositoryAccess = !toolCalls.isEmpty

        var limitations = final.map(\.summary.limitations) ?? summaries.flatMap(\.limitations)
        if !repositoryAccess {
            limitations.insert("The reviewer did not read the repository beyond the diff; findings rest on the changed lines alone.", at: 0)
        }
        limitations += job.brief.limitations
        if let since = job.since {
            limitations.append("Only what changed since \(since.revision.prefix(8)) was read; the last review read the rest.")
        }
        if let failure = checked.failure { limitations.append("The second check of the findings did not finish: \(failure)") }
        if checked.dropped > 0 {
            limitations.append("\(ReviewScorecardBuilder.counted(checked.dropped, "finding")) did not hold up in the second check and \(checked.dropped == 1 ? "was" : "were") left out; the summary was written before it.")
        }
        if let finalFailure {
            limitations.append("The final pass over the whole change failed: \(finalFailure)")
            limitations.append("Cross-batch interactions were not assessed together.")
        }
        if !plan.skipped.isEmpty {
            limitations.append("\(plan.skipped.count) file(s) were skipped: \(ReviewCoverage.list(plan.skipped))")
        }
        if !failed.isEmpty { limitations.append("\(failed.count) review batch(es) failed.") }
        if job.isIsolated, let status = try? await Shell.run("git", ["status", "--porcelain"], cwd: job.worktree), status.succeeded,
           !status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            limitations.append("The agent modified the review worktree; those changes were discarded.")
        }
        limitations.append("Static source analysis; no runtime tests or security scanners were executed.")
        if let rationale = final?.riskRationale, !rationale.isEmpty { rationales.insert(rationale, at: 0) }

        onProgress(ReviewProgress(stage: .saving, completedBatches: total, totalBatches: total, message: "Saving review"))
        let read = (plan.files + plan.unchanged).filter { !unanswered.contains($0.path) }
        var stored = StoredReview(
            key: job.key, provider: job.provider, number: job.number, headSHA: job.head, baseSHA: job.base,
            summary: Self.merged(summaries, final: final?.summary, limitations: limitations),
            risk: risks.max() ?? 0, riskRationale: rationales.joined(separator: "\n\n"),
            findings: checked.findings,
            coverage: ReviewCoverage(totalFiles: diff.files.count, reviewedFiles: read.count,
                                     skipped: plan.skipped, failedBatches: failed,
                                     additions: read.reduce(0) { $0 + $1.additions },
                                     deletions: read.reduce(0) { $0 + $1.deletions }),
            stats: ReviewDiffStats(files: diff.files.count, additions: diff.additions, deletions: diff.deletions,
                                   testFiles: diff.files.filter { ReviewScorecardBuilder.isTestFile($0.path) }.count),
            run: ReviewRunMetadata(runID: job.runID, profileID: profile.id, profileName: profile.name,
                                   startedAt: job.startedAt, completedAt: Date(), batchCount: total,
                                   contextMode: "worktree_agent", inputCharacters: await conversation.inputCharacters,
                                   model: await conversation.model, toolCalls: toolCalls, repositoryAccess: repositoryAccess),
            ciStatus: job.ciStatus)
        stored.run.level = level.rawValue
        stored.run.since = job.since?.revision
        let result = stored, unread = unanswered.union(stored.coverage.unread.map(\.path))
        return try store.save(result, after: job.previous?.key) { previous in
            ReviewCarryOver.merge(previous, into: result, unread: unread, rechecked: job.isFollowUp ? checked.earlier : nil) {
                ReviewAnchor.moved($0, to: diff)
            }
        } finishing: { $0.risk = Self.risk($0.risk, findings: $0.findings, lowered: checked.lowered) }
    }

    /// The findings after the second check.
    private struct Checked: Sendable {
        var findings: [ReviewFinding] = []
        /// What became of the last review's open findings, by id.
        var earlier: [String: ReviewCarryOver.Recheck] = [:]
        /// How many findings of this review were refuted or could not be proved.
        var dropped = 0
        /// Whether any of them is less serious than reported, or gone.
        var lowered = false
        /// Why findings were left without an answer.
        var failure: String?
    }

    /// Has the findings of this review, and the last one's open findings that it did not report again, checked in a session
    /// of its own. Asks nothing when there are none. A check that fails leaves the findings as they were reported.
    private func check(_ findings: [ReviewFinding], conversation: ReviewConversation, job: Job, lines: @escaping @Sendable (String) -> [String]?,
                       tools: Bool, report: UsageReport, onProgress: @escaping @Sendable (ReviewProgress) -> Void) async throws -> Checked {
        let diff = job.diff
        let last = (job.previous?.findings ?? []).filter { !$0.isManual }
        let known = last + (job.previous?.settled ?? [])
        let pairs = ReviewCarryOver.matches(known, findings)
        // What the user dismissed is not worth a second look.
        let dismissed = Set(pairs.filter { known[$0.0].status == .rejected }.map(\.1)), repeated = Set(pairs.map(\.0))
        var claims = findings.indices.filter { !dismissed.contains($0) }.map { ReviewVerification.Claim(finding: findings[$0]) }
        if job.isFollowUp {
            claims += last.indices.filter { !repeated.contains($0) && last[$0].status != .rejected }.map {
                ReviewVerification.Claim(finding: ReviewAnchor.moved(last[$0], to: diff) ?? last[$0], isEarlier: true)
            }
        }
        var checked = Checked()
        guard !claims.isEmpty else { checked.findings = findings; return checked }

        var outcomes: [(ReviewVerification.Claim, ReviewVerification.Outcome)] = []
        let (groups, left) = ReviewVerification.groups(claims)
        await conversation.end()
        for (i, group) in groups.enumerated() {
            guard checked.failure == nil else { outcomes += group.map { ($0, ReviewVerification.unchecked($0)) }; continue }
            try Task.checkCancellation()
            onProgress(ReviewProgress(stage: .validating, completedBatches: i, totalBatches: groups.count,
                                      message: "Checking \(ReviewScorecardBuilder.counted(claims.count, "finding"))"))
            do {
                let answers = try await conversation.reply({ new in
                    ReviewVerification.prompt(group, isFirst: new, base: job.base, head: job.head, diff: diff, tools: tools)
                }, decode: { try ReviewVerification.decode($0, count: group.count) })
                await report()
                let byID = Dictionary(answers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                outcomes += group.enumerated().map { n, claim in
                    (claim, byID[n + 1].map { ReviewVerification.outcome(of: claim, $0, diff: diff, lines: lines) } ?? ReviewVerification.unchecked(claim))
                }
            } catch is CancellationError {
                await report()
                throw CancellationError()
            } catch {
                await report()
                try Task.checkCancellation()
                checked.failure = error.localizedDescription
                outcomes += group.map { ($0, ReviewVerification.unchecked($0)) }
            }
        }
        outcomes += left.map { ($0, ReviewVerification.unchecked($0)) }

        var standing: [String: ReviewFinding] = [:]
        for (claim, outcome) in outcomes {
            switch outcome {
            case .stands(let finding):
                if claim.isEarlier { checked.earlier[finding.id] = .present(finding); continue }
                if finding.severity.rank < claim.finding.severity.rank { checked.lowered = true }
                if level.admits(finding) { standing[finding.id] = finding }
            case .gone:
                if claim.isEarlier { checked.earlier[claim.finding.id] = .fixed; continue }
                checked.dropped += 1
                checked.lowered = true
            case .unknown: break
            }
        }
        checked.findings = findings.enumerated().compactMap { i, finding in dismissed.contains(i) ? finding : standing[finding.id] }
        return checked
    }

    /// The reviewer's risk band, kept in line with the findings that are left: never below what the most serious one means,
    /// and once the check took some away, not above it either.
    static func risk(_ reported: Int, findings: [ReviewFinding], lowered: Bool) -> Int {
        let worst = findings.filter { !$0.isManual && $0.status != .rejected }.map(\.severity).max { $0.rank < $1.rank }
        let bounds: ClosedRange<Int>
        switch worst {
        case .critical: bounds = 75...100
        case .high: bounds = 50...75
        case .medium: bounds = 25...50
        default: bounds = 0...25
        }
        return max(bounds.lowerBound, lowered ? min(reported, bounds.upperBound) : reported)
    }

    /// One summary out of the batches' and, when there was one, the final pass's.
    private static func merged(_ summaries: [ReviewSummary], final: ReviewSummary?, limitations: [String]) -> ReviewSummary {
        let verdict = summaries.max(by: { $0.verdict.rank < $1.verdict.rank })?.verdict ?? .unknown
        let headline = summaries.first(where: { !$0.headline.isEmpty })?.headline ?? ""
        let overview = union(summaries.flatMap(\.changeOverview))
        return ReviewSummary(
            verdict: final.map(\.verdict).flatMap { $0 == .unknown ? nil : $0 } ?? verdict,
            headline: final.map(\.headline).flatMap { $0.isEmpty ? nil : $0 } ?? headline,
            changeOverview: final.map(\.changeOverview).flatMap { $0.isEmpty ? nil : $0 } ?? overview,
            risks: union((final?.risks ?? []) + summaries.flatMap(\.risks)),
            testGaps: union((final?.testGaps ?? []) + summaries.flatMap(\.testGaps)),
            limitations: union(limitations, limit: 12))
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

    /// `index`: another index file for git to work with instead of the checkout's own.
    @discardableResult
    static func git(_ args: [String], cwd: String, index: String? = nil, stdin: String? = nil,
                    failure: (String) -> ReviewEngineError) async throws -> String {
        let result: ShellResult
        do {
            if let index {
                result = try await Shell.run("env", ["GIT_INDEX_FILE=\(index)", Shell.which("git") ?? "git"] + args, cwd: cwd, stdin: stdin)
            } else { result = try await Shell.run("git", args, cwd: cwd, stdin: stdin) }
        } catch { throw failure(error.localizedDescription) }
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

/// Reports a run's token counts whenever they grew: after every prompt, corrective ones and failed batches included, so a
/// run that fails or is interrupted still leaves what its agent reported.
private actor UsageReport {
    private let conversation: ReviewConversation
    private let onUsage: @Sendable (TokenUsage) -> Void
    private var reported = TokenUsage()

    init(conversation: ReviewConversation, onUsage: @escaping @Sendable (TokenUsage) -> Void) {
        self.conversation = conversation; self.onUsage = onUsage
    }

    func callAsFunction() async {
        guard let usage = await conversation.usage, usage != reported else { return }
        reported = usage
        onUsage(usage)
    }
}
