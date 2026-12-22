import Foundation
import MokaAgents
import MokaCore
import MokaGit

/// The reviewer's tools, served over MCP (newline-delimited JSON-RPC on stdio): read, search, list and git history,
/// all read-only, confined to the review worktree and blind to the files the review leaves out. Every call is logged (tool and path, never the output) so the
/// engine knows whether the reviewer actually read the repository.
public final class ReviewToolServer: @unchecked Sendable {
    public static let toolNames = ["read_file", "search", "list", "git_log", "git_blame", "git_show"]
    /// The most UTF-8 bytes one result returns.
    public static let outputCap = 64 * 1024
    static let cutMarker = "\n[cut: output exceeded 64 KiB]"
    static let outsideMessage = "That path is outside the review worktree."
    static let leftOutMessage = "That file is left out of the review."

    private let root: String
    private let access: ReviewFileAccess
    private let logURL: URL?
    private let git: String

    public init(root: String, logURL: URL?, excluding: CopiedFileSet = .none) {
        self.root = root
        self.access = ReviewFileAccess(root: root, excluding: excluding)
        self.logURL = logURL
        self.git = Shell.which("git") ?? "/usr/bin/git"
    }

    // MARK: JSON-RPC

    /// The reply to one message; nil for a notification.
    public func handle(_ message: [String: Any]) -> [String: Any]? {
        guard let id = message["id"] else { return nil }
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let version = params["protocolVersion"] as? String ?? "2025-06-18"
            return reply(id, ["protocolVersion": version, "capabilities": ["tools": [String: Any]()],
                              "serverInfo": ["name": "moka-review", "version": "1"]])
        case "ping":
            return reply(id, [String: Any]())
        case "tools/list":
            return reply(id, ["tools": Self.toolDefinitions])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            guard Self.toolNames.contains(name) else { return error(id, -32602, "Unknown tool: \(name)") }
            let args = params["arguments"] as? [String: Any] ?? [:]
            record(name, path: args["path"] as? String)
            let result = call(name, args)
            return reply(id, ["content": [["type": "text", "text": Self.capped(result.text)]], "isError": result.isError])
        default:
            return error(id, -32601, "Method not found: \(method)")
        }
    }

    /// Answers newline-delimited requests from `input` on `output` until `input` closes.
    public func serve(input: FileHandle, output: FileHandle) {
        var pending = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                guard !line.isEmpty,
                      let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let answer = handle(message),
                      let data = try? JSONSerialization.data(withJSONObject: answer) else { continue }
                output.write(data + Data([0x0A]))
            }
        }
    }

    private func reply(_ id: Any, _ result: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }
    private func error(_ id: Any, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private func record(_ tool: String, path: String?) {
        guard let logURL else { return }
        var entry: [String: Any] = ["tool": tool]
        if let path { entry["path"] = path }
        guard let data = try? JSONSerialization.data(withJSONObject: entry) else { return }
        let line = data + Data([0x0A])
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: logURL)
        }
    }

    // MARK: Tools

    private struct Result { var text: String; var isError: Bool }
    private func ok(_ text: String) -> Result { Result(text: text, isError: false) }
    private func fail(_ text: String) -> Result { Result(text: text, isError: true) }

    private func call(_ name: String, _ a: [String: Any]) -> Result {
        switch name {
        case "read_file": return readFile(a)
        case "search": return search(a)
        case "list": return list(a)
        case "git_log": return gitLog(a)
        case "git_blame": return gitBlame(a)
        default: return gitShow(a)
        }
    }

    private func readFile(_ a: [String: Any]) -> Result {
        guard let rel = a["path"] as? String else { return fail("read_file needs a path.") }
        let path: String
        switch access.place(rel) {
        case .inside(let p): path = p
        case .outside: return fail(Self.outsideMessage)
        case .leftOut: return fail(Self.leftOutMessage)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return fail("No such file: \(rel)") }
        if isDir.boolValue { return fail("\(rel) is a folder; use list.") }
        guard let data = FileManager.default.contents(atPath: path) else { return fail("Could not read \(rel).") }
        if data.prefix(8192).contains(0) { return fail("\(rel) is a binary file.") }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        let count = lines.last == "" ? lines.count - 1 : lines.count
        let start = max(1, Self.int(a["start"]) ?? 1)
        let end = min(count, Self.int(a["end"]) ?? count)
        guard start <= end else { return ok("") }
        return ok((start...end).map { "\($0): \(lines[$0 - 1])" }.joined(separator: "\n"))
    }

    private func search(_ a: [String: Any]) -> Result {
        guard let pattern = a["pattern"] as? String, !pattern.isEmpty else { return fail("search needs a pattern.") }
        var args = ["grep", "-n", "-z", "-I", "--untracked", "--max-count=50", "-E", "-e", pattern, "--"]
        if let glob = a["glob"] as? String, !glob.isEmpty {
            guard !glob.hasPrefix("/"), !glob.contains("..") else { return fail(Self.outsideMessage) }
            args.append(glob)
        }
        let r = runGit(args)
        guard r.status <= 1, r.status >= 0 else { return fail(r.err.isEmpty ? "search failed." : r.err) }
        // `-z` ends each name with a zero byte (and the line number too, in newer versions), so a name with a colon in
        // it is still read whole.
        let found = TextLines.split(r.out).compactMap { line -> String? in
            guard let end = line.utf8.firstIndex(of: 0) else { return nil }
            let name = String(line[..<end])
            guard !access.excluding.contains(name) else { return nil }
            return name + ":" + line[line.utf8.index(after: end)...].replacingOccurrences(of: "\0", with: ":")
        }
        return ok(found.isEmpty ? "No matches." : found.joined(separator: "\n"))
    }

    private func list(_ a: [String: Any]) -> Result {
        let rel = a["path"] as? String ?? "."
        let path: String
        switch access.place(rel) {
        case .inside(let p): path = p
        case .outside: return fail(Self.outsideMessage)
        case .leftOut: return fail(Self.leftOutMessage)
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return fail("No such folder: \(rel)") }
        let entries = names.filter { $0 != ".git" && access.place(path + "/" + $0) != .leftOut }.sorted().map { name -> String in
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: path + "/" + name, isDirectory: &isDir)
            return isDir.boolValue ? name + "/" : name
        }
        return ok(entries.joined(separator: "\n"))
    }

    private func gitLog(_ a: [String: Any]) -> Result {
        let limit = min(50, max(1, Self.int(a["limit"]) ?? 20))
        var args = ["log", "--no-color", "--format=%h %ad %an %s", "--date=short", "-n", String(limit), "--"]
        if let rel = a["path"] as? String {
            if let refused = refusal(rel) { return refused }
            args.append(rel)
        }
        return gitResult(args)
    }

    private func gitBlame(_ a: [String: Any]) -> Result {
        guard let rel = a["path"] as? String else { return fail("git_blame needs a path.") }
        if let refused = refusal(rel) { return refused }
        let start = max(1, Self.int(a["start"]) ?? 1)
        let end = max(start, Self.int(a["end"]) ?? start)
        return gitResult(["blame", "--date=short", "-L", "\(start),\(end)", "--", rel])
    }

    private func gitShow(_ a: [String: Any]) -> Result {
        guard let rev = a["revision"] as? String, Self.isRevision(rev) else {
            return fail("git_show needs a revision such as a commit hash, HEAD~1 or a branch name.")
        }
        // A file's own hash is refused: it would show the file whatever its name.
        func resolve(_ kind: String) -> String? {
            let r = runGit(["rev-parse", "--verify", "--quiet", "\(rev)^{\(kind)}"])
            return r.status == 0 && !r.out.isEmpty ? r.out : nil
        }
        if let rel = a["path"] as? String {
            guard !rel.hasPrefix("/") else { return fail(Self.outsideMessage) }
            if let refused = refusal(rel) { return refused }
            guard let tree = resolve("tree") else { return fail("There is no revision \(rev).") }
            return gitResult(["show", "--no-color", "\(tree):\(Self.normalized(rel))"])
        }
        guard let commit = resolve("commit") else { return fail("There is no commit \(rev).") }
        let changed = runGit(["show", "--format=", "--name-only", "--no-renames", "-m", "-z", commit])
        guard changed.status == 0 else { return fail(changed.err.isEmpty ? "git show failed." : changed.err) }
        let hidden = Set(changed.out.split(separator: "\0").map(String.init).filter(access.excluding.contains)).sorted()
        return gitResult(["show", "--no-color", "--no-ext-diff", "--no-textconv", "--stat", "--patch", commit, "--", ":(top)"]
                         + hidden.map { ":(top,exclude,literal)\($0)" })
    }

    private func gitResult(_ args: [String]) -> Result {
        let r = runGit(args)
        return r.status == 0 ? ok(r.out) : fail(r.err.isEmpty ? "git \(args[0]) failed." : r.err)
    }

    // MARK: Helpers

    /// Why `rel` may not be looked at, nil when it may.
    private func refusal(_ rel: String) -> Result? {
        switch access.place(rel) {
        case .inside: return nil
        case .outside: return fail(Self.outsideMessage)
        case .leftOut: return fail(Self.leftOutMessage)
        }
    }

    private static func normalized(_ rel: String) -> String {
        URL(fileURLWithPath: "/" + rel).standardizedFileURL.path.dropFirst().description
    }

    static func isRevision(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("-") && s.range(of: #"^[0-9A-Za-z._/~^-]+$"#, options: .regularExpression) != nil
    }

    private static func int(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let d = v as? Double { return Int(d) }
        if let s = v as? String { return Int(s) }
        return nil
    }

    static func capped(_ text: String) -> String {
        guard text.utf8.count > outputCap else { return text }
        var cut = Substring(text)
        while cut.utf8.count > outputCap { cut = cut.dropLast(max(1, (cut.utf8.count - outputCap) / 2)) }
        return String(cut) + cutMarker
    }

    private func runGit(_ args: [String]) -> (status: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: git)
        p.arguments = ["--no-pager", "-c", "core.quotePath=false"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: root)
        var env = ProcessInfo.processInfo.environment
        env["GIT_PAGER"] = "cat"; env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_OPTIONAL_LOCKS"] = "0"
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "", error.localizedDescription) }
        // Both pipes at once: git waits when either is full.
        let warnings = DispatchGroup()
        nonisolated(unsafe) var errData = Data()
        warnings.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); warnings.leave() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        warnings.wait()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return (p.terminationStatus, text.hasSuffix("\n") ? String(text.dropLast()) : text,
                String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static let toolDefinitions: [[String: Any]] = {
        func schema(_ props: [String: [String: Any]], _ required: [String]) -> [String: Any] {
            ["type": "object", "properties": props, "required": required]
        }
        let str: [String: Any] = ["type": "string"], int: [String: Any] = ["type": "integer"]
        return [
            ["name": "read_file", "description": "Read a file of the repository under review, optionally a line range (1-based, inclusive). Lines are numbered.",
             "inputSchema": schema(["path": str, "start": int, "end": int], ["path"])],
            ["name": "search", "description": "Search the repository with an extended regular expression; optional glob limits the files (e.g. *.swift). Returns path:line:text.",
             "inputSchema": schema(["pattern": str, "glob": str], ["pattern"])],
            ["name": "list", "description": "List a folder of the repository (folders end with /).",
             "inputSchema": schema(["path": str], [])],
            ["name": "git_log", "description": "Recent commits, of the repository or of one path: hash, date, author, subject.",
             "inputSchema": schema(["path": str, "limit": int], [])],
            ["name": "git_blame", "description": "Which commit last changed each line in a range of a file.",
             "inputSchema": schema(["path": str, "start": int, "end": int], ["path", "start"])],
            ["name": "git_show", "description": "A commit (message and patch), or a file as it was at a revision when path is given.",
             "inputSchema": schema(["revision": str, "path": str], ["revision"])],
        ]
    }()
}
