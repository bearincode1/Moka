import XCTest
import MokaCore
import MokaGit
import MokaGitUI
import MokaReview
@testable import MokaAgents

/// Round 3: the gate checks the session BRANCH (not HEAD), blocks edited copies, and scans for secret values.
@MainActor
final class PublishGateTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var storeDir = ""
    private var managers: [SessionManager] = []
    private let password = "Zq9!xTr7vLm2#pWk"
    private let apiToken = "tok_live_8f3Kd92LmQp7Xa41"

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "pg-\(UUID().uuidString)")
        repo = tempRoot + "/proj"
        storeDir = tempRoot + "/store"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await git(["add", "-A"]); _ = try await git(["commit", "-m", "init"])
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func manager(gitlabHost: String = "") throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let p = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "basic"])
        var s = AppSettings(); s.maxConcurrentAgents = 6; s.gitlabHost = gitlabHost
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: s, projectSettings: ProjectSettings(), profiles: [p])
        managers.append(m)
        return m
    }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func rec(_ m: SessionManager, _ id: UUID) -> AgentSessionRecord? { m.sessions.first { $0.id == id } }
    @discardableResult private func git(_ args: [String], cwd: String? = nil) async throws -> String { try await Shell.output("git", args, cwd: cwd ?? repo) }

    private func bareOrigin() async throws -> String {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        try await git(["remote", "add", "origin", bare])
        try await git(["push", "-u", "origin", "main"])
        return bare
    }

    private func originState(_ bare: String) async throws -> String { try await Shell.output("git", ["for-each-ref"], cwd: bare) }

    private func write(_ text: String, _ path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// A finished session whose worktree holds the copied credentials. `mutate` plays the agent running git in the worktree.
    private func session(env: String? = nil, _ mutate: (String) async throws -> Void) async throws -> (SessionManager, UUID, Finisher, String) {
        try write(env ?? "DB_PASSWORD=\(password)\nAPP_NAME=Laravel\nDB_DATABASE=myapp\n", repo + "/.env")
        try write("{\"token\":\"\(apiToken)\",\"user\":\"dev\"}\n", repo + "/auth.json")
        let m = try manager()
        let id = try await m.start(title: "Add a file", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        try await mutate(wt)
        return (m, id, Finisher(manager: m, mainWorktree: repo, backend: MockBackend()), wt)
    }

    private func commitAll(_ wt: String, _ paths: [String] = ["-A"]) async throws {
        try await git(["add", "-f"] + paths, cwd: wt); try await git(["commit", "-m", "agent"], cwd: wt)
    }

    private func assertRefused(_ f: Finisher, _ id: UUID, bare: String, contains: [String] = [], file: StaticString = #filePath, line: UInt = #line) async throws {
        let before = try await originState(bare)
        let mainHead = try await git(["rev-parse", "HEAD"])
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("push must be refused", file: file, line: line) }
        catch { for c in contains { XCTAssertTrue(error.localizedDescription.contains(c), error.localizedDescription, file: file, line: line) } }
        let after = try await originState(bare)
        XCTAssertEqual(before, after, "origin unchanged", file: file, line: line)
        for strategy in [MergeStrategy.merge, .squash, .cherryPick] {
            do { _ = try await f.run(id, .mergeLocally(strategy: strategy), removeWorktree: false); XCTFail("\(strategy) must be refused", file: file, line: line) } catch {}
        }
        let mainAfter = try await git(["rev-parse", "HEAD"])
        XCTAssertEqual(mainHead, mainAfter, "project untouched", file: file, line: line)
    }

    // MARK: A.1 the branch, not HEAD

    func testCommittedEnvThenDetachedWorktreeIsStillRefused() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, wt) = try await session { wt in
            try await self.commitAll(wt)
            try await self.git(["switch", "--detach", "main"], cwd: wt)
        }
        let st = try await git(["status", "--porcelain"], cwd: wt)
        XCTAssertFalse(st.contains(".env"))
        try await assertRefused(f, id, bare: bare, contains: [".env", "Nothing was pushed or merged"])
    }

    func testCommittedEnvThenOtherBranchCheckedOutIsStillRefused() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in
            try await self.commitAll(wt)
            try await self.git(["switch", "-c", "elsewhere", "main"], cwd: wt)
        }
        try await assertRefused(f, id, bare: bare, contains: [".env"])
    }

    func testMissingBaseFailsClosedWithClearMessage() async throws {
        try await git(["checkout", "-b", "dev"])
        let (_, id, f, _) = try await session { wt in try await self.commitAll(wt, ["a.php"]) }
        try await git(["checkout", "main"]); try await git(["branch", "-D", "dev"])
        do { _ = try await f.run(id, .mergeLocally(strategy: .cherryPick), removeWorktree: false); XCTFail("must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no longer exists"), error.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains("exited with")) }
    }

    // MARK: A.2 edited copy

    func testEditedCopyAtItsOwnPathIsRefused() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: wt + "/.env"))
            try h.seekToEnd(); try h.write(contentsOf: Data("FEATURE_X=1\n".utf8)); try h.close()
            try await self.commitAll(wt)
        }
        try await assertRefused(f, id, bare: bare, contains: [".env"])
    }

    func testEditedCopyCommittedThenDeletedIsRefused() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in
            try self.write("FEATURE_X=1\n", wt + "/.env")
            try await self.commitAll(wt)
            try await self.git(["rm", "-q", "--cached", ".env"], cwd: wt); try await self.git(["commit", "-m", "del"], cwd: wt)
        }
        try await assertRefused(f, id, bare: bare, contains: [".env"])
    }

    // MARK: A.3 no commit with a staged credential

    func testNoCommitIsEverCreatedForAStagedCredential() async throws {
        let (_, id, f, wt) = try await session { wt in try FileManager.default.copyItem(atPath: wt + "/.env", toPath: wt + "/app.env") }
        let head = try await git(["rev-parse", "HEAD"], cwd: wt)
        func commits() async throws -> [String] {   // every commit object that exists, reachable or not
            try await git(["cat-file", "--batch-all-objects", "--batch-check"], cwd: wt).split(separator: "\n").filter { $0.contains(" commit ") }.map(String.init).sorted()
        }
        let reflog = try await commits()
        do { try await f.commitPending(id, message: "w"); XCTFail("must refuse") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Nothing was committed"), error.localizedDescription) }
        let after = try await commits()
        XCTAssertEqual(reflog, after, "no commit object was ever created")
        let now = try await git(["rev-parse", "HEAD"], cwd: wt)
        XCTAssertEqual(head, now)
    }

    func testStagedBlobIdsAreFullLength() async throws {
        let (_, _, f, wt) = try await session { wt in try await self.git(["add", "-f", ".env"], cwd: wt) }
        let r = try XCTUnwrap(f.manager.sessions.first)
        // the pre-commit staged check must see the copied blob (full ids), not only the post-commit one
        do { try await f.assertPublishable(r, scope: .staged); XCTFail("must refuse") }
        catch { XCTAssertTrue(error.localizedDescription.contains(".env"), error.localizedDescription) }
        _ = wt
    }

    // MARK: A.4 hashing

    func testHashCopiesRetriesWithoutFiltersAndReportsUnhashable() async throws {
        try write("A=1234567890\n", repo + "/x.env")
        try write("*.env filter=broken\n", repo + "/.gitattributes")
        try await git(["config", "filter.broken.clean", "exit 1"]); try await git(["config", "filter.broken.required", "true"])
        try FileManager.default.createDirectory(atPath: repo + "/adir", withIntermediateDirectories: true)
        let r = await Finisher.hashCopies(["x.env", "adir"], root: repo)
        XCTAssertEqual(r.blobs.count, 1, "hashed with --no-filters")
        XCTAssertEqual(r.unhashable, ["adir"], "never silently dropped")
    }

    // MARK: B secret values

    private func codeFile(_ wt: String, _ text: String, _ path: String = "config/app.php") async throws {
        try write(text, wt + "/" + path)
        try await commitAll(wt, [path, "a.php"])
    }

    func testPastedValueIsRefusedNamingKeyAndFileButNotTheValue() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in try await self.codeFile(wt, "<?php return ['pw' => '\(self.password)'];\n") }
        let before = try await originState(bare)
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must refuse") }
        catch let e as SecretValueError {
            let msg = e.localizedDescription
            XCTAssertTrue(msg.contains("DB_PASSWORD"), msg); XCTAssertTrue(msg.contains(".env"), msg)
            XCTAssertTrue(msg.contains("config/app.php"), msg); XCTAssertFalse(msg.contains(password), msg)
            XCTAssertFalse(e.confirmationText.contains(password))
            XCTAssertTrue(e.confirmationText.contains("DB_PASSWORD"))
        }
        let after = try await originState(bare)
        XCTAssertEqual(before, after)
        do { _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: false); XCTFail("must refuse") } catch {}
    }

    func testEditedAndRenamedEnvIsCaughtByValueScan() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in
            try self.write("DB_PASSWORD=\(self.password)\nFEATURE_X=1\n", wt + "/config/app.env")
            try await self.commitAll(wt, ["config/app.env", "a.php"])
        }
        try await assertRefused(f, id, bare: bare, contains: ["DB_PASSWORD", "config/app.env"])
    }

    func testAuthJsonTokenInACommittedFileIsRefused() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in try await self.codeFile(wt, "const TOKEN = '\(self.apiToken)';\n", "src/client.js") }
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must refuse") }
        catch let e as SecretValueError {
            XCTAssertTrue(e.findings.contains { $0.key == "token" && $0.file == "auth.json" && $0.path == "src/client.js" }, e.localizedDescription)
            XCTAssertFalse(e.localizedDescription.contains(apiToken))
        }
        _ = bare
    }

    func testNonSecretKeysInCodeAreNotRefused() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in
            try await self.codeFile(wt, "<?php // APP_NAME=Laravel DB_DATABASE=myapp\n$n='Laravel'; $d='myapp';\n")
        }
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false)
        let state = try await originState(bare)
        XCTAssertTrue(state.contains("refs/heads/agent/"), state)
    }

    /// Regression: a server with many refs (every pull request has `refs/pull/N/head`) gave `git rev-list` more `--not` tips
    /// than fit on a command line; launching it raised an Objective-C exception and the app aborted on Finish → push.
    func testPushWithMoreServerRefsThanFitOnACommandLine() async throws {
        let bare = try await bareOrigin()
        let count = 30_000   // 30k × 41 bytes of hashes is past macOS's 1 MiB ARG_MAX
        var stream = ""
        for n in 0..<count {
            let msg = "pr \(n)\n"
            stream += "commit refs/pull/\(n)/head\ncommitter T <t@example.com> 1700000000 +0000\ndata \(msg.utf8.count)\n\(msg)\n"
        }
        _ = try await Shell.run("git", ["fast-import", "--quiet"], cwd: repo, stdin: stream)
        try await git(["push", "-q", "origin", "refs/pull/*:refs/pull/*"])
        let served = try await Shell.output("git", ["ls-remote", "origin"], cwd: repo)
        XCTAssertGreaterThan(served.split(separator: "\n").count, count)

        let (_, id, f, _) = try await session { wt in try await self.codeFile(wt, "<?php return ['pw' => '\(self.password)'];\n") }
        var confirmed = Set<SecretValueFinding>()
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must prompt first") }
        catch let e as SecretValueError {
            confirmed = Set(e.findings)
            XCTAssertTrue(e.findings.contains { $0.path == "config/app.php" && $0.commit != nil }, e.localizedDescription)   // found via log --stdin
        }
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false, confirmed: confirmed)
        let state = try await originState(bare)
        XCTAssertTrue(state.contains("refs/heads/agent/"), String(state.suffix(500)))
    }

    /// Regression: Finish ignored the GitLab host from Settings, so a self-hosted instance serving git from a sibling
    /// name (git-ssh.example.org for git.example.org) gave "Could not detect a GitHub or GitLab remote" after pushing.
    func testFinishUsesTheGitLabHostFromSettings() async throws {
        try await git(["remote", "add", "origin", "ssh://git@git-ssh.acme-corp.org:4022/team/app.git"])
        let m = try manager(gitlabHost: "git.acme-corp.org")
        let id = try await m.start(title: "Add a file", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        let f = Finisher(manager: m, mainWorktree: repo)
        let b = try await f.requestBackend(try XCTUnwrap(rec(m, id)))
        XCTAssertEqual(b.provider, .gitlab)
        XCTAssertEqual((b as? GitLabBackend)?.host, "git.acme-corp.org")
    }

    func testOverridePublishesAndRecordsKeyNameOnly() async throws {
        let bare = try await bareOrigin()
        let (m, id, f, _) = try await session { wt in try await self.codeFile(wt, "<?php return ['pw' => '\(self.password)'];\n") }
        var confirmed = Set<SecretValueFinding>()
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must prompt first") }
        catch let e as SecretValueError { confirmed = Set(e.findings) }
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false, confirmed: confirmed)
        let state = try await originState(bare)
        XCTAssertTrue(state.contains("refs/heads/agent/"), state)
        let note = m.transcript(id).items.compactMap { item -> String? in if case .error(_, let t) = item { return t } else { return nil } }
        XCTAssertTrue(note.contains { $0.contains("DB_PASSWORD") && $0.contains(".env") }, "\(note)")
        XCTAssertEqual(note.filter { $0.contains("DB_PASSWORD") }.count, 1, "recorded once")
        // no raw secret value anywhere Moka stores
        let files = FileManager.default.enumerator(atPath: storeDir)?.compactMap { $0 as? String } ?? []
        XCTAssertFalse(files.isEmpty)
        for rel in files {
            guard let data = FileManager.default.contents(atPath: storeDir + "/" + rel) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(text.contains(password), rel); XCTAssertFalse(text.contains(apiToken), rel)
        }
        let reviewPath = storeDir + "/\(id.uuidString)/review.json"
        await m.refreshReview(id)
        let review = (try? String(contentsOfFile: reviewPath, encoding: .utf8)) ?? ""
        XCTAssertFalse(review.contains(password))
    }

    func testOverrideDoesNotBypassHardRefusal() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in try await self.commitAll(wt) }
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false, confirmed: [SecretValueFinding(key: ".env", file: ".env", path: ".env", commit: nil)]); XCTFail("must refuse") } catch {}
        let state = try await originState(bare)
        XCTAssertFalse(state.contains("agent/"))
    }

    func testExtractorRules() {
        let env = """
        # comment
        export DB_PASSWORD="Zq9!xTr7vLm2#pWk"
        APP_NAME=Laravel
        DEBUG=true
        APP_KEY=base64:abcdefghijklmnop
        SHORT_TOKEN=abc
        PORT=123456789012
        PLAIN=abcdefghijklmnopqrstuvwx
        MIXED=Ab3dEf6hIj9kLm2nOp
        """
        let vals = SecretExtractor.extract(env, file: ".env")
        XCTAssertEqual(Set(vals.map(\.key)), ["DB_PASSWORD", "APP_KEY", "MIXED"])
        XCTAssertEqual(vals.first { $0.key == "DB_PASSWORD" }?.value, "Zq9!xTr7vLm2#pWk")
        let json = SecretExtractor.extract("{\"a\":{\"b\":[\"abcdefgh1\",\"short\",\"localhost\"]},\"n\":12345678901}", file: "auth.json")
        XCTAssertEqual(json.map(\.value), ["abcdefgh1"])
        let pem = SecretExtractor.extract("-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\nshort\n-----END PRIVATE KEY-----\n", file: "k.pem")
        XCTAssertEqual(pem.map(\.value), ["MIIEvQIBADANBgkqhkiG9w0BAQEFAASC"])
    }

    // MARK: Round 4

    func testSecretInCommitMessageIsRefused() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in
            try await self.git(["add", "a.php"], cwd: wt); try await self.git(["commit", "-m", "use token \(self.apiToken) here"], cwd: wt)
        }
        let before = try await originState(bare)
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must refuse") }
        catch let e as SecretValueError {
            XCTAssertTrue(e.localizedDescription.contains("commit message"), e.localizedDescription)
            XCTAssertTrue(e.localizedDescription.contains("token"), e.localizedDescription)
            XCTAssertFalse(e.localizedDescription.contains(apiToken))
        }
        let after = try await originState(bare)
        XCTAssertEqual(before, after)
    }

    func testSecretInCommitMessageIsRefusedAndCommitUndone() async throws {
        let (_, id, f, wt) = try await session { _ in }
        let head = try await git(["rev-parse", "HEAD"], cwd: wt)
        do { try await f.commitPending(id, message: "pw \(password)"); XCTFail("must refuse") }
        catch let e as SecretValueError { XCTAssertFalse(e.localizedDescription.contains(password)); XCTAssertTrue(e.localizedDescription.contains("commit was undone")) }
        let now = try await git(["rev-parse", "HEAD"], cwd: wt)
        XCTAssertEqual(head, now)
    }

    func testSecretInAFileNameIsRefusedWithoutEchoingIt() async throws {
        _ = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in try await self.codeFile(wt, "x\n", "src/\(self.apiToken).txt") }
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must refuse") }
        catch let e as SecretValueError {
            XCTAssertFalse(e.localizedDescription.contains(apiToken), e.localizedDescription)
            XCTAssertTrue(e.localizedDescription.contains("[redacted]"), e.localizedDescription)
        }
    }

    func testConfirmingOneFindingDoesNotCoverAnother() async throws {
        let bare = try await bareOrigin()
        let (_, id, f, _) = try await session { wt in
            try self.write("const T = '\(self.apiToken)';\n", wt + "/src/old.js")
            try await self.git(["add", "src/old.js"], cwd: wt); try await self.git(["commit", "-m", "old"], cwd: wt)
            try await self.codeFile(wt, "<?php return ['pw' => '\(self.password)'];\n")
        }
        var all: [SecretValueFinding] = []
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must refuse") }
        catch let e as SecretValueError { all = e.findings }
        XCTAssertEqual(all.count, 2, "\(all)")
        let a = try XCTUnwrap(all.first { $0.key == "DB_PASSWORD" })
        let before = try await originState(bare)
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false, confirmed: [a]); XCTFail("B must prompt again") }
        catch let e as SecretValueError { XCTAssertEqual(e.findings.map(\.key), ["token"]) }
        let after = try await originState(bare)
        XCTAssertEqual(before, after)
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false, confirmed: Set(all))
        let pushed = try await originState(bare)
        XCTAssertTrue(pushed.contains("refs/heads/agent/"), pushed)
    }

    func testStaleLocalRemoteRefIsNotTrusted() async throws {
        let bare = try await bareOrigin()
        try write("<?php return ['pw' => '\(password)'];\n", repo + "/config/old.php")
        try await git(["add", "config/old.php"]); try await git(["commit", "-m", "unpushed"])
        let unpushed = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try await git(["update-ref", "refs/remotes/origin/main", unpushed])   // claims the server has it; it does not
        let (_, id, f, _) = try await session { wt in try await self.commitAll(wt, ["a.php"]) }
        let before = try await originState(bare)
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must refuse") }
        catch let e as SecretValueError { XCTAssertTrue(e.findings.contains { $0.path == "config/old.php" }, e.localizedDescription) }
        let after = try await originState(bare)
        XCTAssertEqual(before, after)
    }

    func testReviewWarnsForACopyCommittedThenDeleted() async throws {
        let (m, id, _, _) = try await session { wt in
            try await self.git(["add", "-f", ".env"], cwd: wt); try await self.git(["commit", "-m", "add"], cwd: wt)
            try await self.git(["rm", "-q", "--cached", ".env"], cwd: wt); try await self.git(["commit", "-m", "del"], cwd: wt)
        }
        await m.refreshReview(id)
        let entry = try XCTUnwrap(m.pendingFiles(id).first { $0.path == ".env" })
        XCTAssertNotNil(entry.warning)
    }

    func testPlaceholdersAndUrlsAreNotSecrets() {
        let env = """
        DB_PASSWORD=password
        REDIS_PASSWORD=null
        MAIL_PASSWORD=secret
        DB_USERNAME=sail
        APP_KEY=changeme
        APP_URL=http://localhost:8000
        VITE_URL=https://example.com/some/long/path?x=1
        DATABASE_URL=mysql://appuser:Zq9xTr7vLm2@db.internal/app
        """
        let vals = SecretExtractor.extract(env, file: ".env")
        XCTAssertEqual(vals.map(\.key), ["DATABASE_URL"])
        XCTAssertEqual(vals.first?.value, "appuser:Zq9xTr7vLm2")
    }

    func testInlinePemInEnvOnlyMakesThoseLinesKeyMaterial() {
        let env = """
        DB_PASSWORD=Zq9!xTr7vLm2#pWk
        SIGNING_KEY="-----BEGIN PRIVATE KEY-----
        MIIEvQIBADANBgkqhkiG9w0BAQEFAASC
        -----END PRIVATE KEY-----"
        OTHER_TOKEN=abcd1234efgh5678ijkl
        ONE_LINE="-----BEGIN PRIVATE KEY-----\\nQWERTYUIOPasdfghjklZXCVBNM12\\n-----END PRIVATE KEY-----"
        """
        let vals = SecretExtractor.extract(env, file: ".env")
        let byKey = Dictionary(grouping: vals, by: \.key)
        XCTAssertEqual(byKey["DB_PASSWORD"]?.first?.value, "Zq9!xTr7vLm2#pWk")
        XCTAssertEqual(byKey["SIGNING_KEY"]?.first?.value, "MIIEvQIBADANBgkqhkiG9w0BAQEFAASC")
        XCTAssertEqual(byKey["OTHER_TOKEN"]?.first?.value, "abcd1234efgh5678ijkl")
        XCTAssertEqual(byKey["ONE_LINE"]?.first?.value, "QWERTYUIOPasdfghjklZXCVBNM12")
    }
}
