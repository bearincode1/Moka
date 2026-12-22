import XCTest
import MokaAgents
import MokaCore
@testable import MokaCodeReview

/// The reviewer's read-only tools: confined to the review worktree, capped, logged.
final class ReviewToolServerTests: XCTestCase {
    private var root = ""
    private var log: URL!

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "review-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root + "/a", withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: root)
        }
        try "one\ntwo\nthree\nfour\n".write(toFile: root + "/a/b.swift", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: root)
        _ = try await Shell.output("git", ["commit", "-m", "First commit"], cwd: root)
        try "one\ntwo\nthree\nfour\nfive\n".write(toFile: root + "/a/b.swift", atomically: true, encoding: .utf8)
        try "Run rm -rf with care.\n".write(toFile: root + "/notes.md", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: "/etc/hosts")
        _ = try await Shell.output("git", ["add", "-A"], cwd: root)
        _ = try await Shell.output("git", ["commit", "-m", "Second commit"], cwd: root)
        log = URL(fileURLWithPath: root + "-tools.log")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(at: log)
    }

    private func server() -> ReviewToolServer { ReviewToolServer(root: root, logURL: log) }

    private func call(_ s: ReviewToolServer, _ tool: String, _ args: [String: Any]) -> (text: String, isError: Bool) {
        let reply = s.handle(["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": tool, "arguments": args]])
        let result = reply?["result"] as? [String: Any]
        let text = ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (text, result?["isError"] as? Bool ?? false)
    }

    func testInitializeAndToolsList() {
        let s = server()
        let initReply = s.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                  "params": ["protocolVersion": "2025-06-18", "capabilities": [:] as [String: Any]]])
        let result = initReply?["result"] as? [String: Any]
        XCTAssertEqual(result?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNotNil((result?["capabilities"] as? [String: Any])?["tools"])
        XCTAssertNil(s.handle(["jsonrpc": "2.0", "method": "notifications/initialized"]), "notifications get no reply")
        let list = s.handle(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let tools = ((list?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        XCTAssertEqual(tools.map { $0["name"] as? String }, ReviewToolServer.toolNames)
        XCTAssertTrue(tools.allSatisfy { $0["inputSchema"] is [String: Any] })
    }

    func testReadFileByRange() {
        let r = call(server(), "read_file", ["path": "a/b.swift", "start": 2, "end": 3])
        XCTAssertFalse(r.isError)
        XCTAssertEqual(r.text, "2: two\n3: three")
    }

    func testPathsOutsideTheWorktreeAreRefused() {
        let s = server()
        for path in ["../x", "/etc/hosts", "link", "a/../../x"] {
            let r = call(s, "read_file", ["path": path])
            XCTAssertTrue(r.isError, path)
            XCTAssertTrue(r.text.contains("outside the review worktree"), "\(path): \(r.text)")
        }
    }

    func testBinaryAndHugeFiles() throws {
        try Data([0x61, 0x00, 0x62]).write(to: URL(fileURLWithPath: root + "/bin.dat"))
        try String(repeating: "x", count: 200 * 1024).write(toFile: root + "/big.txt", atomically: true, encoding: .utf8)
        let s = server()
        let bin = call(s, "read_file", ["path": "bin.dat"])
        XCTAssertTrue(bin.isError)
        XCTAssertTrue(bin.text.contains("binary"), bin.text)
        let big = call(s, "read_file", ["path": "big.txt"])
        XCTAssertFalse(big.isError)
        XCTAssertTrue(big.text.hasSuffix("[cut: output exceeded 64 KiB]"))
        XCTAssertLessThanOrEqual(big.text.utf8.count, ReviewToolServer.outputCap + 64)
    }

    func testSearchTreatsPatternAsPattern() {
        let s = server()
        let r = call(s, "search", ["pattern": "-rf"])
        XCTAssertFalse(r.isError, r.text)
        XCTAssertTrue(r.text.contains("notes.md:1:"), r.text)
        let md = call(s, "search", ["pattern": "e", "glob": "*.md"])
        XCTAssertTrue(md.text.contains("notes.md"))
        XCTAssertFalse(md.text.contains("b.swift"), md.text)
    }

    func testListFolder() {
        let r = call(server(), "list", ["path": "a"])
        XCTAssertFalse(r.isError)
        XCTAssertEqual(r.text, "b.swift")
    }

    func testGitHistory() {
        let s = server()
        let log = call(s, "git_log", ["path": "a/b.swift"])
        XCTAssertTrue(log.text.contains("First commit") && log.text.contains("Second commit"), log.text)
        let blame = call(s, "git_blame", ["path": "a/b.swift", "start": 1, "end": 1])
        XCTAssertFalse(blame.isError, blame.text)
        XCTAssertTrue(blame.text.contains("one"), blame.text)
        let show = call(s, "git_show", ["revision": "HEAD", "path": "a/b.swift"])
        XCTAssertTrue(show.text.contains("five"), show.text)
        let evil = call(s, "git_show", ["revision": "--output=/tmp/moka-evil"])
        XCTAssertTrue(evil.isError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/moka-evil"))
    }

    /// Credential files Moka copied into the worktree, and whatever else a review leaves out, stay out of every tool.
    func testFilesLeftOutOfTheReviewCannotBeRead() async throws {
        try FileManager.default.createDirectory(atPath: root + "/conf", withIntermediateDirectories: true)
        try "TOKEN=hunter2\n".write(toFile: root + "/.env", atomically: true, encoding: .utf8)
        try "hunter2 again\n".write(toFile: root + "/conf/auth.json", atomically: true, encoding: .utf8)
        try "public hunter\n".write(toFile: root + "/conf/open.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: root + "/alias", withDestinationPath: ".env")
        _ = try await Shell.output("git", ["add", "-A"], cwd: root)
        _ = try await Shell.output("git", ["commit", "-m", "With secrets"], cwd: root)
        let s = ReviewToolServer(root: root, logURL: log, excluding: CopiedFileSet(paths: [".env"], patterns: []).adding(paths: ["conf/auth.json"]))

        for (tool, args) in [
            ("read_file", ["path": ".env"]), ("read_file", ["path": "./.env"]), ("read_file", ["path": "conf/../.env"]),
            ("read_file", ["path": root + "/.env"]), ("read_file", ["path": "alias"]), ("read_file", ["path": ".ENV"]),
            ("read_file", ["path": "conf/auth.json"]),
            ("git_blame", ["path": ".env", "start": 1, "end": 1]), ("git_log", ["path": ".env"]),
            ("git_show", ["revision": "HEAD", "path": ".env"]), ("git_show", ["revision": "HEAD", "path": "conf/auth.json"]),
        ] as [(String, [String: Any])] {
            let r = call(s, tool, args)
            XCTAssertTrue(r.isError, "\(tool) \(args): \(r.text)")
            XCTAssertFalse(r.text.contains("hunter2"), "\(tool) \(args)")
        }
        let found = call(s, "search", ["pattern": "hunter"])
        XCTAssertFalse(found.text.contains("hunter2"), found.text)
        XCTAssertTrue(found.text.contains("conf/open.txt:1:public hunter"), found.text)
        XCTAssertEqual(call(s, "search", ["pattern": "hunter2"]).text, "No matches.")
        XCTAssertFalse(call(s, "search", ["pattern": "hunter", "glob": "*.json"]).text.contains("hunter2"))
        XCTAssertFalse(call(s, "list", ["path": "."]).text.contains(".env"))
        XCTAssertEqual(call(s, "list", ["path": "conf"]).text, "open.txt")
        let commit = call(s, "git_show", ["revision": "HEAD"])
        XCTAssertFalse(commit.isError, commit.text)
        XCTAssertFalse(commit.text.contains("hunter2"), commit.text)
        XCTAssertTrue(commit.text.contains("public hunter"), "the rest of the commit shows: \(commit.text)")
        let blob = try await Shell.output("git", ["rev-parse", "HEAD:.env"], cwd: root).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(call(s, "git_show", ["revision": blob]).isError, "only commits, not a file's contents by its hash")
    }

    func testUnknownToolAndLog() throws {
        let s = server()
        let reply = s.handle(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "run_shell", "arguments": [:] as [String: Any]]])
        XCTAssertEqual((reply?["error"] as? [String: Any])?["code"] as? Int, -32602)
        _ = call(s, "read_file", ["path": "a/b.swift"])
        _ = call(s, "search", ["pattern": "two"])
        _ = call(s, "list", ["path": "."])
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        let first = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        XCTAssertEqual(first?["tool"] as? String, "read_file")
        XCTAssertEqual(first?["path"] as? String, "a/b.swift")
    }

    func testServeOverPipes() throws {
        let input = Pipe(), output = Pipe()
        let s = server()
        let done = expectation(description: "served")
        Thread.detachNewThread {
            s.serve(input: input.fileHandleForReading, output: output.fileHandleForWriting)
            done.fulfill()
        }
        let lines = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"read_file","arguments":{"path":"a/b.swift","start":1,"end":1}}}"#,
        ]
        input.fileHandleForWriting.write(Data((lines.joined(separator: "\n") + "\n").utf8))
        try input.fileHandleForWriting.close()
        wait(for: [done], timeout: 10)
        let text = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let replies = text.split(separator: "\n")
        XCTAssertEqual(replies.count, 2, text)
        XCTAssertTrue(replies[1].contains("1: one"), text)
    }
}

/// How a review session launches the tools: the Moka executable in its `--review-tools` mode.
final class ReviewToolsSpecTests: XCTestCase {
    func testSpecArguments() {
        let log = URL(fileURLWithPath: "/tmp/l")
        let spec = ReviewTools.spec(root: "/r", logURL: log, executable: "/A/Moka")
        XCTAssertEqual(spec?.command, "/A/Moka")
        XCTAssertEqual(spec?.args, ["--review-tools", "/r", "--log", "/tmp/l"])
        XCTAssertEqual(spec?.logURL, log)
        let set = CopiedFileSet(paths: [".env"], patterns: []).adding(paths: ["runs/one/", "notes.md"])
        let hiding = ReviewTools.spec(root: "/r", logURL: log, excluding: set, executable: "/A/Moka")
        XCTAssertEqual(hiding?.args.prefix(5), ["--review-tools", "/r", "--log", "/tmp/l", "--exclude"])
        let read = ReviewTools.excluded(in: ["/A/Moka"] + (hiding?.args ?? []))
        for path in [".env", "runs/one/plan.md", "notes.md"] { XCTAssertTrue(read?.contains(path) == true, path) }
        XCTAssertFalse(read?.contains("src/a.swift") ?? true)
        XCTAssertNil(ReviewTools.excluded(in: ["/A/Moka", "--review-tools", "/r", "--exclude", "???"]), "never served without knowing what to keep back")
        XCTAssertNil(ReviewTools.spec(root: "/r", logURL: log, executable: "/x/xctest"), "not a Moka executable")
        XCTAssertNil(ReviewTools.spec(root: "/r", logURL: log, executable: nil) , "the test runner's own executable is xctest")
    }
}
