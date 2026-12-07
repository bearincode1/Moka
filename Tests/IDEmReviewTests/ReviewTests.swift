import Foundation
import XCTest
import IDEmCore
@testable import IDEmReview

final class FakeRunner: CLIRunner, @unchecked Sendable {
    struct Call: Equatable { var exe: String; var args: [String]; var cwd: String }
    private let lock = NSLock()
    private var _calls: [Call] = []
    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
    var responses: [(match: @Sendable ([String]) -> Bool, result: ShellResult)] = []
    func on(_ prefix: [String], stdout: String, code: Int32 = 0, stderr: String = "") {
        responses.append(({ $0.starts(with: prefix) }, ShellResult(exitCode: code, stdout: stdout, stderr: stderr)))
    }
    func run(_ executable: String, _ args: [String], cwd: String) async throws -> ShellResult {
        lock.lock(); _calls.append(Call(exe: executable, args: args, cwd: cwd)); lock.unlock()
        for r in responses where r.match(args) { return r.result }
        return ShellResult(exitCode: 0, stdout: "", stderr: "")
    }
}

final class ReviewChecksTests: XCTestCase {
    private func lines(_ n: Int) -> String { (1...n).map { "log line \($0)" }.joined(separator: "\n") }

    func testGitHubChecksWithFailedJobLogTails() async throws {
        let runner = FakeRunner()
        // gh exits 1 when a check failed; the JSON is still on stdout.
        runner.on(GitHubBackend.checksArguments(42), stdout: """
        [{"name":"build","bucket":"pass","state":"SUCCESS","link":"https://github.com/a/b/actions/runs/1/job/11"},
         {"name":"tests","bucket":"fail","state":"FAILURE","link":"https://github.com/a/b/actions/runs/1/job/12"},
         {"name":"deploy","bucket":"pending","state":"PENDING","link":""}]
        """, code: 1)
        runner.on(GitHubBackend.failedLogArguments(job: "12"), stdout: lines(100))
        let checks = try await GitHubBackend(worktree: "/repo", runner: runner).checks(number: 42)
        XCTAssertEqual(checks.map(\.name), ["build", "tests", "deploy"])
        XCTAssertEqual(checks.map(\.state), ["pass", "fail", "pending"])
        XCTAssertNil(checks[0].logTail)
        let tail = try XCTUnwrap(checks[1].logTail)
        XCTAssertEqual(tail.split(separator: "\n").count, 80)
        XCTAssertTrue(tail.hasSuffix("log line 100"))
        XCTAssertFalse(tail.contains("log line 20\n"))
    }

    func testGitHubWithoutChecksIsEmpty() async throws {
        let runner = FakeRunner()
        runner.on(GitHubBackend.checksArguments(42), stdout: "", code: 1, stderr: "no checks reported on the 'x' branch")
        let checks = try await GitHubBackend(worktree: "/repo", runner: runner).checks(number: 42)
        XCTAssertTrue(checks.isEmpty)
    }

    func testGitLabPipelineJobsWithFailedTraceTails() async throws {
        let runner = FakeRunner()
        runner.on(GitLabBackend.pipelinesArguments(15), stdout: #"[{"id":77,"status":"failed"},{"id":70,"status":"success"}]"#)
        runner.on(GitLabBackend.jobsArguments(pipeline: 77), stdout: #"[{"id":5,"name":"lint","status":"success"},{"id":6,"name":"phpunit","status":"failed"}]"#)
        runner.on(GitLabBackend.traceArguments(job: 6), stdout: lines(100))
        let checks = try await GitLabBackend(worktree: "/repo", runner: runner).checks(number: 15)
        XCTAssertEqual(checks.map(\.name), ["lint", "phpunit"])
        XCTAssertEqual(checks.map(\.state), ["success", "failed"])
        XCTAssertEqual(checks[1].logTail?.split(separator: "\n").count, 80)
        XCTAssertTrue(checks[1].logTail?.hasSuffix("log line 100") ?? false)
    }
}

let ghListJSON = """
[{"number":42,"title":"Add review panel","author":{"login":"dani","is_bot":false},"headRefName":"feature/review","baseRefName":"main","state":"OPEN","isDraft":true,"url":"https://github.com/acme/app/pull/42","updatedAt":"2026-11-20T10:15:30Z","reviewDecision":"CHANGES_REQUESTED","statusCheckRollup":[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS","name":"build"},{"__typename":"CheckRun","status":"COMPLETED","conclusion":"FAILURE","name":"lint"}]},
{"number":7,"title":"Fix typo","author":{"login":"bob"},"headRefName":"typo","baseRefName":"main","state":"OPEN","isDraft":false,"url":"https://github.com/acme/app/pull/7","updatedAt":"2026-11-19T08:00:00Z","reviewDecision":"APPROVED","statusCheckRollup":[{"__typename":"StatusContext","state":"PENDING"},{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"}]},
{"number":3,"title":"No checks","author":{"login":"eve"},"headRefName":"x","baseRefName":"main","state":"MERGED","isDraft":false,"url":"u","updatedAt":"2026-01-01T00:00:00Z","reviewDecision":"","statusCheckRollup":[]}]
"""

let ghViewJSON = """
{"number":42,"title":"Add review panel","author":{"login":"dani"},"headRefName":"feature/review","baseRefName":"main","state":"OPEN","isDraft":false,"url":"https://github.com/acme/app/pull/42","updatedAt":"2026-11-20T10:15:30Z","reviewDecision":"APPROVED","statusCheckRollup":[],
"body":"## Summary\\n\\nAdds **review** panel, see [docs](http://x.y).\\n- one\\n- two",
"comments":[{"id":"IC_1","author":{"login":"bob"},"body":"Looks good","createdAt":"2026-11-20T11:00:00Z"}],
"reviews":[{"id":"R_1","author":{"login":"alice"},"body":"","state":"APPROVED","submittedAt":"2026-11-20T12:00:00Z"},{"id":"R_2","author":{"login":"carl"},"body":"","state":"COMMENTED","submittedAt":"2026-11-20T12:30:00Z"}],
"files":[{"path":"Sources/A.swift","additions":10,"deletions":2,"changeType":"MODIFIED"},{"path":"New.swift","additions":5,"deletions":0,"changeType":"ADDED"},{"path":"Old.swift","additions":0,"deletions":9,"changeType":"DELETED"}]}
"""

let ghInlineJSON = """
[{"id":991,"user":{"login":"bob"},"body":"nit","path":"Sources/A.swift","line":12,"created_at":"2026-11-20T11:30:00Z"}]
"""

let glabListJSON = """
[{"id":9001,"iid":15,"title":"Draft: Refactor billing","state":"opened","draft":true,"author":{"id":1,"username":"maria","name":"Maria G"},"source_branch":"billing-refactor","target_branch":"develop","web_url":"https://gitlab.acme.io/g/p/-/merge_requests/15","updated_at":"2026-11-21T09:00:00.123Z","head_pipeline":{"id":5,"status":"running"}},
{"id":9002,"iid":16,"title":"Hotfix","state":"merged","author":{"username":"joe"},"source_branch":"hf","target_branch":"main","web_url":"w","updated_at":"2026-11-18T09:00:00.000Z","pipeline":{"status":"success"},"approved_by":[{"user":{"username":"x"}}]}]
"""

let glabNotesJSON = """
[{"id":1,"body":"added 1 commit","system":true,"author":{"username":"maria"},"created_at":"2026-11-21T09:00:00.000Z"},
{"id":2,"body":"Why this?","system":false,"author":{"username":"joe"},"created_at":"2026-11-21T10:00:00.000Z","resolvable":true,"resolved":false,"position":{"new_path":"app/Billing.php","old_path":"app/Billing.php","new_line":33}},
{"id":3,"body":"General remark","system":false,"author":{"username":"ann"},"created_at":"2026-11-21T11:00:00.000Z","resolvable":false}]
"""

let sampleDiff = """
diff --git a/app/Billing.php b/app/Billing.php
index 111..222 100644
--- a/app/Billing.php
+++ b/app/Billing.php
@@ -1,3 +1,4 @@
 <?php
-old line
+new line
+another
 tail
diff --git a/docs/new file.md b/docs/new file.md
new file mode 100644
--- /dev/null
+++ b/docs/new file.md
@@ -0,0 +1,2 @@
+a
+b
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
--- a/gone.txt
+++ /dev/null
@@ -1,1 +0,0 @@
-bye
diff --git a/x.txt b/y.txt
similarity index 100%
rename from x.txt
rename to y.txt
"""

final class ReviewTests: XCTestCase {
    func testProviderDetection() {
        XCTAssertEqual(ReviewProvider.detect(remoteURL: "git@github.com:acme/app.git"), .github)
        XCTAssertEqual(ReviewProvider.detect(remoteURL: "https://github.com/acme/app"), .github)
        XCTAssertEqual(ReviewProvider.detect(remoteURL: "ssh://git@gitlab.acme.io:2222/g/p.git"), .gitlab)
        XCTAssertEqual(ReviewProvider.detect(remoteURL: "https://user:tok@gitlab.com/g/p.git"), .gitlab)
        XCTAssertNil(ReviewProvider.detect(remoteURL: "git@git.internal.example:g/p.git"))
        XCTAssertEqual(ReviewProvider.host(ofRemote: "git@git.internal.example:g/p.git"), "git.internal.example")
        XCTAssertNil(ReviewProvider.detect(remoteURL: ""))
    }

    func testFactoryDetection() async {
        let r = FakeRunner()
        r.on(["remote", "get-url"], stdout: "git@github.com:acme/app.git\n")
        let b = await ReviewBackendFactory.detect(worktree: "/wt", runner: r)
        XCTAssertEqual(b?.provider, .github)
        XCTAssertEqual(r.calls.first, .init(exe: "git", args: ["remote", "get-url", "origin"], cwd: "/wt"))

        let r2 = FakeRunner()
        r2.on(["remote", "get-url"], stdout: "git@code.acme.io:g/p.git\n")
        r2.on(["auth", "status"], stdout: "ok")
        let b2 = await ReviewBackendFactory.detect(worktree: "/wt", runner: r2)
        XCTAssertEqual(b2?.provider, .gitlab)   // glab checked first on unknown hosts

        let r3 = FakeRunner()
        r3.on(["remote", "get-url"], stdout: "", code: 2, stderr: "no remote")
        let b3 = await ReviewBackendFactory.detect(worktree: "/wt", runner: r3)
        XCTAssertNil(b3)
    }

    func testConfiguredGitLabHostMatchesSSHAlias() async {
        let r = FakeRunner()
        r.on(["remote", "get-url"], stdout: "git@work-gitlab:g/p.git\n")
        r.on(["-G"], stdout: "user git\nhostname git.acme.org\nport 22\n")
        let b = await ReviewBackendFactory.detect(worktree: "/wt", runner: r, gitlabHost: "https://git.acme.org/")
        XCTAssertEqual(b?.provider, .gitlab)
    }

    func testConfiguredGitLabHostMatchesSiblingSSHHost() async {
        let r = FakeRunner()
        r.on(["remote", "get-url"], stdout: "ssh://git@git-ssh.cps.acme.org:4022/g/p.git\n")
        let b = await ReviewBackendFactory.detect(worktree: "/wt", runner: r, gitlabHost: "git.cps.acme.org")
        XCTAssertEqual(b?.provider, .gitlab)
        r.on(["auth", "status"], stdout: "", code: 1)
        let other = await ReviewBackendFactory.detect(worktree: "/wt", runner: r, gitlabHost: "git.other.org")
        XCTAssertNil(other)
    }

    func testGitHubListParsing() throws {
        let l = try GitHubBackend.parseList(ghListJSON)
        XCTAssertEqual(l.count, 3)
        XCTAssertEqual(l[0].number, 42)
        XCTAssertEqual(l[0].author, "dani")
        XCTAssertEqual(l[0].sourceBranch, "feature/review")
        XCTAssertEqual(l[0].targetBranch, "main")
        XCTAssertTrue(l[0].isDraft)
        XCTAssertEqual(l[0].state, "open")
        XCTAssertEqual(l[0].reviewDecision, "changes_requested")
        XCTAssertEqual(l[0].checksStatus, "failure")
        XCTAssertNotNil(l[0].updatedAt)
        XCTAssertEqual(l[1].checksStatus, "pending")
        XCTAssertEqual(l[1].reviewDecision, "approved")
        XCTAssertNil(l[2].checksStatus)
        XCTAssertNil(l[2].reviewDecision)
        XCTAssertEqual(l[2].state, "merged")
    }

    func testGitHubDetailsParsing() throws {
        var d = try GitHubBackend.parseDetails(ghViewJSON)
        XCTAssertEqual(d.summary.number, 42)
        XCTAssertEqual(d.comments.map(\.author), ["bob", "alice"])   // empty COMMENTED review skipped
        XCTAssertTrue(d.comments[1].body.hasPrefix("[Approved]"))
        XCTAssertEqual(d.files.map(\.status), ["M", "A", "D"])
        XCTAssertEqual(d.files[0].additions, 10)
        XCTAssertEqual(d.files[2].deletions, 9)
        d.comments += GitHubBackend.parseReviewComments(ghInlineJSON)
        XCTAssertEqual(d.comments.last?.path, "Sources/A.swift")
        XCTAssertEqual(d.comments.last?.line, 12)
        XCTAssertThrowsError(try GitHubBackend.parseList("not json"))
    }

    func testGitLabParsing() throws {
        let l = try GitLabBackend.parseList(glabListJSON)
        XCTAssertEqual(l.count, 2)
        XCTAssertEqual(l[0].number, 15)
        XCTAssertEqual(l[0].author, "maria")
        XCTAssertEqual(l[0].state, "open")
        XCTAssertTrue(l[0].isDraft)
        XCTAssertEqual(l[0].checksStatus, "pending")
        XCTAssertNotNil(l[0].updatedAt)
        XCTAssertEqual(l[1].state, "merged")
        XCTAssertEqual(l[1].checksStatus, "success")
        XCTAssertEqual(l[1].reviewDecision, "approved")
        XCTAssertEqual(try GitLabBackend.parseList("null"), [])

        let notes = GitLabBackend.parseNotes(glabNotesJSON)
        XCTAssertEqual(notes.count, 2)   // system note dropped
        XCTAssertEqual(notes[0].path, "app/Billing.php")
        XCTAssertEqual(notes[0].line, 33)
        XCTAssertEqual(notes[0].isResolved, false)
        XCTAssertNil(notes[1].path)
        XCTAssertNil(notes[1].isResolved)

        let view = """
        {"iid":15,"title":"T","description":"Body text","state":"opened","author":{"username":"maria"},"source_branch":"s","target_branch":"t","web_url":"w"}
        """
        let d = try GitLabBackend.parseDetails(viewJSON: view, notesJSON: glabNotesJSON, diff: sampleDiff)
        XCTAssertEqual(d.body, "Body text")
        XCTAssertEqual(d.files.count, 4)
    }

    func testUnifiedDiffFiles() {
        let f = UnifiedDiff.files(sampleDiff)
        XCTAssertEqual(f.map(\.path), ["app/Billing.php", "docs/new file.md", "gone.txt", "y.txt"])
        XCTAssertEqual(f.map(\.status), ["M", "A", "D", "R"])
        XCTAssertEqual(f[0].additions, 2); XCTAssertEqual(f[0].deletions, 1)
        XCTAssertEqual(f[1].additions, 2)
        XCTAssertEqual(f[2].deletions, 1)
        let sec = UnifiedDiff.sections(sampleDiff)[0]
        let r = UnifiedDiff.reconstruct(sec.text)
        XCTAssertEqual(r.old, "<?php\nold line\ntail")
        XCTAssertEqual(r.new, "<?php\nnew line\nanother\ntail")
    }

    func testMarkdownStrip() {
        let s = MarkdownLite.strip("## Title\n**bold** and `code` [link](http://x)\n- item\n<!-- hidden -->")
        XCTAssertEqual(s, "Title\nbold and code link (http://x)\n• item")
    }

    func testCreateRequestGitHub() async throws {
        let r = FakeRunner()
        r.on(["pr", "create"], stdout: "Creating pull request...\nhttps://github.com/acme/app/pull/9\n")
        let b = GitHubBackend(worktree: "/wt", runner: r)
        let url = try await b.createRequest(title: "T", body: "B", source: "agent/x", target: "main")
        XCTAssertEqual(url, "https://github.com/acme/app/pull/9")
        XCTAssertEqual(r.calls.first?.args, ["pr", "create", "--title", "T", "--body", "B", "--head", "agent/x", "--base", "main"])
        XCTAssertEqual(r.calls.first?.exe, "gh")
    }

    func testCreateRequestGitLab() async throws {
        let r = FakeRunner()
        r.on(["mr", "create"], stdout: "Creating merge request for agent/x into main\n\nhttps://gitlab.com/acme/app/-/merge_requests/3\n")
        let b = GitLabBackend(worktree: "/wt", runner: r)
        let url = try await b.createRequest(title: "T", body: "B", source: "agent/x", target: "main")
        XCTAssertEqual(url, "https://gitlab.com/acme/app/-/merge_requests/3")
        XCTAssertEqual(r.calls.first?.args, ["mr", "create", "--title", "T", "--description", "B", "--source-branch", "agent/x",
                                             "--target-branch", "main", "--yes"])
        XCTAssertEqual(r.calls.first?.exe, "glab")
    }

    func testGitHubArguments() async throws {
        XCTAssertEqual(GitHubBackend.listArguments(.mine).first?.suffix(2), ["--author", "@me"])
        XCTAssertEqual(GitHubBackend.listArguments(.closed).count, 2)
        XCTAssertEqual(GitHubBackend.listArguments(.open)[0].prefix(6), ["pr", "list", "--limit", "50", "--json", GitHubBackend.listFields])

        let r = FakeRunner()
        r.on(["pr", "view", "5", "--json", "headRefOid"], stdout: "abc123\n")
        let b = GitHubBackend(worktree: "/wt", runner: r)
        try await b.comment(number: 5, body: "hi")
        try await b.approve(number: 5)
        try await b.merge(number: 5, method: .squash)
        try await b.checkout(number: 5)
        _ = try await b.diff(number: 5)
        try await b.lineComment(number: 5, path: "a/b.swift", line: 9, body: "x")
        let args = r.calls.map(\.args)
        XCTAssertEqual(args[0], ["pr", "comment", "5", "--body", "hi"])
        XCTAssertEqual(args[1], ["pr", "review", "5", "--approve"])
        XCTAssertEqual(args[2], ["pr", "merge", "5", "--squash"])
        XCTAssertEqual(args[3], ["pr", "checkout", "5"])
        XCTAssertEqual(args[4], ["pr", "diff", "5", "--color", "never"])
        XCTAssertEqual(args[6], ["api", "-X", "POST", "repos/{owner}/{repo}/pulls/5/comments", "-f", "body=x",
                                 "-f", "commit_id=abc123", "-f", "path=a/b.swift", "-F", "line=9", "-f", "side=RIGHT"])
        XCTAssertTrue(r.calls.allSatisfy { $0.exe == "gh" && $0.cwd == "/wt" })
    }

    func testGitHubListAndDetailsViaRunner() async throws {
        let r = FakeRunner()
        r.on(["pr", "list"], stdout: ghListJSON)
        r.on(["pr", "view"], stdout: ghViewJSON)
        r.on(["api"], stdout: ghInlineJSON)
        let b = GitHubBackend(worktree: "/wt", runner: r)
        let closed = try await b.list(state: .closed)
        XCTAssertEqual(r.calls.count, 2)
        XCTAssertEqual(closed.first?.number, 42)   // sorted by updatedAt desc
        let d = try await b.details(number: 42)
        XCTAssertEqual(d.comments.count, 3)
    }

    func testGitLabArguments() async throws {
        XCTAssertEqual(GitLabBackend.listArguments(.open, username: nil), [["mr", "list", "-F", "json", "--per-page", "50"]])
        XCTAssertEqual(GitLabBackend.listArguments(.reviewRequested, username: "joe")[0].suffix(2), ["--reviewer", "joe"])
        XCTAssertEqual(GitLabBackend.listArguments(.closed, username: nil)[1].last, "--merged")

        let r = FakeRunner()
        r.on(["mr", "view"], stdout: #"{"iid":3,"diff_refs":{"base_sha":"b","start_sha":"s","head_sha":"h"},"title":"t"}"#)
        let b = GitLabBackend(worktree: "/wt", runner: r)
        try await b.comment(number: 3, body: "yo")
        try await b.approve(number: 3)
        try await b.merge(number: 3, method: .rebase)
        try await b.merge(number: 3, method: .merge)
        try await b.checkout(number: 3)
        try await b.lineComment(number: 3, path: "p.php", line: 4, body: "c")
        let args = r.calls.map(\.args)
        XCTAssertEqual(args[0], ["mr", "note", "3", "-m", "yo"])
        XCTAssertEqual(args[1], ["mr", "approve", "3"])
        XCTAssertEqual(args[2], ["mr", "merge", "3", "--yes", "--rebase"])
        XCTAssertEqual(args[3], ["mr", "merge", "3", "--yes"])
        XCTAssertEqual(args[4], ["mr", "checkout", "3"])
        XCTAssertTrue(args[6].contains("position[head_sha]=h"))
        XCTAssertTrue(args[6].contains("position[new_line]=4"))
        XCTAssertTrue(r.calls.allSatisfy { $0.exe == "glab" })
    }

    func testGitLabDetailsViaRunner() async throws {
        let r = FakeRunner()
        r.on(["mr", "view"], stdout: #"{"iid":15,"title":"T","description":"d","state":"opened","author":{"username":"m"},"source_branch":"s","target_branch":"t","web_url":"w"}"#)
        r.on(["api"], stdout: glabNotesJSON)
        r.on(["mr", "diff"], stdout: sampleDiff)
        let d = try await GitLabBackend(worktree: "/wt", runner: r).details(number: 15)
        XCTAssertEqual(d.comments.count, 2)
        XCTAssertEqual(d.files.count, 4)
    }

    func testUnauthorizedActionWhileSignedInKeepsRealError() async {
        let r = FakeRunner()
        r.on(["mr", "approve"], stdout: "", code: 1, stderr: "POST .../approve: 401 Unauthorized")
        do { try await GitLabBackend(worktree: "/wt", runner: r).approve(number: 3); XCTFail() }
        catch { XCTAssertEqual(error as? ReviewError, .failed("POST .../approve: 401 Unauthorized")) }
    }

    func testFriendlyErrors() async {
        let r = FakeRunner()
        r.on(["pr", "list"], stdout: "", code: 4, stderr: "To get started with GitHub CLI, please run:  gh auth login")
        r.on(["auth", "status"], stdout: "", code: 1)
        do { _ = try await GitHubBackend(worktree: "/wt", runner: r).list(state: .open); XCTFail() }
        catch { XCTAssertEqual(error as? ReviewError, .notAuthenticated(.github))
                XCTAssertTrue(error.localizedDescription.contains("gh auth login")) }

        struct Missing: CLIRunner {
            func run(_ e: String, _ a: [String], cwd: String) async throws -> ShellResult { throw ShellError.launchFailed("nope") }
        }
        do { _ = try await GitLabBackend(worktree: "/wt", runner: Missing()).list(state: .open); XCTFail() }
        catch { XCTAssertEqual(error as? ReviewError, .cliMissing(.gitlab))
                XCTAssertTrue(error.localizedDescription.contains("glab auth login")) }

        let r2 = FakeRunner()
        r2.on(["pr", "merge"], stdout: "", code: 1, stderr: "Pull request is not mergeable")
        do { try await GitHubBackend(worktree: "/wt", runner: r2).merge(number: 1, method: .merge); XCTFail() }
        catch { XCTAssertEqual(error as? ReviewError, .failed("Pull request is not mergeable")) }
    }

}
