import Foundation

/// A finding exactly as the agent sent it, before validation.
public struct FindingCandidate: Hashable, Sendable {
    public var file: String
    public var line: Int
    public var title: String
    public var comment: String
    public var rationale: String
    public var nextAction: String
    public var severity: FindingSeverity
    public var category: FindingCategory
    public var confidence: Double?
    public var excerpt: String?

    public init(file: String, line: Int, title: String, comment: String, rationale: String, nextAction: String,
                severity: FindingSeverity, category: FindingCategory, confidence: Double? = nil, excerpt: String? = nil) {
        self.file = file; self.line = line; self.title = title; self.comment = comment; self.rationale = rationale
        self.nextAction = nextAction; self.severity = severity; self.category = category
        self.confidence = confidence; self.excerpt = excerpt
    }
}

/// Turns agent findings into anchored findings. A finding is anchored only when it points at a head-side line that
/// exists in the diff; anything else is kept but marked unanchored, and unanchored findings cannot be posted.
public enum ReviewAnchor {
    public static func isSafePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0")
            && !path.split(separator: "/", omittingEmptySubsequences: false)
                .contains { $0 == ".." || $0 == "." || $0.isEmpty || $0.lowercased() == ".git" }
    }

    public static func fingerprint(file: String, line: Int, title: String) -> String {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return "\(file.lowercased())|\(line)|\(normalized)"
    }

    public static func anchor(_ candidate: FindingCandidate, diff: ReviewDiff, worktree: String?) -> ReviewFinding {
        var finding = ReviewFinding(
            id: fingerprint(file: candidate.file, line: candidate.line, title: candidate.title),
            file: candidate.file, line: candidate.line, title: candidate.title, comment: candidate.comment,
            rationale: candidate.rationale, nextAction: candidate.nextAction, severity: candidate.severity,
            category: candidate.category, confidence: candidate.confidence, excerpt: candidate.excerpt,
            anchored: false)
        guard isSafePath(candidate.file), let file = diff.file(path: candidate.file) else { return finding }
        finding.file = file.path

        let rows = file.headLines
        let excerpt = candidate.excerpt.map { $0.components(separatedBy: "\n") } ?? []
        let source = worktree.flatMap { headLines(of: file.path, in: $0) }
        let lineExists = rows.contains { $0.newLine == candidate.line }

        if lineExists {
            // No excerpt, or no worktree to check against: trust the line number.
            guard !excerpt.isEmpty, let source else { finding.anchored = true; return finding }
            if matches(source: source, at: candidate.line, excerpt: excerpt) {
                finding.anchored = true
                return finding
            }
        }
        // Wrong or missing line: a unique excerpt in the head file may still place it on a changed line.
        if !excerpt.isEmpty, let source, let hit = uniqueMatch(source: source, excerpt: excerpt),
           rows.contains(where: { $0.newLine == hit }) {
            finding.line = hit
            finding.anchored = true
        }
        return finding
    }

    /// Keeps the first finding per fingerprint.
    public static func dedupe(_ findings: [ReviewFinding]) -> [ReviewFinding] {
        var seen = Set<String>()
        return findings.filter { seen.insert($0.id).inserted }
    }

    // MARK: Source checks

    /// 1-based lines of the head version of `path` inside `worktree`, or nil when it cannot be read safely.
    static func headLines(of path: String, in worktree: String) -> [String]? {
        guard isSafePath(path) else { return nil }
        let root = URL(fileURLWithPath: worktree).resolvingSymlinksInPath().standardizedFileURL
        let file = root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 1_000_000,
              let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    static func matches(source: [String], at line: Int, excerpt: [String]) -> Bool {
        guard line >= 1, excerpt.count >= 1, line - 1 + excerpt.count <= source.count else { return false }
        let actual = Array(source[(line - 1)..<(line - 1 + excerpt.count)])
        return equal(actual, excerpt) || equalWithoutIndent(actual, excerpt)
    }

    /// The 1-based end line of the only place `excerpt` occurs, or nil when it is absent or ambiguous.
    static func uniqueMatch(source: [String], excerpt: [String]) -> Int? {
        guard !excerpt.isEmpty, excerpt.count <= source.count else { return nil }
        func scan(_ equal: ([String], [String]) -> Bool) -> Int? {
            var hit: Int?
            for start in 0...(source.count - excerpt.count) where equal(Array(source[start..<(start + excerpt.count)]), excerpt) {
                if hit != nil { return nil }
                hit = start + excerpt.count
            }
            return hit
        }
        return scan(equal) ?? scan(equalWithoutIndent)
    }

    private static func equal(_ a: [String], _ b: [String]) -> Bool { a == b }

    private static func equalWithoutIndent(_ a: [String], _ b: [String]) -> Bool {
        guard a.count == b.count else { return false }
        func trimmed(_ s: String) -> Substring { s.drop(while: { $0 == " " || $0 == "\t" }) }
        return zip(a, b).allSatisfy { trimmed($0.0) == trimmed($0.1) }
    }
}
