import XCTest
import IDEmAgents
import IDEmCodeReview
import IDEmCore
@testable import IDEmFlows

@MainActor
final class AdapterTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var base = ""
    private var managers: [SessionManager] = []
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "flow-adapters-\(UUID().uuidString)")
        repo = tempRoot + "/proj"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "init"], cwd: repo)
        base = try await Shell.output("git", ["rev-parse", "HEAD"], cwd: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        suiteName = "flow-adapters-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        _ = try? await Shell.run("chmod", ["-R", "u+w", tempRoot], cwd: NSTemporaryDirectory())
        try? FileManager.default.removeItem(atPath: tempRoot)
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: Helpers

    private func fixture(_ name: String) throws -> String {
        try XCTUnwrap(Bundle.module.path(forResource: name, ofType: "py", inDirectory: "Fixtures"))
    }

    private func acpProfile(_ scenario: String) throws -> AgentProfile {
        AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env",
                     args: ["python3", try fixture("fake_acp_agent"), scenario])
    }

    private func xalProfile(_ scenario: String = "success") throws -> AgentProfile {
        AgentProfile(id: "xal", name: "Xal", icon: "terminal", command: "/usr/bin/env",
                     args: ["python3", try fixture("fake_xal"), scenario], runner: .xalHeadless)
    }

    private func manager(_ profiles: [AgentProfile], projectSettings: ProjectSettings = ProjectSettings()) -> SessionManager {
        let m = SessionManager(projectRoot: repo,
                               store: SessionStore(directory: URL(fileURLWithPath: tempRoot + "/sessions")),
                               settings: AppSettings(), projectSettings: projectSettings, profiles: profiles)
        managers.append(m)
        return m
    }

    private func workspace() -> GitFlowWorkspace {
        GitFlowWorkspace(projectRoot: repo, worktreeRoot: URL(fileURLWithPath: tempRoot + "/worktrees"))
    }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func git(_ args: [String], _ cwd: String) async throws -> String {
        try await Shell.output("git", args, cwd: cwd).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: GitFlowWorkspace

    func testPlannerWorktreeIsDetachedAndWriteProtected() async throws {
        let ws = workspace()
        let path = try await ws.makePlannerWorktree(base: base)
        XCTAssertTrue(path.hasPrefix(canonicalPath(tempRoot + "/worktrees/flows/")), path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/README.md"))
        let head = try await git(["rev-parse", "HEAD"], path)
        XCTAssertEqual(head, base)
        let ref = try await git(["rev-parse", "--abbrev-ref", "HEAD"], path)
        XCTAssertEqual(ref, "HEAD") // detached
        XCTAssertFalse(FileManager.default.createFile(atPath: path + "/new.txt", contents: Data("x".utf8)))
        XCTAssertThrowsError(try "x".write(toFile: path + "/README.md", atomically: false, encoding: .utf8))

        await ws.removePlannerWorktree(path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        let list = try await git(["worktree", "list", "--porcelain"], repo)
        XCTAssertFalse(list.contains(path), list)
    }

    func testRemovalOnlyTouchesPlannerWorktreesUnderFlows() async throws {
        let ws = workspace()
        let real = try await ws.makePlannerWorktree(base: base)

        let outside = tempRoot + "/user-dir"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try "keep".write(toFile: outside + "/file.txt", atomically: true, encoding: .utf8)
        _ = try await Shell.output("chmod", ["a-w", outside + "/file.txt"])
        await ws.removePlannerWorktree(outside)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside + "/file.txt"))
        let perms = try FileManager.default.attributesOfItem(atPath: outside + "/file.txt")[.posixPermissions] as? Int
        XCTAssertEqual((perms ?? 0) & 0o200, 0, "chmod u+w must not run on a foreign path")

        let notUUID = canonicalPath(tempRoot + "/worktrees/flows") + "/not-a-uuid"
        try FileManager.default.createDirectory(atPath: notUUID, withIntermediateDirectories: true)
        try "keep".write(toFile: notUUID + "/file.txt", atomically: true, encoding: .utf8)
        await ws.removePlannerWorktree(notUUID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: notUUID + "/file.txt"))

        // A `..` escape out of flows/ is refused too.
        await ws.removePlannerWorktree(real + "/../../../user-dir")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside + "/file.txt"))

        await ws.removePlannerWorktree(real)
        XCTAssertFalse(FileManager.default.fileExists(atPath: real))
    }

    func testDirtyCheckoutIsReported() async throws {
        let ws = workspace()
        let clean = await ws.isDirty()
        XCTAssertFalse(clean)
        try "changed\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        let dirty = await ws.isDirty()
        XCTAssertTrue(dirty)
    }

    func testHeadCommitIsReturned() async throws {
        let head = try await workspace().headCommit()
        XCTAssertEqual(head, base)
    }

    func testDiffStatCountsChangesAndUntrackedFiles() async throws {
        try "changed\nmore\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try "new".write(toFile: repo + "/new.txt", atomically: true, encoding: .utf8)
        let stat = await workspace().diffStat(base: base, worktree: repo)
        XCTAssertTrue(stat.contains("README.md"), stat)
        XCTAssertTrue(stat.contains("1 file changed"), stat)
        XCTAssertTrue(stat.contains("1 untracked file"), stat)
    }

    // MARK: SessionManagerFlowHost

    func testReadOnlyPlannerSessionRepliesThroughLastReply() async throws {
        let m = manager([try acpProfile("readonly-write")])
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        var changes: [UUID] = []
        host.onSessionChange { changes.append($0) }
        let path = try await workspace().makePlannerWorktree(base: base)
        let id = try await host.startSession(title: "F · Plan", prompt: "plan it", choice: FlowStageChoice(profileID: "fake"),
                                             worktree: .readOnlyAt(path: path), readOnly: true, taskOrigin: nil)
        // The prompt is already enqueued: no pre-turn idle can be observed.
        XCTAssertEqual(host.status(id)?.isActive, true)
        XCTAssertEqual(host.worktreePath(id), path)
        XCTAssertEqual(m.sessions.first { $0.id == id }?.readOnly, true)
        XCTAssertEqual(m.sessions.first { $0.id == id }?.origin, .flow, "the Agents list tells it apart from sessions started there")
        try await waitFor("turn end") { !(host.status(id)?.isActive ?? true) }
        XCTAssertEqual(host.lastReply(id)?.hasPrefix("write refused"), true, host.lastReply(id) ?? "nil")
        XCTAssertTrue(changes.contains(id))
        XCTAssertFalse(host.isXal("fake"))

        host.close(id)
        XCTAssertTrue(m.configOptions(id).isEmpty)
    }

    func testCoderSessionBranchesFromTheBaseCommit() async throws {
        try "two".write(toFile: repo + "/two.txt", atomically: true, encoding: .utf8)
        _ = try await git(["add", "-A"], repo)
        _ = try await git(["commit", "-m", "two"], repo)
        let m = manager([try acpProfile("basic")])
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        let id = try await host.startSession(title: "F · Code", prompt: "code it", choice: FlowStageChoice(profileID: "fake"),
                                             worktree: .isolatedFrom(commit: base), readOnly: false, taskOrigin: nil)
        let wt = try XCTUnwrap(host.worktreePath(id))
        XCTAssertNotEqual(wt, canonicalPath(repo))
        let head = try await git(["rev-parse", "HEAD"], wt)
        XCTAssertEqual(head, base)
        try await waitFor("turn end") { !(host.status(id)?.isActive ?? true) }
        XCTAssertEqual(host.lastReply(id), "Hello from fake agent")
    }

    func testAcpFollowUpReappliesTheStageModelAfterRelaunch() async throws {
        let m = manager([try acpProfile("config")])
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        let id = try await host.startSession(title: "F · Plan", prompt: "go", choice: FlowStageChoice(profileID: "fake", model: "model-a"),
                                             worktree: .readOnlyAt(path: repo), readOnly: true, taskOrigin: nil)
        try await waitFor("turn end") { !(host.status(id)?.isActive ?? true) }
        XCTAssertEqual(m.configOptions(id).first { $0.category == "model" }?.currentValue, "model-a")
        m.shutdown()

        let m2 = manager([try acpProfile("config")])
        let host2 = SessionManagerFlowHost(manager: m2, defaults: defaults)
        await host2.send(id, prompt: "again")
        XCTAssertEqual(host2.status(id)?.isActive, true)
        try await waitFor("second turn") { host2.lastReply(id) != nil && !(host2.status(id)?.isActive ?? true) }
        XCTAssertEqual(m2.configOptions(id).first { $0.category == "model" }?.currentValue, "model-a")
    }

    func testXalFollowUpStartsANewSessionInTheCoderWorktree() async throws {
        let m = manager([try xalProfile()])
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        var changes: [UUID] = []
        host.onSessionChange { changes.append($0) }
        XCTAssertTrue(host.isXal("xal"))
        let id = try await host.startSession(title: "F · Code", prompt: "code it", choice: FlowStageChoice(profileID: "xal", model: "m1"),
                                             worktree: .isolatedFrom(commit: base), readOnly: false, taskOrigin: nil)
        try await waitFor("first turn") { !(host.status(id)?.isActive ?? true) }
        let wt = try XCTUnwrap(host.worktreePath(id))

        changes = []
        await host.send(id, prompt: "fix it")
        XCTAssertEqual(host.status(id)?.isActive, true)
        XCTAssertEqual(m.sessions.count, 2)
        let fix = try XCTUnwrap(m.sessions.first { $0.id != id })
        XCTAssertEqual(fix.title, "F · Code · fix 1")
        XCTAssertEqual(fix.origin, .flow, "a follow-up round is still a flow session")
        XCTAssertEqual(fix.worktreePath, wt)
        XCTAssertEqual(fix.profileID, "xal")
        XCTAssertEqual(host.worktreePath(id), wt)
        let stored = defaults.dictionary(forKey: "IDEm.flowSessionAliases") as? [String: String]
        XCTAssertEqual(stored?[id.uuidString], fix.id.uuidString)
        XCTAssertEqual(host.currentSession(id), fix.id)
        XCTAssertEqual(host.currentSession(fix.id), fix.id)
        // Once aliased, the fix session's changes are reported as the logical id.
        changes = []

        try await waitFor("fix turn") { !(host.status(id)?.isActive ?? true) }
        XCTAssertEqual(host.lastReply(id), "hello from Xal")
        XCTAssertTrue(changes.contains(id))
        XCTAssertFalse(changes.contains(fix.id))

        // The alias survives a relaunch and a second fix gets the next number.
        let host2 = SessionManagerFlowHost(manager: m, defaults: defaults)
        XCTAssertEqual(host2.status(id), m.sessions.first { $0.id == fix.id }?.status)
        await host2.send(id, prompt: "fix again")
        XCTAssertEqual(m.sessions.last?.title, "F · Code · fix 2")
        try await waitFor("second fix") { !(host2.status(id)?.isActive ?? true) }
    }

    func testXalFollowUpThatCannotStartFailsVisibly() async throws {
        let m = manager([try xalProfile()])
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        var changes: [UUID] = []
        host.onSessionChange { changes.append($0) }
        let id = try await host.startSession(title: "F · Code", prompt: "code it", choice: FlowStageChoice(profileID: "xal"),
                                             worktree: .isolatedFrom(commit: base), readOnly: false, taskOrigin: nil)
        try await waitFor("first turn") { !(host.status(id)?.isActive ?? true) }
        let wt = try XCTUnwrap(host.worktreePath(id))
        _ = try await git(["worktree", "remove", "--force", wt], repo)

        changes = []
        await host.send(id, prompt: "fix it")
        XCTAssertEqual(host.status(id), .failed)
        XCTAssertTrue(changes.contains(id))
        XCTAssertTrue(changes.allSatisfy { $0 == id })
        XCTAssertEqual(m.sessions.count, 1)
    }

    // MARK: EngineFlowReviewer

    func testReviewerRunsTheLocalReviewWithTheChosenProfile() async throws {
        try "new file\n".write(toFile: repo + "/added.txt", atomically: true, encoding: .utf8)
        let reviewProfile = AgentProfile(id: "rev", name: "Rev", icon: "x", command: "/usr/bin/env",
                                         args: ["python3", try fixture("fake_review_agent"), "review"])
        let store = ReviewStore(directory: URL(fileURLWithPath: tempRoot + "/reviews"))
        let reviewer = EngineFlowReviewer(projectRoot: repo, projectID: "proj", store: store, profiles: { [reviewProfile] })
        var usage: [TokenUsage] = []
        let result = try await reviewer.review(key: "flow|x|1", title: "F", base: base, worktree: repo,
                                               choice: FlowStageChoice(profileID: "rev", model: "not-advertised"),
                                               onProgress: { _ in }, onUsage: { usage.append($0) })
        XCTAssertEqual(result.key, "flow|x|1")
        XCTAssertEqual(result.run.profileID, "rev")
        XCTAssertEqual(usage.last, TokenUsage(input: 500, output: 50, cachedInput: 0), "what the review agent reported")
        XCTAssertNotNil(store.review(key: "flow|x|1"))

        do {
            _ = try await reviewer.review(key: "k", title: "F", base: base, worktree: repo, choice: FlowStageChoice(profileID: "gone"),
                                          onProgress: { _ in }, onUsage: { _ in })
            XCTFail("expected an error for an unknown profile")
        } catch {}
    }

    // MARK: Final-review fixes

    func testReviewLeavesOutTheCredentialFilesCopiedIntoTheCoderWorktree() async throws {
        // Not gitignored, so `--exclude-standard` alone would send it to the review model.
        try "SECRET=hunter2\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        var settings = ProjectSettings()
        settings.worktreeCopyFiles = [".env"]
        let m = manager([try acpProfile("basic")], projectSettings: settings)
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        let id = try await host.startSession(title: "F · Code", prompt: "code it", choice: FlowStageChoice(profileID: "fake"),
                                             worktree: .isolatedFrom(commit: base), readOnly: false, taskOrigin: nil)
        try await waitFor("turn end") { !(host.status(id)?.isActive ?? true) }
        let wt = try XCTUnwrap(host.worktreePath(id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt + "/.env"), "IDEm copied the credentials")

        let reviewProfile = AgentProfile(id: "rev", name: "Rev", icon: "x", command: "/usr/bin/env",
                                         args: ["python3", try fixture("fake_review_agent"), "review"])
        let store = ReviewStore(directory: URL(fileURLWithPath: tempRoot + "/reviews"))
        let reviewer = EngineFlowReviewer(projectRoot: repo, projectID: "proj", store: store, profiles: { [reviewProfile] },
                                          excluding: { host.copiedFiles(worktree: $0) })
        let result = try await reviewer.review(key: "flow|x|1", title: "F", base: base, worktree: wt,
                                               choice: FlowStageChoice(profileID: "rev"), onProgress: { _ in }, onUsage: { _ in })
        XCTAssertEqual(result.stats.files, 1, "only the agent's a.php")
        XCTAssertEqual(result.coverage.reviewedFiles, 1)
        let saved = try String(contentsOfFile: tempRoot + "/reviews/reviews.json", encoding: .utf8)
        XCTAssertFalse(saved.contains("hunter2"))
        XCTAssertFalse(saved.contains(".env"))

        // The Code tab's changed files leave it out too.
        let ws = GitFlowWorkspace(projectRoot: repo, worktreeRoot: URL(fileURLWithPath: tempRoot + "/worktrees"),
                                  excluding: { host.copiedFiles(worktree: $0) })
        let changes = await ws.changedFiles(base: base, worktree: wt)
        XCTAssertEqual(changes.map(\.path), ["a.php"])
        // A worktree no session owns falls back to the copy patterns.
        XCTAssertTrue(host.copiedFiles(worktree: repo).contains(".env"))
    }

    func testReviewerReportsProgressAndRemovesAFlowsReviews() async throws {
        try "new file\n".write(toFile: repo + "/added.txt", atomically: true, encoding: .utf8)
        let reviewProfile = AgentProfile(id: "rev", name: "Rev", icon: "x", command: "/usr/bin/env",
                                         args: ["python3", try fixture("fake_review_agent"), "review"])
        let store = ReviewStore(directory: URL(fileURLWithPath: tempRoot + "/reviews"))
        let reviewer = EngineFlowReviewer(projectRoot: repo, projectID: "proj", store: store, profiles: { [reviewProfile] })
        let flowID = UUID(), other = UUID()
        var progress: [String] = []
        for key in ["flow|\(flowID.uuidString)|1", "flow|\(flowID.uuidString)|2", "flow|\(other.uuidString)|1"] {
            _ = try await reviewer.review(key: key, title: "F", base: base, worktree: repo,
                                          choice: FlowStageChoice(profileID: "rev"), onProgress: { progress.append($0) }, onUsage: { _ in })
        }
        try await waitFor("progress") { progress.contains { $0.contains("batch 1 of 1") } }
        reviewer.removeReviews(flowID: flowID)
        XCTAssertEqual(Set(store.load().keys), ["flow|\(other.uuidString)|1"])
    }

    func testChangedFilesAndVersions() async throws {
        try "changed\nmore\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try "a\nb\nc\n".write(toFile: repo + "/new.txt", atomically: true, encoding: .utf8)
        let ws = workspace()
        let files = await ws.changedFiles(base: base, worktree: repo)
        XCTAssertEqual(files, [FlowChangedFile(status: "M", path: "README.md", additions: 2, deletions: 1),
                               FlowChangedFile(status: "A", path: "new.txt", additions: 3, deletions: 0)])
        let readme = await ws.fileVersions(base: base, worktree: repo, path: "README.md")
        XCTAssertEqual(readme.old, "hello\n")
        XCTAssertEqual(readme.new, "changed\nmore\n")
        let added = await ws.fileVersions(base: base, worktree: repo, path: "new.txt")
        XCTAssertEqual(added.old, "")
    }

    func testXalIsRefusedReadOnly() async throws {
        let m = manager([try xalProfile()])
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        do {
            _ = try await host.startSession(title: "F · Plan", prompt: "plan", choice: FlowStageChoice(profileID: "xal"),
                                            worktree: .readOnlyAt(path: repo), readOnly: true, taskOrigin: nil)
            XCTFail("a Xal session cannot run read-only")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("cannot run read-only"), error.localizedDescription)
        }
        XCTAssertTrue(m.sessions.isEmpty)
    }

    func testXalFixRoundIsRefusedInTheProjectCheckout() async throws {
        let m = manager([try xalProfile()])
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        let id = try await host.startSession(title: "F · Code", prompt: "code", choice: FlowStageChoice(profileID: "xal"),
                                             worktree: .readOnlyAt(path: repo), readOnly: false, taskOrigin: nil)
        try await waitFor("first turn") { !(host.status(id)?.isActive ?? true) }
        await host.send(id, prompt: "fix it")
        XCTAssertEqual(host.status(id), .failed)
        XCTAssertEqual(m.sessions.count, 1, "no fix session in the user's checkout")
        XCTAssertTrue(host.lastError(id)?.contains("project checkout") == true, host.lastError(id) ?? "nil")
    }

    func testLastErrorAndCurrentModelComeFromTheSession() async throws {
        let m = manager([try xalProfile("fail"), try acpProfile("config")])
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        let failing = try await host.startSession(title: "F · Code", prompt: "code", choice: FlowStageChoice(profileID: "xal"),
                                                  worktree: .isolatedFrom(commit: base), readOnly: false, taskOrigin: nil)
        try await waitFor("failure") { host.status(failing) == .failed }
        XCTAssertTrue(host.lastError(failing)?.contains("fake failure") == true, host.lastError(failing) ?? "nil")

        let acp = try await host.startSession(title: "F · Plan", prompt: "go", choice: FlowStageChoice(profileID: "fake"),
                                              worktree: .readOnlyAt(path: repo), readOnly: true, taskOrigin: nil)
        try await waitFor("turn end") { !(host.status(acp)?.isActive ?? true) }
        XCTAssertEqual(host.currentModel(acp), "model-b", "the agent's own model when none was chosen")
        XCTAssertNil(host.lastError(acp))
    }

    // MARK: End to end

    private func reviewProfile(_ args: [String]) throws -> AgentProfile {
        AgentProfile(id: "rev", name: "Rev", icon: "x", command: "/usr/bin/env",
                     args: ["python3", try fixture("fake_review_agent")] + args)
    }

    private func orchestrator(_ profiles: [AgentProfile]) -> (FlowOrchestrator, SessionManagerFlowHost, ReviewStore) {
        let m = manager(profiles)
        let host = SessionManagerFlowHost(manager: m, defaults: defaults)
        let reviews = ReviewStore(directory: URL(fileURLWithPath: tempRoot + "/flows"))
        let reviewer = EngineFlowReviewer(projectRoot: repo, projectID: "proj", store: reviews, profiles: { profiles },
                                          excluding: { host.copiedFiles(worktree: $0) })
        let ws = GitFlowWorkspace(projectRoot: repo, worktreeRoot: URL(fileURLWithPath: tempRoot + "/worktrees"),
                                  excluding: { host.copiedFiles(worktree: $0) })
        let o = FlowOrchestrator(store: FlowStore(directory: URL(fileURLWithPath: tempRoot + "/flows")), sessions: host,
                                 reviewer: reviewer, workspace: ws)
        return (o, host, reviews)
    }

    func testEndToEndPlanApproveCodeReviewPasses() async throws {
        let planner = AgentProfile(id: "plan", name: "Planner", icon: "x", command: "/usr/bin/env",
                                   args: ["python3", try fixture("fake_acp_agent"), "flow"])
        let coder = AgentProfile(id: "code", name: "Coder", icon: "x", command: "/usr/bin/env",
                                 args: ["python3", try fixture("fake_acp_agent"), "flow"])
        let (o, _, reviews) = orchestrator([planner, coder, try reviewProfile(["review"])])
        func flow() -> Flow { o.flows[0] }

        let id = try await o.create(title: "Feature", task: "Add a feature file", taskOrigin: nil,
                                    choices: [.plan: FlowStageChoice(profileID: "plan"), .code: FlowStageChoice(profileID: "code"),
                                              .review: FlowStageChoice(profileID: "rev")], maxRounds: 3, pause: false)
        try await waitFor("spec", timeout: 30) { flow().status == .needsUser(.specApproval) }
        let spec = try XCTUnwrap(o.spec(id))
        XCTAssertTrue(spec.hasPrefix("## Goal"), "the spec message, not the closing sentence: \(spec)")
        XCTAssertTrue(FlowPrompts.looksLikeSpec(spec))
        let plannerWorktree = try XCTUnwrap(flow().plannerWorktree)

        o.approveSpec(id)
        try await waitFor("passed", timeout: 60) {
            if case .failed(let m) = flow().status { XCTFail(m); return true }
            return flow().status == .passed
        }
        XCTAssertEqual(flow().status, .passed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plannerWorktree), "planner worktree removed")
        let round = try XCTUnwrap(flow().stage(.review)?.rounds.first)
        XCTAssertEqual(round.blocking, 0)
        let stored = try XCTUnwrap(reviews.review(key: round.key))
        XCTAssertEqual(stored.stats.files, 1)
        let coderSession = try XCTUnwrap(flow().stage(.code)?.sessionID)
        XCTAssertNotEqual(coderSession, flow().stage(.plan)?.sessionID)
    }

    func testEndToEndXalCoderFixRound() async throws {
        let planner = AgentProfile(id: "plan", name: "Planner", icon: "x", command: "/usr/bin/env",
                                   args: ["python3", try fixture("fake_acp_agent"), "flow"])
        let state = tempRoot + "/review-state"
        let (o, host, _) = orchestrator([planner, try xalProfile("write"), try reviewProfile(["findings-once", state])])
        func flow() -> Flow { o.flows[0] }

        let id = try await o.create(title: "Feature", task: "Add a feature file", taskOrigin: nil,
                                    choices: [.plan: FlowStageChoice(profileID: "plan"), .code: FlowStageChoice(profileID: "xal"),
                                              .review: FlowStageChoice(profileID: "rev")], maxRounds: 3, pause: false)
        try await waitFor("spec", timeout: 30) { flow().status == .needsUser(.specApproval) }
        o.approveSpec(id)
        try await waitFor("passed", timeout: 60) {
            if case .failed(let m) = flow().status { XCTFail(m); return true }
            return flow().status == .passed
        }
        let rounds = try XCTUnwrap(flow().stage(.review)?.rounds)
        XCTAssertEqual(rounds.map(\.blocking), [1, 0])
        XCTAssertEqual(rounds.map(\.sentBack), [true, false])
        let coder = try XCTUnwrap(flow().stage(.code)?.sessionID)
        XCTAssertNotEqual(host.currentSession(coder), coder, "the fix round ran in a new Xal session")
        XCTAssertEqual(host.worktreePath(coder), host.worktreePath(host.currentSession(coder)))

        // Token usage: the fix round's counts come from the session that answered; both review rounds are counted.
        let run = TokenUsage(input: 120, output: 15, cachedInput: 80)
        XCTAssertEqual(flow().stage(.code)?.usage.map(\.tokens), [run, run])
        XCTAssertEqual(flow().usage(.code).total, 270)
        XCTAssertEqual(flow().usage(.review).total, 1100)
        XCTAssertTrue(flow().usage(.plan).isUnavailable, "this planner reports no counts")
        XCTAssertTrue(flow().totalUsage.isPartial)
        XCTAssertEqual(flow().totalUsage.total, 1370)
    }

    func testEndToEndUsageIsCountedPerStage() async throws {
        let planner = AgentProfile(id: "plan", name: "Planner", icon: "x", command: "/usr/bin/env",
                                   args: ["python3", try fixture("fake_acp_agent"), "usage"])
        let (o, _, _) = orchestrator([planner, try xalProfile("write"), try reviewProfile(["review"])])
        func flow() -> Flow { o.flows[0] }

        let id = try await o.create(title: "Feature", task: "Add a feature file", taskOrigin: nil,
                                    choices: [.plan: FlowStageChoice(profileID: "plan"), .code: FlowStageChoice(profileID: "xal"),
                                              .review: FlowStageChoice(profileID: "rev")], maxRounds: 3, pause: false)
        try await waitFor("spec", timeout: 30) { flow().status == .needsUser(.specApproval) }
        o.approveSpec(id)
        try await waitFor("passed", timeout: 60) {
            if case .failed(let m) = flow().status { XCTFail(m); return true }
            return flow().status == .passed
        }
        // The planner's cumulative snapshot (sent twice), the Xal run's own counts and the review's snapshot.
        XCTAssertEqual(flow().usage(.plan).total, 1100)
        XCTAssertEqual(flow().usage(.code).total, 135)
        XCTAssertEqual(flow().usage(.review).total, 550)
        let total = flow().totalUsage
        XCTAssertEqual(total.total, 1785)
        XCTAssertFalse(total.isPartial)
        XCTAssertEqual(flow().stage(.plan)?.usage.map(\.tokens), [TokenUsage(input: 1000, output: 100, cachedInput: 400)])
    }
}
