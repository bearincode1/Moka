import Foundation

/// A Claude Code CLI session found under `~/.claude/projects` that did not run inside IDEm.
public struct ExternalSession: Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var cwd: String
    public var branch: String?
    public var lastActivity: Date
    public var messageCount: Int
    public var path: String
    var mtime: Date
    var size: Int

    public init(id: String, title: String, cwd: String, branch: String?, lastActivity: Date, messageCount: Int, path: String,
                mtime: Date = Date(timeIntervalSince1970: 0), size: Int = 0) {
        self.id = id; self.title = title; self.cwd = cwd; self.branch = branch; self.lastActivity = lastActivity
        self.messageCount = messageCount; self.path = path; self.mtime = mtime; self.size = size
    }
}

/// Finds Claude Code session files for a project and its worktrees, reads lightweight summaries and
/// converts a file into transcript events. Parsing is lazy (head and tail of each file only) and defensive.
public final class ExternalSessionScanner: @unchecked Sendable {
    public static var defaultBaseDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects", isDirectory: true)
    }

    static let sampleBytes = 64 * 1024
    static let countLimit = 8 * 1024 * 1024

    private let base: URL
    private let lock = NSLock()
    private var cache: [String: ExternalSession] = [:]   // by file path; valid while mtime and size match

    public init(baseDirectory: URL = ExternalSessionScanner.defaultBaseDirectory) { base = baseDirectory }

    /// Claude Code names a project folder after its absolute path with every non-alphanumeric character replaced by `-`.
    public static func encode(_ path: String) -> String {
        String(path.unicodeScalars.map { s in
            (s.isASCII && (CharacterSet.alphanumerics.contains(s))) ? Character(s) : "-"
        })
    }

    static func isInside(_ path: String, root: String) -> Bool {
        let r = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
        return path == r || path.hasPrefix(r + "/")
    }

    /// Sessions of the project root and every given worktree path, newest first.
    public func scan(projectRoot: String, worktrees: [String] = []) -> [ExternalSession] {
        var roots: [String] = []
        for p in [projectRoot] + worktrees {
            for v in [p, (p as NSString).resolvingSymlinksInPath] where !v.isEmpty && !roots.contains(v) { roots.append(v) }
        }
        let encoded = Dictionary(roots.map { (Self.encode($0), $0) }, uniquingKeysWith: { a, _ in a })
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return [] }
        var found: [String: ExternalSession] = [:]
        var live = Set<String>()
        for dir in dirs {
            let name = dir.lastPathComponent
            let exact = encoded[name] != nil
            // Sub-folders of the root encode to a longer name; only a recorded cwd can tell them from a sibling project.
            let maybe = !exact && encoded.keys.contains { name.hasPrefix($0 + "-") }
            guard exact || maybe else { continue }
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
            for f in files where f.pathExtension == "jsonl" {
                guard let s = summary(of: f) else { continue }
                if !exact, !roots.contains(where: { Self.isInside(s.cwd, root: $0) }) { continue }
                live.insert(f.path)
                if let old = found[s.id], old.lastActivity >= s.lastActivity { continue }
                found[s.id] = s
            }
        }
        lock.lock(); cache = cache.filter { live.contains($0.key) || !$0.key.hasPrefix(base.path) }; lock.unlock()
        return found.values.sorted { $0.lastActivity > $1.lastActivity }
    }

    // MARK: Summary

    func summary(of url: URL) -> ExternalSession? {
        let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = attrs?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
        let size = attrs?.fileSize ?? 0
        lock.lock()
        if let c = cache[url.path], c.mtime == mtime, c.size == size { lock.unlock(); return c }
        lock.unlock()
        guard size > 0, let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let n = Self.sampleBytes
        guard let headData = try? h.read(upToCount: n) else { return nil }
        var tailData = Data()
        if size > n * 2 {
            try? h.seek(toOffset: UInt64(size - n))
            tailData = (try? h.read(upToCount: n)) ?? Data()
        }
        let head = Self.lines(headData, dropFirst: false, dropLast: size > n)
        let tail = tailData.isEmpty ? [] : Self.lines(tailData, dropFirst: true, dropLast: false)
        let records = (head + tail).compactMap(Self.parse)

        var title: String?
        var firstPrompt: String?
        var cwd: String?
        var branch: String?
        var sessionID: String?
        var last: Date?
        for r in records {
            if title == nil, r["type"] as? String == "summary", let s = (r["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { title = s }
            if r["isSidechain"] as? Bool == true { continue }
            if sessionID == nil, let s = r["sessionId"] as? String { sessionID = s }
            if cwd == nil, let c = r["cwd"] as? String, !c.isEmpty { cwd = c }
            if let b = r["gitBranch"] as? String, !b.isEmpty, b != "HEAD" { branch = b }
            if let t = (r["timestamp"] as? String).flatMap(Self.date), last.map({ t > $0 }) ?? true { last = t }
            if firstPrompt == nil, r["type"] as? String == "user", r["isMeta"] as? Bool != true,
               let t = Self.userText(r), let line = Self.promptLine(t) { firstPrompt = line }
        }
        let id = url.deletingPathExtension().lastPathComponent
        guard cwd != nil || title != nil || firstPrompt != nil else { return nil }   // nothing recognisable
        var count = 0
        if size <= Self.countLimit, let all = try? Data(contentsOf: url, options: .mappedIfSafe) {
            count = Self.countMessages(all)
        } else {
            let sample = Self.countMessages(headData)
            count = Int(Double(sample) * Double(size) / Double(max(1, headData.count)))
        }
        let s = ExternalSession(id: sessionID ?? id, title: Self.clip(title ?? firstPrompt ?? "Untitled session"), cwd: cwd ?? "",
                                branch: branch, lastActivity: last ?? mtime, messageCount: count, path: url.path, mtime: mtime, size: size)
        lock.lock(); cache[url.path] = s; lock.unlock()
        return s
    }

    static func clip(_ s: String, limit: Int = 80) -> String {
        let one = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
        let t = one.trimmingCharacters(in: .whitespaces)
        return t.count > limit ? String(t.prefix(limit - 1)) + "…" : t
    }

    private static func promptLine(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.hasPrefix("<") , !t.hasPrefix("Caveat:") else { return nil }   // hook / command envelopes
        return clip(t)
    }

    private static func countMessages(_ data: Data) -> Int {
        var n = 0
        let pats = ["\"type\":\"user\"", "\"type\":\"assistant\"", "\"type\": \"user\"", "\"type\": \"assistant\""].map { Data($0.utf8) }
        for line in data.split(separator: UInt8(ascii: "\n")) where pats.contains(where: { line.range(of: $0) != nil }) { n += 1 }
        return n
    }

    private static func lines(_ data: Data, dropFirst: Bool, dropLast: Bool) -> [Data] {
        var parts = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true).map { Data($0) }
        if dropFirst, !parts.isEmpty { parts.removeFirst() }
        if dropLast, !parts.isEmpty { parts.removeLast() }
        return parts
    }

    private static func parse(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    private static let isoFrac: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    private static let iso = ISO8601DateFormatter()
    static func date(_ s: String) -> Date? { isoFrac.date(from: s) ?? iso.date(from: s) }

    private static func userText(_ r: [String: Any]) -> String? {
        guard let m = r["message"] as? [String: Any] else { return nil }
        if let s = m["content"] as? String { return s }
        let texts = (m["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    // MARK: Conversion

    /// Transcript events for one session file; malformed lines are skipped.
    public func events(for session: ExternalSession) -> [TranscriptEvent] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: session.path), options: .mappedIfSafe) else { return [] }
        return Self.events(from: data)
    }

    static func events(from data: Data) -> [TranscriptEvent] {
        var out: [TranscriptEvent] = []
        var lastWasAgentText = false
        var diffTools = Set<String>()
        func agent(_ text: String) {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            out.append(.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": (lastWasAgentText ? "\n\n" : "") + t]]))
            lastWasAgentText = true
        }
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            guard let r = parse(Data(line)), r["isSidechain"] as? Bool != true, r["isMeta"] as? Bool != true,
                  let type = r["type"] as? String, let msg = r["message"] as? [String: Any] else { continue }
            let blocks: [[String: Any]]
            if let s = msg["content"] as? String { blocks = [["type": "text", "text": s]] } else { blocks = msg["content"] as? [[String: Any]] ?? [] }
            if type == "assistant" {
                for b in blocks {
                    switch b["type"] as? String {
                    case "text": agent(b["text"] as? String ?? "")
                    case "tool_use":
                        guard let id = b["id"] as? String else { continue }
                        let name = b["name"] as? String ?? "Tool"
                        let input = b["input"] as? [String: Any] ?? [:]
                        var u: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": id, "title": toolTitle(name, input),
                                                "kind": toolKind(name), "status": "completed"]
                        if let p = (input["file_path"] as? String) ?? (input["notebook_path"] as? String) { u["locations"] = [["path": p]] }
                        if let d = toolDiff(name, input) { u["content"] = [d]; diffTools.insert(id) }
                        out.append(.update(u))
                        lastWasAgentText = false
                    default: break
                    }
                }
            } else if type == "user" {
                var texts: [String] = []
                for b in blocks {
                    switch b["type"] as? String {
                    case "text": if let t = b["text"] as? String { texts.append(t) }
                    case "tool_result":
                        guard let id = b["tool_use_id"] as? String else { continue }
                        let failed = b["is_error"] as? Bool == true
                        var u: [String: Any] = ["toolCallId": id, "sessionUpdate": "tool_call_update", "status": failed ? "failed" : "completed"]
                        let text = resultText(b["content"])
                        if !text.isEmpty, failed || !diffTools.contains(id) {
                            u["content"] = [["type": "content", "content": ["type": "text", "text": text]]]
                        }
                        out.append(.update(u))
                    default: break
                    }
                }
                let text = texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, promptLine(text) != nil { out.append(.user(text: text, attachments: [])); lastWasAgentText = false }
            }
        }
        return out
    }

    private static func resultText(_ c: Any?) -> String {
        var s: String
        if let str = c as? String { s = str } else {
            s = (c as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        }
        if s.count > 4000 { s = String(s.prefix(4000)) + "\n…" }
        return s
    }

    static func toolKind(_ name: String) -> String {
        switch name {
        case "Read": return "read"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "edit"
        case "Bash", "BashOutput", "KillShell": return "execute"
        case "Grep", "Glob": return "search"
        case "WebFetch", "WebSearch": return "fetch"
        default: return "other"
        }
    }

    static func toolTitle(_ name: String, _ i: [String: Any]) -> String {
        func s(_ k: String) -> String? { (i[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let detail: String?
        switch name {
        case "Bash": detail = s("command").map { clip($0, limit: 120) } ?? s("description")
        case "Read", "Edit", "MultiEdit", "Write": detail = s("file_path")
        case "NotebookEdit": detail = s("notebook_path")
        case "Grep", "Glob": detail = s("pattern")
        case "WebFetch": detail = s("url")
        case "WebSearch": detail = s("query")
        case "Task", "Agent": detail = s("description")
        default: detail = s("description") ?? s("command") ?? s("file_path") ?? s("path") ?? s("query")
        }
        guard let d = detail else { return name }
        return name == "Bash" ? d : "\(name) \(d)"
    }

    private static func toolDiff(_ name: String, _ i: [String: Any]) -> [String: Any]? {
        guard let p = i["file_path"] as? String else { return nil }
        switch name {
        case "Edit":
            guard let new = i["new_string"] as? String else { return nil }
            return ["type": "diff", "path": p, "oldText": i["old_string"] as? String ?? "", "newText": new]
        case "Write":
            guard let new = i["content"] as? String else { return nil }
            return ["type": "diff", "path": p, "newText": new]
        default: return nil
        }
    }
}
