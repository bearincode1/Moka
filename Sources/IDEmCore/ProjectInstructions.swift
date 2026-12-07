import Foundation

// MARK: - Native instruction files

/// The repository instruction files an agent reads on its own. `fallback` files count as read only when none of
/// `files` exists (Claude Code reads AGENTS.md only when there is no CLAUDE.md).
public struct NativeInstructions: Codable, Hashable, Sendable {
    public var files: [String]
    public var fallback: [String]

    public init(files: [String], fallback: [String] = []) {
        self.files = files
        self.fallback = fallback
    }

    /// What each built-in agent CLI reads natively (from its docs, 2026-12); nothing for any other profile.
    public static func builtIn(for profileID: String) -> NativeInstructions {
        switch profileID {
        case "claude": return NativeInstructions(files: ["CLAUDE.md", ".claude/CLAUDE.md"], fallback: ["AGENTS.md"])
        case "codex": return NativeInstructions(files: ["AGENTS.md"])
        case "copilot":
            return NativeInstructions(files: [".github/copilot-instructions.md", "AGENTS.md", "CLAUDE.md", "GEMINI.md"])
        case "gemini": return NativeInstructions(files: ["GEMINI.md"])
        case "opencode": return NativeInstructions(files: ["AGENTS.md"], fallback: ["CLAUDE.md"])
        default: return NativeInstructions(files: [])
        }
    }

    /// The files of `present` (paths relative to the root) the agent reads by itself.
    public func native(present: Set<String>) -> Set<String> {
        let primary = Set(files).intersection(present)
        return primary.isEmpty ? Set(fallback).intersection(present) : primary
    }
}

// MARK: - Steering files

public enum SteeringInclusion: Equatable, Sendable {
    case always
    case fileMatch([String])
}

public enum SteeringFileError: Error, Equatable, LocalizedError {
    case invalid(String)
    public var errorDescription: String? { if case .invalid(let m) = self { return m }; return nil }
}

/// One `.idem/steering/*.md` file: optional YAML-like front matter (`inclusion`, `fileMatchPattern`, `description`),
/// then the rule's Markdown body.
public struct SteeringFile: Equatable, Sendable {
    public var path: String
    public var inclusion: SteeringInclusion
    public var description: String?
    public var body: String

    public init(path: String, inclusion: SteeringInclusion, description: String? = nil, body: String) {
        self.path = path; self.inclusion = inclusion; self.description = description; self.body = body
    }

    public static func parse(path: String, text: String) throws -> SteeringFile {
        var t = text.replacingOccurrences(of: "\r\n", with: "\n")
        if t.hasPrefix("\u{FEFF}") { t.removeFirst() }
        var lines = t.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            return SteeringFile(path: path, inclusion: .always, body: t.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        lines.removeFirst()
        guard let end = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            throw SteeringFileError.invalid("\(path): the front matter is not closed with ---")
        }
        var values: [String: String] = [:]
        var lastKey: String?
        for line in lines[..<end] {
            let value = stripComment(line).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("-"), let key = lastKey {
                // A block-style list item under the last key: collect it into a `[...]` list.
                let item = value.dropFirst().trimmingCharacters(in: .whitespaces)
                let current = values[key] ?? ""
                let items = current.hasPrefix("[") ? String(current.dropFirst().dropLast()) : ""
                values[key] = "[" + (items.isEmpty ? item : items + ", " + item) + "]"
                continue
            }
            guard let colon = value.firstIndex(of: ":") else { continue }
            let key = value[..<colon].trimmingCharacters(in: .whitespaces)
            values[key] = value[value.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            lastKey = key
        }
        let body = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let description = values["description"].map(unquote).flatMap { $0.isEmpty ? nil : $0 }
        let inclusion: SteeringInclusion
        switch values["inclusion"].map(unquote) ?? "always" {
        case "always", "": inclusion = .always
        case "fileMatch":
            let patterns = values["fileMatchPattern"].map(patternList) ?? []
            guard !patterns.isEmpty else {
                throw SteeringFileError.invalid("\(path): fileMatch needs a fileMatchPattern")
            }
            inclusion = .fileMatch(patterns)
        case let other:
            throw SteeringFileError.invalid("\(path): unknown inclusion \"\(other)\" (use always or fileMatch)")
        }
        return SteeringFile(path: path, inclusion: inclusion, description: description, body: body)
    }

    private static func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        for q in ["\"", "'"] where t.count >= 2 && t.hasPrefix(q) && t.hasSuffix(q) {
            return String(t.dropFirst().dropLast())
        }
        return t
    }

    /// `line` without a YAML comment: a `#` at the start or after whitespace, outside quotes.
    private static func stripComment(_ line: String) -> String {
        var quote: Character?
        var previous: Character = " "
        for (i, c) in zip(line.indices, line) {
            if let q = quote { if c == q { quote = nil } }
            else if c == "\"" || c == "'" { quote = c }
            else if c == "#", previous.isWhitespace { return String(line[..<i]) }
            previous = c
        }
        return line
    }

    /// A quoted string, or a `[...]` list of quoted strings.
    private static func patternList(_ s: String) -> [String] {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("["), t.hasSuffix("]") else { return [unquote(t)].filter { !$0.isEmpty } }
        return t.dropFirst().dropLast().split(separator: ",").map { unquote(String($0)) }.filter { !$0.isEmpty }
    }
}

// MARK: - Glob

/// Path globs relative to a root, `/`-separated: `**` matches any number of segments, `*` any characters within a
/// segment, `?` one character.
public enum Glob {
    public static func matches(_ pattern: String, _ path: String) -> Bool {
        match(pattern.split(separator: "/").map(String.init)[...], path.split(separator: "/").map(String.init)[...])
    }

    private static func match(_ p: ArraySlice<String>, _ s: ArraySlice<String>) -> Bool {
        guard let head = p.first else { return s.isEmpty }
        if head == "**" {
            let rest = p.dropFirst()
            var tail = s
            while true {
                if match(rest, tail) { return true }
                guard !tail.isEmpty else { return false }
                tail = tail.dropFirst()
            }
        }
        guard let seg = s.first, segment(Array(head), Array(seg)) else { return false }
        return match(p.dropFirst(), s.dropFirst())
    }

    private static func segment(_ p: [Character], _ s: [Character]) -> Bool {
        var pi = 0, si = 0, star = -1, mark = 0
        while si < s.count {
            if pi < p.count, p[pi] == "?" || p[pi] == s[si] { pi += 1; si += 1 }
            else if pi < p.count, p[pi] == "*" { star = pi; mark = si; pi += 1 }
            else if star >= 0 { pi = star + 1; mark += 1; si = mark }
            else { return false }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

// MARK: - Scan and block

/// A bridged instruction file found at the project root.
public struct BridgedFile: Equatable, Sendable {
    public var path: String
    public var text: String
    public init(path: String, text: String) { self.path = path; self.text = text }
}

/// What a project root holds: its bridged instruction files, its steering files, and what could not be read.
public struct InstructionScan: Equatable, Sendable {
    public var bridged: [BridgedFile]
    public var steering: [SteeringFile]
    public var warnings: [String]
    public init(bridged: [BridgedFile] = [], steering: [SteeringFile] = [], warnings: [String] = []) {
        self.bridged = bridged; self.steering = steering; self.warnings = warnings
    }
}

/// The block one session gets: the text put before its first prompt, and the files inlined in it, in order.
public struct InjectedInstructions: Codable, Equatable, Sendable {
    public var text: String
    public var files: [String]
    public init(text: String, files: [String]) { self.text = text; self.files = files }
}

public enum ProjectInstructions {
    /// Root instruction files IDEm passes to agents that do not read them natively, in injection order.
    public static let bridgedFiles = ["AGENTS.md", "CLAUDE.md", ".claude/CLAUDE.md", "GEMINI.md",
                                      ".github/copilot-instructions.md"]
    public static let steeringDirectory = ".idem/steering"
    /// The whole block's limit in UTF-8 bytes.
    public static let cap = 32 * 1024

    static let header = "<project-instructions source=\"IDEm\">\nThese are this project's instructions. Follow them."
    static let footer = "</project-instructions>"
    static let pointerIntro = "Rules for specific files (read the file before working on matching files):"

    public static func scan(root: String) -> InstructionScan {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: root)
        var files: [String: String] = [:]
        var unreadable: [String] = []
        func read(_ rel: String) {
            let url = base.appendingPathComponent(rel)
            guard fm.fileExists(atPath: url.path) else { return }
            guard let data = fm.contents(atPath: url.path), let text = String(data: data, encoding: .utf8) else {
                unreadable.append("\(rel): could not be read as UTF-8 text")
                return
            }
            files[rel] = text
        }
        bridgedFiles.forEach(read)
        let dir = base.appendingPathComponent(steeringDirectory)
        for name in ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []) where isSteeringName(name) {
            read("\(steeringDirectory)/\(name)")
        }
        var result = scan(files: files)
        result.warnings = unreadable + result.warnings
        return result
    }

    /// The same scan over files already read (relative path → text), e.g. from a git revision. Other paths are ignored.
    public static func scan(files: [String: String]) -> InstructionScan {
        var result = InstructionScan()
        for path in bridgedFiles {
            if let text = files[path] { result.bridged.append(BridgedFile(path: path, text: text)) }
        }
        let prefix = steeringDirectory + "/"
        let steering = files.keys.filter { $0.hasPrefix(prefix) && isSteeringName(String($0.dropFirst(prefix.count))) }
        for rel in steering.sorted() {
            do { result.steering.append(try SteeringFile.parse(path: rel, text: files[rel] ?? "")) }
            catch { result.warnings.append(error.localizedDescription) }
        }
        return result
    }

    /// A steering file's name: a Markdown file directly in the steering folder.
    static func isSteeringName(_ name: String) -> Bool {
        !name.contains("/") && name.lowercased().hasSuffix(".md")
    }

    public static func block(_ scan: InstructionScan, native: NativeInstructions,
                             contextPaths: [String]) -> InjectedInstructions? {
        let nativePaths = native.native(present: Set(scan.bridged.map(\.path)))
        let nativeTexts = scan.bridged.filter { nativePaths.contains($0.path) }.map(\.text)
        var seen = Set(nativeTexts.map(trimmed))

        var candidates: [(path: String, body: String)] = []
        func offer(_ path: String, _ body: String) {
            let t = trimmed(body)
            guard !t.isEmpty, !seen.contains(t) else { return }
            seen.insert(t)
            candidates.append((path, t))
        }
        var covered = nativePaths
        for file in scan.bridged where !nativePaths.contains(file.path) {
            defer { covered.insert(file.path) }
            if nativeTexts.contains(where: { imports($0, file.path) }) { continue }
            // A shim that only imports files the agent reads or already gets adds nothing.
            if onlyImports(file.text, covered) { continue }
            offer(file.path, file.text)
        }
        var pointers: [String] = []
        for file in scan.steering { if case .always = file.inclusion { offer(file.path, file.body) } }
        for file in scan.steering {
            guard case .fileMatch(let patterns) = file.inclusion else { continue }
            if contextPaths.contains(where: { p in patterns.contains { Glob.matches($0, p) } }) {
                offer(file.path, file.body)
            } else {
                let list = patterns.map { "`\($0)`" }.joined(separator: ", ")
                pointers.append("- \(list) → \(file.path)" + (file.description.map { " (\($0))" } ?? ""))
            }
        }

        var included: [(path: String, body: String)] = []
        var tooLong: [String] = []
        for candidate in candidates {
            let attempt = render(included + [candidate], tooLong: tooLong, pointers: pointers)
            if attempt.utf8.count <= cap { included.append(candidate) }
            else { tooLong.append("- \(candidate.path) — not included: too long, read it if relevant") }
        }
        guard !included.isEmpty || !tooLong.isEmpty || !pointers.isEmpty else { return nil }
        return InjectedInstructions(text: render(included, tooLong: tooLong, pointers: pointers),
                                    files: included.map(\.path))
    }

    static func render(_ sections: [(path: String, body: String)], tooLong: [String], pointers: [String]) -> String {
        var text = header
        for s in sections { text += "\n\n## \(s.path)\n\(s.body)" }
        if !tooLong.isEmpty { text += "\n\n" + tooLong.joined(separator: "\n") }
        if !pointers.isEmpty { text += "\n\n\(pointerIntro)\n" + pointers.joined(separator: "\n") }
        return text + "\n" + footer
    }

    private static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Whether `text` holds nothing but `@path` / `@./path` imports of `paths`.
    static func onlyImports(_ text: String, _ paths: Set<String>) -> Bool {
        let tokens = text.split(whereSeparator: { $0.isWhitespace })
        return !tokens.isEmpty && tokens.allSatisfy { t in
            guard t.hasPrefix("@") else { return false }
            let path = t.dropFirst().hasPrefix("./") ? String(t.dropFirst(3)) : String(t.dropFirst())
            return paths.contains(path)
        }
    }

    /// Whether `text` imports `path` the way Claude Code does: an `@path` or `@./path` token.
    static func imports(_ text: String, _ path: String) -> Bool {
        let tokens = text.split(whereSeparator: { $0.isWhitespace })
        return tokens.contains { $0 == "@\(path)" || $0 == "@./\(path)" }
    }
}
