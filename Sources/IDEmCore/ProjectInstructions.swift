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
        for line in lines[..<end] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            values[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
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
