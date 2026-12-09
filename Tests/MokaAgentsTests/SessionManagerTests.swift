import XCTest
import MokaCore
import MokaGit
import MokaGitUI
@testable import MokaAgents

@MainActor
final class SessionManagerTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var storeDir = ""
    private var managers: [SessionManager] = []

    func testSavedTranscriptsLoadOnlyOnFirstAccess() throws {
        let first = savedSession()
        let second = savedSession()
        let store = SessionStore(directory: URL(fileURLWithPath: storeDir))
        store.save([first, second])
        for id in [first.id, second.id] {
            store.appendTranscript(TranscriptEvent.user(text: "Previous prompt", attachments: []).data(), session: id)
            store.appendTranscript(TranscriptEvent.error(text: "Previous error").data(), session: id)
        }
        let reopened = try manager("silent")
        XCTAssertFalse(reopened.isTranscriptLoaded(first.id))
        XCTAssertFalse(reopened.isTranscriptLoaded(second.id))
        XCTAssertEqual(reopened.transcript(first.id).items.count, 2)
        XCTAssertTrue(reopened.isTranscriptLoaded(first.id))
        XCTAssertFalse(reopened.isTranscriptLoaded(second.id))
    }

    func testRecordingBeforeFirstReadPreservesSavedTranscript() throws {
        let session = savedSession()
        let store = SessionStore(directory: URL(fileURLWithPath: storeDir))
        store.save([session])
        store.appendTranscript(TranscriptEvent.error(text: "saved").data(), session: session.id)
        let reopened = try manager("silent")
        XCTAssertFalse(reopened.isTranscriptLoaded(session.id))
        reopened.recordFinishNote(session.id, "new")
        let errors = reopened.transcript(session.id).items.compactMap { item -> String? in
            if case .error(_, let text) = item { return text }
            return nil
        }
        XCTAssertEqual(errors, ["saved", "new"])
    }

    func testTranscriptAppendsStayInOrderAcrossCloseAndReopen() {
        let store = SessionStore(directory: URL(fileURLWithPath: storeDir))
        let id = UUID()
        let lines = (0..<1_000).map { Data("\($0)".utf8) }
        for line in lines { store.appendTranscript(line, session: id) }
        XCTAssertEqual(store.transcript(session: id), lines)
        store.closeTranscript(session: id)
        let next = Data("after reopening".utf8)
        store.appendTranscript(next, session: id)
        XCTAssertEqual(store.transcript(session: id), lines + [next])
    }

    private func savedSession() -> AgentSessionRecord {
        AgentSessionRecord(title: "Saved session", profileID: "fake", worktreePath: repo, branch: "main",
                           baseBranch: "main", status: .idle)
    }

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "sm-\(UUID().uuidString)")
        repo = tempRoot + "/proj"
        storeDir = tempRoot + "/store"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "init"], cwd: repo)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func profile(_ scenario: String) throws -> AgentProfile {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        return AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, scenario])
    }

    private func manager(_ scenario: String, limit: Int = 6, project: ProjectSettings = ProjectSettings()) throws -> SessionManager {
        var s = AppSettings()
        s.maxConcurrentAgents = limit
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: s, projectSettings: project, profiles: [try profile(scenario)])
        managers.append(m)
        return m
    }

    private func status(_ m: SessionManager, _ id: UUID) -> SessionStatus? { m.sessions.first { $0.id == id }?.status }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func texts(_ t: Transcript) -> (user: Int, agent: Int, tool: Int, errors: [String], agentText: String) {
        var u = 0, a = 0, tl = 0, errs: [String] = [], at = ""
        for i in t.items {
            switch i {
            case .user: u += 1
            case .agent(_, let s): a += 1; at += s
            case .tool: tl += 1
            case .error(_, let s): errs.append(s)
            default: break
            }
        }
        return (u, a, tl, errs, at)
    }

    func testReadOnlySessionAutoRejectsWrites() async throws {
        let m = try manager("permission")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake", readOnly: true)
        try await waitFor("done") { self.status(m, id) == .doneUnreviewed || self.status(m, id) == .idle }
        XCTAssertEqual(m.sessions.first?.readOnly, true)
        XCTAssertNotEqual(status(m, id), .needsApproval)
        let pending = m.transcript(id).items.contains { if case .permission(_, _, nil) = $0 { return true }; return false }
        XCTAssertFalse(pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: (m.sessions.first?.worktreePath ?? "") + "/approved.txt"))
    }

    func testDiscoverModelsBeforeStartingAnySession() async throws {
        var config = try profile("config")
        config.id = UUID().uuidString
        var basic = try profile("basic")
        basic.id = UUID().uuidString
        let key = "Moka.advertisedModels.\(config.id)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [config, basic])
        managers.append(m)

        XCTAssertTrue(m.advertisedModels(profileID: config.id).isEmpty)
        let profileID = config.id
        async let plan = m.discoverModels(profileID: profileID)
        async let code = m.discoverModels(profileID: profileID)
        async let review = m.discoverModels(profileID: profileID)
        let choices = await [plan, code, review]
        XCTAssertEqual(choices.map { $0.map(\.value) }, Array(repeating: ["model-a", "model-b"], count: 3))
        XCTAssertEqual(m.advertisedModels(profileID: profileID).map(\.value), ["model-a", "model-b"])
        let withoutModels = await m.discoverModels(profileID: basic.id)
        XCTAssertTrue(withoutModels.isEmpty)
        XCTAssertTrue(m.sessions.isEmpty)
    }

    func testModelIsAppliedBeforeTheFirstPrompt() async throws {
        let m = try manager("config")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake", acpModel: "model-a")
        try await waitFor("done") { self.status(m, id) == .doneUnreviewed }
        XCTAssertEqual(m.configOptions(id).first { $0.category == "model" }?.currentValue, "model-a")
    }

    func testPreferredModelIsReappliedOnReconnectAfterRelaunch() async throws {
        let m = try manager("config")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { self.status(m, id) == .doneUnreviewed }
        m.shutdown()
        let relaunched = try manager("config")
        relaunched.setPreferredModel(id, "model-a")
        await relaunched.send(id, prompt: "again", attachments: [])
        try await waitFor("second turn") { relaunched.lastAgentReply(id) != nil && !(self.status(relaunched, id)?.isActive ?? true) }
        XCTAssertEqual(relaunched.configOptions(id).first { $0.category == "model" }?.currentValue, "model-a")
    }

    func testIsolatedStartCanBranchFromAGivenCommit() async throws {
        let first = try await Shell.output("git", ["rev-parse", "HEAD"], cwd: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        try "two".write(toFile: repo + "/two.txt", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "two"], cwd: repo)
        let m = try manager("basic")
        let id = try await m.start(title: "From base", prompt: "go", attachments: [], profileID: "fake", baseCommit: first)
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        let head = try await Shell.output("git", ["rev-parse", "HEAD"], cwd: rec.worktreePath)
        XCTAssertEqual(head.trimmingCharacters(in: .whitespacesAndNewlines), first)
        XCTAssertEqual(rec.baseBranch, "main")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rec.worktreePath + "/two.txt"))
    }

    func testUnknownModelIsIgnored() async throws {
        let m = try manager("config")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake", acpModel: "nope")
        try await waitFor("done") { self.status(m, id) == .doneUnreviewed }
        XCTAssertEqual(m.configOptions(id).first { $0.category == "model" }?.currentValue, "model-b")
    }

    func testLastAgentReplyIsTheFinalMessage() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { self.status(m, id) == .doneUnreviewed }
        XCTAssertEqual(m.lastAgentReply(id), "Hello from fake agent")
    }

    func testAdvertisedModelsAreCachedPerProfile() async throws {
        UserDefaults.standard.removeObject(forKey: "Moka.advertisedModels.fake")
        let m = try manager("config")
        XCTAssertTrue(m.advertisedModels(profileID: "fake").isEmpty)
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { self.status(m, id) == .doneUnreviewed }
        XCTAssertEqual(m.advertisedModels(profileID: "fake").map(\.value), ["model-a", "model-b"])
        UserDefaults.standard.removeObject(forKey: "Moka.advertisedModels.fake")
    }

    func testStartupDraftWaitsForFirstSendAndUsesEditedTitle() async throws {
        let m = try manager("basic")
        let attachment = Attachment.file(path: repo + "/README.md", root: repo)
        let draft = SessionManager.Draft(text: "Original", attachments: [(attachment.label, attachment.block)])
        let id = try await m.start(title: nil, prompt: "", attachments: [], profileID: "fake",
                                   isolate: false, initialDraft: draft)
        XCTAssertEqual(status(m, id), .idle)
        XCTAssertEqual(m.draft(id), draft)
        XCTAssertEqual(texts(m.transcript(id)).user, 0)
        XCTAssertFalse(m.isLive(id))
        let chat = SessionDetailView(manager: m, settings: AppSettings())
        chat.show(id)
        XCTAssertEqual(chat.composerText, "Original")
        XCTAssertEqual(chat.pendingAttachmentNames, [attachment.label])
        chat.composerText = "Edited message"
        chat.send()
        try await waitFor("first message") { self.texts(m.transcript(id)).user == 1 }
        XCTAssertNil(m.draft(id))
        XCTAssertEqual(m.sessions.first?.title, "Edited message")
        XCTAssertEqual(texts(m.transcript(id)).user, 1)
    }

    func testKeepPersistsAndStaleKeepDoesNotApproveLaterEdit() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: nil, prompt: "review", attachments: [], profileID: "fake")
        try await waitFor("pending") { self.status(m, id) == .doneUnreviewed }
        let file = try XCTUnwrap(m.pendingFiles(id).first { $0.path == "a.php" })
        XCTAssertTrue(file.isLastTurn)
        let before = await m.reviewSides(id, file: file)
        await m.keepFile(id, file: file)
        XCTAssertTrue(m.pendingFiles(id).isEmpty)
        XCTAssertEqual(status(m, id), .idle)
        let restored = try manager("basic")
        let root = try XCTUnwrap(restored.sessions.first?.worktreePath)
        try "changed".write(toFile: root + "/a.php", atomically: true, encoding: .utf8)
        await restored.refreshReview(id)
        let next = try XCTUnwrap(restored.pendingFiles(id).first)
        XCTAssertNotEqual(file.version, next.version)
        let sides = await restored.reviewSides(id, file: next)
        XCTAssertEqual(sides.text?.left, before.text?.right)
        XCTAssertEqual(sides.text?.right, "changed")
        try "newer".write(toFile: root + "/a.php", atomically: true, encoding: .utf8)
        await restored.keepFile(id, file: next)
        XCTAssertNotEqual(restored.pendingFiles(id).first?.version, next.version)
        XCTAssertEqual(status(restored, id), .doneUnreviewed)
    }

    func testXalHeadlessSessionRejectsResumeButRunsFollowUpPrompts() async throws {
        let script = try XCTUnwrap(Bundle.module.path(forResource: "fake_xal", ofType: "py", inDirectory: "Fixtures"))
        let xal = AgentProfile(id: "xal", name: "Xal", icon: "terminal", command: "/usr/bin/env",
                               args: ["python3", script, "success"], runner: .xalHeadless)
        var settings = AppSettings()
        settings.maxConcurrentAgents = 1
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: settings, projectSettings: ProjectSettings(), profiles: [xal])
        managers.append(m)

        let id = try await m.start(title: nil, prompt: "say hello", attachments: [], profileID: "xal",
                                   isolate: false, inPlaceRoot: repo, provider: "fake-provider", model: "fake-model")
        try await waitFor("Xal completion") { self.status(m, id) == .idle }
        XCTAssertEqual(texts(m.transcript(id)).agentText, "hello from Xal")

        do {
            try await m.resume(id)
            XCTFail("Xal sessions are one-shot and should not resume")
        } catch { XCTAssertTrue(error.localizedDescription.contains("cannot be resumed")) }

        let userCount = texts(m.transcript(id)).user
        await m.send(id, prompt: "another task", attachments: [])
        XCTAssertEqual(texts(m.transcript(id)).user, userCount + 1)
        try await waitFor("Xal follow-up") { self.status(m, id) == .idle && texts(m.transcript(id)).agentText.contains("hello from Xal") && m.transcript(id).items.filter { if case .agent = $0 { return true } else { return false } }.count == 2 }
        XCTAssertTrue(texts(m.transcript(id)).errors.isEmpty)
    }

    func testLaterTurnGroupsPreviouslyPendingFilesAndKeepsGitUntouched() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: nil, prompt: "first", attachments: [], profileID: "fake")
        try await waitFor("first turn") { self.status(m, id) == .doneUnreviewed }
        let root = try XCTUnwrap(m.sessions.first?.worktreePath)
        try "kept".write(toFile: root + "/a.php", atomically: true, encoding: .utf8)
        try "earlier".write(toFile: root + "/b", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        let a = try XCTUnwrap(m.pendingFiles(id).first { $0.path == "a.php" })
        let gitBefore = try await Shell.output("git", ["status", "--porcelain"], cwd: root)
        await m.keepFile(id, file: a)
        let gitAfter = try await Shell.output("git", ["status", "--porcelain"], cwd: root)
        XCTAssertEqual(gitBefore, gitAfter)
        await m.send(id, prompt: "second", attachments: [])
        try await waitFor("second turn") { self.status(m, id) == .doneUnreviewed && m.pendingFiles(id).count == 2 }
        let files = m.pendingFiles(id)
        XCTAssertEqual(files.map(\.isLastTurn), [true, false])
        let sides = await m.reviewSides(id, file: files[0])
        XCTAssertEqual(sides.text?.left, "kept")
        m.markReviewed(id)
        XCTAssertEqual(status(m, id), .doneUnreviewed)
        for file in files { await m.keepFile(id, file: file) }
        XCTAssertEqual(status(m, id), .idle)
    }

    func testSnapshotDoesNotReadThroughSymlinks() throws {
        try FileManager.default.createSymbolicLink(atPath: repo + "/link", withDestinationPath: storeDir)
        try "outside".write(toFile: storeDir + "/private", atomically: true, encoding: .utf8)
        XCTAssertEqual(try ReviewSnapshot.read(root: repo, path: "link/private"), .missing)
        XCTAssertEqual(try ReviewSnapshot.read(root: repo, path: "link").bytes, Data(storeDir.utf8))
        XCTAssertThrowsError(try ReviewSnapshot.read(root: repo, path: "../store/private"))
    }

    func testStartCreatesWorktreeAndRunsTurn() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: nil, prompt: "Add a file\nsecond line", attachments: [], profileID: "fake")
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        XCTAssertEqual(rec.title, "Add a file")
        XCTAssertEqual(rec.branch, "agent/add-a-file")
        XCTAssertEqual(rec.baseBranch, "main")
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec.worktreePath + "/.git"))
        XCTAssertNotEqual(rec.worktreePath, canonicalPath(repo))
        let b = try await Shell.output("git", ["symbolic-ref", "--short", "HEAD"], cwd: rec.worktreePath)
        XCTAssertEqual(b.trimmingCharacters(in: .whitespacesAndNewlines), "agent/add-a-file")
        try await waitFor("doneUnreviewed") { status(m, id) == .doneUnreviewed }
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec.worktreePath + "/a.php"))
        let t = texts(m.transcript(id))
        XCTAssertEqual(t.user, 1)
        XCTAssertEqual(t.agentText, "Hello from fake agent")
        XCTAssertEqual(t.tool, 1)
        XCTAssertEqual(m.counts.working, 0)
        // persisted transcript rebuilds the same items
        let m2 = try manager("basic")
        let t2 = texts(m2.transcript(id))
        XCTAssertEqual(t2.user, 1); XCTAssertEqual(t2.agentText, "Hello from fake agent"); XCTAssertEqual(t2.tool, 1)
        XCTAssertEqual(m2.sessions.first?.agentSessionID, "s1")
    }

    func testUpdateConfigurationChangesCommandForNewSessions() async throws {
        let m = try manager("basic")
        var s = AppSettings()
        s.maxConcurrentAgents = 6
        m.updateConfiguration(settings: s, profiles: [try profile("permission")])   // edited profile args
        let id = try await m.start(title: "cfg", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("needsApproval") { status(m, id) == .needsApproval }   // only the permission scenario asks
    }

    func testUpdateConfigurationKeepsExtraProfiles() throws {
        let m = try manager("basic")
        m.addProfile(AgentProfile(id: "extra", name: "E", icon: "x", command: "e"))
        m.updateConfiguration(settings: AppSettings(), profiles: [try profile("basic")])
        XCTAssertNotNil(m.profile("extra"))
        XCTAssertNotNil(m.profile("fake"))
    }

    func testPermissionFlowStatus() async throws {
        let m = try manager("permission")
        let id = try await m.start(title: "perm", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("needsApproval") { status(m, id) == .needsApproval }
        XCTAssertEqual(m.counts.needsUser, 1)
        var pid: UUID?
        for i in m.transcript(id).items { if case .permission(let p, let r, nil) = i { pid = p; XCTAssertEqual(r.options.count, 2) } }
        m.answer(id, permission: try XCTUnwrap(pid), optionId: "allow")
        try await waitFor("doneUnreviewed") { status(m, id) == .doneUnreviewed }
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec.worktreePath + "/approved.txt"))
        let answered = m.transcript(id).items.contains { if case .permission(_, _, "allow") = $0 { return true }; return false }
        XCTAssertTrue(answered)
    }

    func testStopWhilePendingPermission() async throws {
        let m = try manager("permission")
        let id = try await m.start(title: "perm", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("needsApproval") { status(m, id) == .needsApproval }
        m.stop(id)
        XCTAssertNotEqual(status(m, id), .needsApproval)
        try await waitFor("not active") { !(status(m, id)?.isActive ?? true) }
        XCTAssertNotEqual(status(m, id), .failed)
        let items = m.transcript(id).items
        XCTAssertTrue(items.contains { if case .permission(_, _, "cancelled") = $0 { return true }; return false })
        // the agent received the cancelled outcome and said so
        try await waitFor("agent saw cancelled") { texts(m.transcript(id)).agentText.contains("cancelled") }
    }

    func testCrashMarksFailed() async throws {
        let m = try manager("crash")
        let id = try await m.start(title: "crash", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("failed") { status(m, id) == .failed }
        try await waitFor("boom error") { texts(m.transcript(id)).errors.contains { $0.contains("boom") } }
    }

    func testConcurrencyLimit() async throws {
        let m = try manager("permission", limit: 1)
        let a = try await m.start(title: "first", prompt: "go", attachments: [], profileID: "fake")
        let b = try await m.start(title: "second", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("first needsApproval") { status(m, a) == .needsApproval }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(status(m, b), .starting)
        m.stop(a)
        try await waitFor("second runs") { status(m, b) == .needsApproval }
        XCTAssertFalse(status(m, a)?.isActive ?? true)
    }

    func testCancelDroppingAQueuedTurnOfAnIdleSessionNotifies() async throws {
        let m = try manager("permission", limit: 1)
        let b = try await m.start(title: "first", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("first needsApproval") { status(m, b) == .needsApproval }
        let a = try await m.start(title: "second", prompt: "go", attachments: [], profileID: "fake")
        await m.send(b, prompt: "more", attachments: []) // queued behind the turn in flight
        var pid: UUID?
        for i in m.transcript(b).items { if case .permission(let p, _, nil) = i { pid = p } }
        m.answer(b, permission: try XCTUnwrap(pid), optionId: "allow")
        // The first turn ends and the second session takes the only slot: the queued turn waits in a settled session.
        try await waitFor("second needsApproval") { status(m, a) == .needsApproval }
        try await waitFor("first settled") { status(m, b) == .doneUnreviewed }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(m.queuedCount(b), 1)
        var notified: [UUID] = []
        let token = m.addObserver { notified.append($0) }
        m.cancel(b)
        m.removeObserver(token)
        XCTAssertEqual(m.queuedCount(b), 0)
        XCTAssertEqual(status(m, b), .doneUnreviewed)
        XCTAssertTrue(notified.contains(b), "observers hear that the queue was dropped")
        notified = []
        let again = m.addObserver { notified.append($0) }
        m.cancel(b) // nothing queued: nothing changed
        m.removeObserver(again)
        XCTAssertFalse(notified.contains(b))
    }

    func testShutdownPersistsInterrupted() async throws {
        let m = try manager("permission")
        let id = try await m.start(title: "perm", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("needsApproval") { status(m, id) == .needsApproval }
        m.shutdown()
        let m2 = try manager("permission")
        let rec = try XCTUnwrap(m2.sessions.first { $0.id == id })
        XCTAssertEqual(rec.status, .idle)
        XCTAssertTrue(rec.interrupted)
    }

    func testDeleteRemovesWorktreeAndBranch() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: "del me", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        try await m.delete(id, removeWorktree: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rec.worktreePath))
        let branches = try await Shell.output("git", ["branch", "--list", "agent/*"], cwd: repo)
        XCTAssertTrue(branches.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(m.sessions.isEmpty)
        XCTAssertTrue(SessionStore(directory: URL(fileURLWithPath: storeDir)).load().isEmpty)
    }

    func testRenameAndMarkDone() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: "orig", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        m.rename(id, to: "Renamed")
        m.markDone(id)
        XCTAssertEqual(m.sessions.first?.title, "Renamed")
        XCTAssertEqual(status(m, id), .done)
        let m2 = try manager("basic")
        XCTAssertEqual(m2.sessions.first?.title, "Renamed")
        XCTAssertEqual(m2.sessions.first?.status, .done)
    }

    func testResumeViaLoadDoesNotDuplicateTranscript() async throws {
        let m = try manager("load")
        let id = try await m.start(title: "load", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        m.stop(id)
        let before = m.transcript(id).items.count
        let m2 = try manager("load")
        XCTAssertEqual(m2.transcript(id).items.count, before)
        try await m2.resume(id)
        XCTAssertEqual(m2.transcript(id).items.count, before)
        XCTAssertFalse(texts(m2.transcript(id)).agentText.contains("replayed"))
        let persisted = SessionStore(directory: URL(fileURLWithPath: storeDir)).transcript(session: id)
        XCTAssertFalse(persisted.contains { String(decoding: $0, as: UTF8.self).contains("replayed") })
        await m2.send(id, prompt: "again", attachments: [])
        try await waitFor("second turn") { texts(m2.transcript(id)).user == 2 && !(self.status(m2, id)?.isActive ?? true) }
        XCTAssertFalse(texts(m2.transcript(id)).agentText.contains("replayed"))
    }

    // MARK: continue an outside (CLI) session inside Moka

    private func external(_ id: String, cwd: String) -> ExternalSession {
        ExternalSession(id: id, title: "Outside work", cwd: cwd, branch: "main", lastActivity: Date().addingTimeInterval(-3600),
                        messageCount: 2, path: "/nonexistent.jsonl")
    }

    private func externalEvents() -> [TranscriptEvent] {
        [.user(text: "Earlier question", attachments: []),
         .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Earlier answer"]])]
    }

    func testAdoptExternalCreatesInPlaceSessionAndResumesViaLoad() async throws {
        let m = try manager("load")
        let ext = external("s1", cwd: repo)
        let id = try await m.adoptExternal(ext, events: externalEvents(), profileID: "fake")
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        XCTAssertEqual(rec.agentSessionID, "s1")
        XCTAssertEqual(rec.worktreePath, canonicalPath(repo))
        XCTAssertEqual(rec.branch, "main")
        XCTAssertEqual(rec.baseBranch, "main")
        XCTAssertTrue(m.isInPlace(rec), "no worktree: the in-place guards apply")
        XCTAssertEqual(rec.status, .idle)
        XCTAssertEqual(rec.title, "Outside work")
        XCTAssertEqual(texts(m.transcript(id)).agentText, "Earlier answer")
        XCTAssertEqual(texts(m.transcript(id)).user, 1)
        // Adopting again returns the same session (it would otherwise show up twice).
        let again = try await m.adoptExternal(ext, events: externalEvents(), profileID: "fake")
        XCTAssertEqual(again, id)
        XCTAssertEqual(m.sessions.count, 1)
        // Resume = session/load: the replayed history is not appended, and the next prompt is accepted for session s1.
        try await m.resume(id)
        XCTAssertTrue(m.isLive(id))
        XCTAssertFalse(texts(m.transcript(id)).agentText.contains("replayed"))
        await m.send(id, prompt: "and now", attachments: [])
        try await waitFor("turn done") { texts(m.transcript(id)).user == 2 && !(self.status(m, id)?.isActive ?? true) }
        XCTAssertTrue(texts(m.transcript(id)).errors.isEmpty, "\(texts(m.transcript(id)).errors)")
        XCTAssertFalse(texts(m.transcript(id)).agentText.contains("replayed"))
        // Survives a restart as an ordinary session.
        let m2 = try manager("load")
        XCTAssertEqual(m2.sessions.first?.agentSessionID, "s1")
        XCTAssertEqual(m2.transcript(id).items.count, m.transcript(id).items.count)
    }

    func testAdoptExternalFallsBackToSummaryWhenAgentCannotLoad() async throws {
        let m = try manager("basic")
        let id = try await m.adoptExternal(external("cli-9", cwd: repo), events: externalEvents(), profileID: "fake")
        await m.send(id, prompt: "continue", attachments: [])
        try await waitFor("turn done") { texts(m.transcript(id)).user == 2 && !(self.status(m, id)?.isActive ?? true) }
        XCTAssertTrue(texts(m.transcript(id)).errors.isEmpty, "\(texts(m.transcript(id)).errors)")
        XCTAssertEqual(m.sessions.first { $0.id == id }?.agentSessionID, "s1", "a fresh agent session replaces the CLI id")
    }

    func testAdoptExternalRejectsMissingDirectoryAndUnknownProfile() async throws {
        let m = try manager("basic")
        do { _ = try await m.adoptExternal(external("x", cwd: tempRoot + "/gone"), events: [], profileID: "fake"); XCTFail("expected failure") } catch {}
        do { _ = try await m.adoptExternal(external("x", cwd: repo), events: [], profileID: "nope"); XCTFail("expected failure") } catch {}
        XCTAssertTrue(m.sessions.isEmpty)
    }

    func testNewSessionNeverUsesProjectRoot() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: nil, prompt: "x", attachments: [], profileID: "fake")
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        XCTAssertNotEqual(rec.worktreePath, canonicalPath(repo))
        XCTAssertNotEqual(rec.branch, "main")
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
    }

    // MARK: fix round 1

    func testResumeThenImmediateSendWaitsForSession() async throws {
        let m = try manager("load")
        let id = try await m.start(title: "load", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        m.stop(id)
        try await waitFor("stopped") { !(status(m, id)?.isActive ?? true) }
        let m2 = try manager("load")
        let r = Task { try await m2.resume(id) }
        try await waitFor("resume connecting") { m2.isConnecting(id) }
        await m2.send(id, prompt: "again", attachments: [])
        try await r.value
        try await waitFor("turn done") { texts(m2.transcript(id)).user == 2 && !(self.status(m2, id)?.isActive ?? true) }
        XCTAssertEqual(texts(m2.transcript(id)).user, 2)
        XCTAssertEqual(texts(m2.transcript(id)).errors, [])
        let persisted = SessionStore(directory: URL(fileURLWithPath: storeDir)).transcript(session: id)
        XCTAssertFalse(persisted.contains { String(decoding: $0, as: UTF8.self).contains("replayed") })
    }

    func testStopImmediatelyAfterStartNeverPrompts() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: "quick", prompt: "go", attachments: [], profileID: "fake")
        m.stop(id)
        try await waitFor("idle") { status(m, id) == .idle }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: rec.worktreePath + "/a.php"))
        XCTAssertEqual(status(m, id), .idle)
    }

    func testStopDuringSetupDoesNotLaunch() async throws {
        var ps = ProjectSettings(); ps.worktreeSetupCommand = "sleep 2"
        let m = try manager("basic", project: ps)
        let t = Task { try await m.start(title: "setup", prompt: "go", attachments: [], profileID: "fake") }
        try await waitFor("record") { !m.sessions.isEmpty }
        let id = m.sessions[0].id
        m.stop(id)
        _ = try await t.value
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(status(m, id), .idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: m.sessions[0].worktreePath + "/a.php"))
    }

    func testShutdownDuringSetupKeepsInterrupted() async throws {
        var ps = ProjectSettings(); ps.worktreeSetupCommand = "sleep 2"
        let m = try manager("basic", project: ps)
        let t = Task { try await m.start(title: "setup", prompt: "go", attachments: [], profileID: "fake") }
        try await waitFor("record") { !m.sessions.isEmpty }
        let id = m.sessions[0].id
        m.shutdown()
        _ = try await t.value
        // Read the persisted state directly (a new manager's init would repair a stale .starting).
        let rec = try XCTUnwrap(SessionStore(directory: URL(fileURLWithPath: storeDir)).load().first { $0.id == id })
        XCTAssertEqual(rec.status, .idle)
        XCTAssertTrue(rec.interrupted)
        let events = SessionStore(directory: URL(fileURLWithPath: storeDir)).transcript(session: id)
        XCTAssertTrue(events.contains { String(decoding: $0, as: UTF8.self).contains("\"user\"") })
    }

    func testStartAfterShutdownThrows() async throws {
        let m = try manager("basic")
        m.shutdown()
        do {
            _ = try await m.start(title: "x", prompt: "go", attachments: [], profileID: "fake")
            XCTFail("expected throw")
        } catch {}
        XCTAssertTrue(m.sessions.isEmpty)
    }

    func testSendAfterStopDuringConnectConnectsFresh() async throws {
        let m = try manager("load")
        let id = try await m.start(title: "load", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        m.stop(id)
        try await waitFor("stopped") { !(status(m, id)?.isActive ?? true) }
        let m2 = try manager("load")
        let r = Task { try await m2.resume(id) }
        try await waitFor("resume connecting") { m2.isConnecting(id) }
        m2.stop(id)
        await m2.send(id, prompt: "again", attachments: [])
        _ = try? await r.value
        try await waitFor("turn done") { texts(m2.transcript(id)).agentText.contains("Hello from fake agent") && !(self.status(m2, id)?.isActive ?? true) }
        XCTAssertNotEqual(status(m2, id), .failed)
        XCTAssertEqual(texts(m2.transcript(id)).errors, [])
    }

    func testDiffStatIgnoresLaterCommitsOnBase() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: "stat", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        try "a\nb\nc\n".write(toFile: repo + "/later.txt", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "later"], cwd: repo)
        await m.refreshDiffStat(id)
        let stat = try XCTUnwrap(m.sessions.first { $0.id == id }?.diffStat)
        XCTAssertEqual(stat.files, 1)
        XCTAssertEqual(stat.removed, 0)
    }

    func testDiffStatCountsLinesOfUntrackedFiles() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: "untracked", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        let wt = try XCTUnwrap(m.sessions.first { $0.id == id }?.worktreePath)
        try "1\n2\n3\n".write(toFile: wt + "/more.txt", atomically: true, encoding: .utf8)
        await m.refreshDiffStat(id)
        let stat = try XCTUnwrap(m.sessions.first { $0.id == id }?.diffStat)
        XCTAssertEqual(stat.files, 2)       // a.php (1 line, no trailing newline) + more.txt (3 lines)
        XCTAssertEqual(stat.added, 4)
        XCTAssertEqual(stat.removed, 0)
    }

    func testConcurrentStartsGetDistinctBranches() async throws {
        let m = try manager("basic")
        async let a = m.start(title: "x", prompt: "go", attachments: [], profileID: "fake")
        async let b = m.start(title: "x", prompt: "go", attachments: [], profileID: "fake")
        let (ia, ib) = try await (a, b)
        let branches = Set(m.sessions.filter { $0.id == ia || $0.id == ib }.map(\.branch))
        XCTAssertEqual(branches, ["agent/x", "agent/x-2"])
        for r in m.sessions { XCTAssertTrue(FileManager.default.fileExists(atPath: r.worktreePath + "/.git")) }
    }

    // MARK: Token usage

    /// The `usage` scenario keeps its cumulative counts in `state` across agent processes, like an agent whose
    /// session outlives the process.
    private func usageManager(state: String) throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let profile = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env",
                                   args: ["python3", path, "usage", state])
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [profile])
        managers.append(m)
        return m
    }

    private func xalManager(_ scenario: String) throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_xal", ofType: "py", inDirectory: "Fixtures"))
        let profile = AgentProfile(id: "xal", name: "Xal", icon: "terminal", command: "/usr/bin/env",
                                   args: ["python3", path, scenario], runner: .xalHeadless)
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [profile])
        managers.append(m)
        return m
    }

    private func turnEnded(_ m: SessionManager, _ id: UUID) -> Bool { !(status(m, id)?.isActive ?? true) }

    func testTurnEndingOnAQuestionNeedsInput() async throws {
        let m = try manager("echo")
        let id = try await m.start(title: nil, prompt: "Option A or B? Pick one and I will build it.", attachments: [],
                                   profileID: "fake")
        try await waitFor("reply") { self.turnEnded(m, id) && m.lastAgentReply(id) != nil }
        XCTAssertEqual(status(m, id), .needsInput)
        XCTAssertEqual(m.counts.needsUser, 1)
        XCTAssertTrue(m.sessions.first { $0.id == id }?.unread ?? false)
        await m.send(id, prompt: "All done.", attachments: [])
        try await waitFor("second") { self.turnEnded(m, id) && self.agentTexts(m, id).count == 2 }
        XCTAssertEqual(status(m, id), .idle, "a reply that asks nothing clears it")
    }

    func testWorkflowSessionEndingOnAQuestionDoesNotWait() async throws {
        let m = try manager("echo")
        let id = try await m.start(title: nil, prompt: "Shall I continue?", attachments: [], profileID: "fake",
                                   origin: .workflow)
        try await waitFor("reply") { self.turnEnded(m, id) && m.lastAgentReply(id) != nil }
        XCTAssertEqual(status(m, id), .idle, "a workflow step's turn ends as before; the run decides what comes next")
    }

    func testAcpUsageIsNormalizedPerTurnAndKeptAcrossRelaunch() async throws {
        let state = tempRoot + "/usage-state"
        let m = try usageManager(state: state)
        let perTurn = TokenUsage(input: 1000, output: 100, cachedInput: 400)
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("first turn") { self.turnEnded(m, id) }
        XCTAssertEqual(m.turnUsage(id), perTurn, "the snapshot the agent repeated must not count twice")
        XCTAssertEqual(m.tokenUsage(id), perTurn)
        XCTAssertEqual(m.contextUsage(id), ContextUsage(used: 2200, size: 200000), "context occupancy is its own metric")
        XCTAssertEqual(m.sessions.first { $0.id == id }?.costUSD, 0.01)

        await m.send(id, prompt: "again", attachments: [])
        try await waitFor("second turn") { self.turnEnded(m, id) && texts(m.transcript(id)).user == 2 }
        XCTAssertEqual(m.turnUsage(id), perTurn, "only what the session's cumulative counts gained")
        XCTAssertEqual(m.tokenUsage(id), perTurn + perTurn)
        XCTAssertEqual(m.sessions.first { $0.id == id }?.costUSD, 0.02)

        // Relaunch: the totals and the last snapshot are on the record; the snapshot the agent replays while the
        // session loads only moves the baseline, so the third turn counts what it added.
        m.shutdown()
        let relaunched = try usageManager(state: state)
        XCTAssertEqual(relaunched.tokenUsage(id), perTurn + perTurn)
        await relaunched.send(id, prompt: "third", attachments: [])
        try await waitFor("third turn") { self.turnEnded(relaunched, id) && texts(relaunched.transcript(id)).user == 3 }
        XCTAssertEqual(relaunched.turnUsage(id), perTurn)
        XCTAssertEqual(relaunched.tokenUsage(id), perTurn + perTurn + perTurn)
        XCTAssertEqual(relaunched.contextUsage(id), ContextUsage(used: 4200, size: 200000))
    }

    func testSessionThatReportsNoUsageHasNone() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("turn") { self.turnEnded(m, id) }
        XCTAssertNil(m.turnUsage(id))
        XCTAssertNil(m.tokenUsage(id))
        XCTAssertNil(m.contextUsage(id))
    }

    func testXalTurnReportsItsOwnCounts() async throws {
        let m = try xalManager("success")
        let id = try await m.start(title: nil, prompt: "say hello", attachments: [], profileID: "xal",
                                   isolate: false, inPlaceRoot: repo)
        try await waitFor("first run") { self.status(m, id) == .idle }
        XCTAssertEqual(m.turnUsage(id), TokenUsage(input: 120, output: 15, cachedInput: 80))
        XCTAssertEqual(m.contextUsage(id), ContextUsage(used: 135, size: nil))

        await m.send(id, prompt: "again", attachments: [])
        try await waitFor("second run") { self.status(m, id) == .idle && texts(m.transcript(id)).user == 2 }
        XCTAssertEqual(m.turnUsage(id), TokenUsage(input: 120, output: 15, cachedInput: 80))
        XCTAssertEqual(m.tokenUsage(id), TokenUsage(input: 240, output: 30, cachedInput: 160))
    }

    func testXalFailedTurnStillReportsWhatItSpent() async throws {
        let m = try xalManager("fail")
        let id = try await m.start(title: nil, prompt: "say hello", attachments: [], profileID: "xal",
                                   isolate: false, inPlaceRoot: repo)
        try await waitFor("failure") { self.status(m, id) == .failed }
        XCTAssertEqual(m.turnUsage(id), TokenUsage(input: 60, output: 5, cachedInput: 20))
        XCTAssertEqual(m.tokenUsage(id), TokenUsage(input: 60, output: 5, cachedInput: 20))
    }

    // MARK: Project instructions

    private func commitAll() async throws {
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "files"], cwd: repo)
    }

    private func agentTexts(_ m: SessionManager, _ id: UUID) -> [String] {
        m.transcript(id).items.compactMap { if case .agent(_, let t) = $0 { return t } else { return nil } }
    }

    private func hasInstructionsItem(_ m: SessionManager, _ id: UUID) -> Bool {
        m.transcript(id).items.contains { if case .instructions = $0 { return true } else { return false } }
    }

    func testFirstPromptCarriesInstructionsAndTranscriptKeepsUserText() async throws {
        try "Use Pest.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        try await commitAll()
        let m = try manager("echo")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("reply") { self.turnEnded(m, id) && m.lastAgentReply(id) != nil }
        let reply = try XCTUnwrap(m.lastAgentReply(id))
        XCTAssertTrue(reply.hasPrefix("<project-instructions source=\"Moka\">"))
        XCTAssertTrue(reply.hasSuffix("</project-instructions>\n\ngo"))
        XCTAssertEqual(m.instructions(id)?.files, ["AGENTS.md"])
        let users = m.transcript(id).items.compactMap { if case .user(_, let t, _) = $0 { return t } else { return nil } }
        XCTAssertEqual(users, ["go"])
        guard case .instructions? = m.transcript(id).items.first else { return XCTFail("the block comes before the prompt") }
    }

    func testFollowUpHasNoInstructions() async throws {
        try "Use Pest.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        try await commitAll()
        let m = try manager("echo")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("first") { self.turnEnded(m, id) && m.lastAgentReply(id) != nil }
        await m.send(id, prompt: "again", attachments: [])
        try await waitFor("second") { self.turnEnded(m, id) && self.agentTexts(m, id).count == 2 }
        XCTAssertEqual(agentTexts(m, id).last, "again")
    }

    func testDraftSessionGetsInstructionsOnFirstSendEvenAfterRelaunch() async throws {
        try "Use Pest.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        try await commitAll()
        let m = try manager("echo")
        let id = try await m.start(title: nil, prompt: "", attachments: [], profileID: "fake",
                                   initialDraft: SessionManager.Draft(text: "draft", attachments: []))
        XCTAssertFalse(hasInstructionsItem(m, id))
        m.shutdown()
        let relaunched = try manager("echo")
        await relaunched.send(id, prompt: "hi", attachments: [])
        try await waitFor("reply") { self.turnEnded(relaunched, id) && relaunched.lastAgentReply(id) != nil }
        XCTAssertTrue(try XCTUnwrap(relaunched.lastAgentReply(id)).hasPrefix("<project-instructions"))
        XCTAssertTrue(hasInstructionsItem(relaunched, id))
    }

    func testNoInstructionFilesSendsPromptUnchanged() async throws {
        let m = try manager("echo")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("reply") { self.turnEnded(m, id) && m.lastAgentReply(id) != nil }
        XCTAssertEqual(m.lastAgentReply(id), "go")
        XCTAssertFalse(hasInstructionsItem(m, id))
        XCTAssertNil(m.instructions(id))
    }

    func testProjectSwitchOffInjectsNothing() async throws {
        try "Use Pest.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        try await commitAll()
        var p = ProjectSettings(); p.projectInstructions = false
        let m = try manager("echo", project: p)
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("reply") { self.turnEnded(m, id) && m.lastAgentReply(id) != nil }
        XCTAssertEqual(m.lastAgentReply(id), "go")
    }

    func testFileMatchRuleInlinedForContextPath() async throws {
        try FileManager.default.createDirectory(atPath: repo + "/.moka/steering", withIntermediateDirectories: true)
        try "---\ninclusion: fileMatch\nfileMatchPattern: \"app/**\"\n---\nModels rule"
            .write(toFile: repo + "/.moka/steering/m.md", atomically: true, encoding: .utf8)
        try await commitAll()
        let m = try manager("echo")
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake",
                                   contextPaths: ["app/User.php"])
        try await waitFor("reply") { self.turnEnded(m, id) && m.lastAgentReply(id) != nil }
        XCTAssertEqual(m.instructions(id)?.files, [".moka/steering/m.md"])
    }

    func testOldRecordWithoutFlagNeverInjects() throws {
        let rec = AgentSessionRecord(title: "t", profileID: "fake", worktreePath: "/w", branch: "b", baseBranch: "main")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(rec)) as? [String: Any])
        json.removeValue(forKey: "instructionsPending")
        let decoded = try JSONDecoder().decode(AgentSessionRecord.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.instructionsPending)
    }

    func testXalFirstRunCarriesInstructions() async throws {
        try "Use Pest.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        try await commitAll()
        let m = try xalManager("echo")
        let id = try await m.start(title: nil, prompt: "say hello", attachments: [], profileID: "xal",
                                   isolate: false, inPlaceRoot: repo)
        try await waitFor("run") { self.status(m, id) == .idle && m.lastAgentReply(id) != nil }
        let reply = try XCTUnwrap(m.lastAgentReply(id))
        XCTAssertTrue(reply.hasPrefix("<project-instructions source=\"Moka\">"))
        XCTAssertTrue(reply.hasSuffix("say hello"))
    }

    func testTurningProjectInstructionsOffAppliesToTheNextSession() async throws {
        try "Use Pest.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        try await commitAll()
        let m = try manager("echo")
        m.setProjectInstructions(false)
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("reply") { self.turnEnded(m, id) && m.lastAgentReply(id) != nil }
        XCTAssertEqual(m.lastAgentReply(id), "go")
    }

    func testFailedFirstConnectKeepsInstructionsForTheNextSend() async throws {
        try "Use Pest.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        try await commitAll()
        let script = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let flaky = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env",
                                 args: ["python3", script, "crash-once", tempRoot + "/crashed"])
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [flaky])
        managers.append(m)
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("failure") { self.status(m, id) == .failed }
        XCTAssertEqual(m.sessions.first { $0.id == id }?.instructionsPending, true, "never delivered")
        await m.send(id, prompt: "again", attachments: [])
        try await waitFor("reply") { self.turnEnded(m, id) && m.lastAgentReply(id) != nil }
        let reply = try XCTUnwrap(m.lastAgentReply(id))
        XCTAssertTrue(reply.hasPrefix("<project-instructions"), reply)
        XCTAssertTrue(reply.hasSuffix("\n\nagain"))
        XCTAssertEqual(m.sessions.first { $0.id == id }?.instructionsPending, false)
    }

    /// Whoever sees the session fail sees the instructions kept: the exit used to mark it failed before the failed
    /// turn put them back.
    func testFailedFirstConnectKeepsInstructionsTheMomentItFails() async throws {
        try "Use Pest.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        try await commitAll()
        let script = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let flaky = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env",
                                 args: ["python3", script, "crash-once", tempRoot + "/crashed"])
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [flaky])
        managers.append(m)
        var pendingWhenFailed: [Bool?] = []
        m.onChange = { [unowned m] changed in
            guard let s = m.sessions.first(where: { $0.id == changed }), s.status == .failed else { return }
            pendingWhenFailed.append(s.instructionsPending)
        }
        let id = try await m.start(title: nil, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("failure") { self.status(m, id) == .failed }
        XCTAssertFalse(pendingWhenFailed.isEmpty)
        XCTAssertEqual(pendingWhenFailed.first, true, "failed before the instructions were kept")
    }

    func testStoppingAQueuedFirstPromptKeepsInstructions() async throws {
        try "Use Pest.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        try await commitAll()
        let m = try manager("silent", limit: 1)
        _ = try await m.start(title: "busy", prompt: "hold", attachments: [], profileID: "fake")
        let id = try await m.start(title: "queued", prompt: "go", attachments: [], profileID: "fake")
        XCTAssertEqual(m.sessions.first { $0.id == id }?.instructionsPending, false)
        m.stop(id)
        XCTAssertEqual(m.sessions.first { $0.id == id }?.instructionsPending, true)
    }
}
