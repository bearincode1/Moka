import Foundation
import IDEmCore
import IDEmTasks

/// One document a run produced (proposal, design, tasks…), as text.
public struct PRArtifact: Sendable, Equatable {
    public var name: String
    public var text: String
    public init(name: String, text: String) { self.name = name; self.text = text }
}

/// What IDEm knows about a session or run when its pull/merge request is opened: the material its description is
/// written from. Every part is optional; plain sessions have messages, runs have artifacts and checks.
public struct PRContext: Sendable, Equatable {
    /// The original request: a run's request input, or a session's first message.
    public var request: String?
    public var task: TaskOrigin?
    public var artifacts: [PRArtifact] = []
    /// What was checked: review verdicts with their pass, command results ("run-tests: passed").
    public var checks: [String] = []
    /// A plain session's messages from the user.
    public var userMessages: [String] = []
    public var lastAgentMessage: String?
    /// `git diff --stat` of the change.
    public var diffStat: String?
    public var files: [String] = []
    /// The spec folder the change carries (`openspec/changes/<id>`), when there is one.
    public var specFolder: String?
    /// The agent that did the work (for the signature line).
    public var agentName: String

    public init(request: String? = nil, task: TaskOrigin? = nil, agentName: String) {
        self.request = request; self.task = task; self.agentName = agentName
    }
}

/// The repository's own pull/merge request template, which the description fills when there is one.
public enum PRTemplate {
    /// Looked up in this order; the first that exists wins.
    public static let paths = [".github/pull_request_template.md", ".github/PULL_REQUEST_TEMPLATE.md",
                               "docs/pull_request_template.md", ".gitlab/merge_request_templates/Default.md"]

    public static func find(in worktree: String) -> String? {
        for p in paths {
            let full = (worktree as NSString).appendingPathComponent(p)
            if let text = try? String(contentsOfFile: full, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        return nil
    }
}

/// Builds the writer's prompt, reads its reply, and assembles the plain outline used without an agent.
public enum PRDescription {
    public static let outline = ["## Summary", "## Why", "## What changed", "## How it was checked", "## Notes for reviewers",
                                 "## Left out / follow-ups"]
    static let artifactLimit = 8_000
    static let messagesLimit = 4_000
    static let messageLimit = 4_000
    static let fileLimit = 200

    public static func signature(_ agent: String) -> String { "Created with IDEm agent session (\(agent))" }

    /// `text` cut to `limit` characters, marked when cut.
    static func cap(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "… (cut)" : text
    }

    static func cappedFiles(_ files: [String]) -> [String] {
        files.count > fileLimit ? Array(files.prefix(fileLimit)) + ["… and \(files.count - fileLimit) more (cut)"] : files
    }

    /// The writer's prompt: the material, then what to write and in which form.
    public static func prompt(_ c: PRContext, template: String?) -> String {
        var parts: [String] = []
        parts.append("""
        Write the title and description of a pull request for the change in this repository. Use only the material \
        below; you may read files in the repository to confirm a detail, but invent nothing, change no files and run \
        nothing that modifies the repository. Keep it short and concrete: what changed and why, for a reviewer.
        """)
        if let r = c.request, !r.isEmpty { parts.append("## Original request\n" + cap(r, messageLimit)) }
        if let t = c.task {
            parts.append("## Task\n\(t.key): \(t.title)" + (t.url.map { "\n\($0.absoluteString)" } ?? ""))
        }
        for a in c.artifacts { parts.append("## Artifact: \(a.name)\n" + cap(a.text, artifactLimit)) }
        if let s = c.specFolder { parts.append("## Spec folder\n\(s)") }
        if !c.checks.isEmpty { parts.append("## What was checked\n" + c.checks.map { "- " + $0 }.joined(separator: "\n")) }
        if !c.userMessages.isEmpty {
            parts.append("## The user's messages\n" + cap(c.userMessages.map { "- " + $0 }.joined(separator: "\n"), messagesLimit))
        }
        if let m = c.lastAgentMessage, !m.isEmpty { parts.append("## The agent's last message\n" + cap(m, messageLimit)) }
        if let d = c.diffStat, !d.isEmpty { parts.append("## Diff summary\n" + d) }
        if !c.files.isEmpty { parts.append("## Changed files\n" + cappedFiles(c.files).joined(separator: "\n")) }
        if let template {
            parts.append("""
            ## What to write
            Fill in this template, the repository's own. Keep its headings, order and checkboxes (tick only what the \
            material shows was done) and drop its HTML comments:

            \(template)
            """)
        } else {
            parts.append("""
            ## What to write
            Use these sections, in this order, and leave out a section you have nothing for (except Summary and What \
            changed):
            \(outline.joined(separator: "\n"))
            Group What changed by area with the key files; mention the spec folder when there is one. Under How it was \
            checked, list the tests, validations and review passes, and what the first review asked for.
            """)
        }
        parts.append("""
        ## Reply format
        Reply with exactly this and nothing else:
        TITLE: <one-line title, under 72 characters>
        ---
        <the description in Markdown>
        """)
        return parts.joined(separator: "\n\n")
    }

    /// The title and body from the writer's reply; lenient about a missing `TITLE:` line, a heading marker and a
    /// Markdown fence around the body. nil for an empty reply.
    public static func parse(_ reply: String) -> (title: String, body: String)? {
        var lines = fromTitle(reply).components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        guard let first = lines.first else { return nil }
        var title = first.trimmingCharacters(in: .whitespaces)
        if title.uppercased().hasPrefix("TITLE:") { title = String(title.dropFirst(6)) }
        while title.hasPrefix("#") { title.removeFirst() }
        title = title.trimmingCharacters(in: .whitespaces)
        lines.removeFirst()
        if let sep = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
           lines[sep].trimmingCharacters(in: .whitespaces) == "---" {
            lines.removeSubrange(0...sep)
        }
        var body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```") {
            var b = body.components(separatedBy: "\n")
            b.removeFirst()
            if let last = b.last, last.trimmingCharacters(in: .whitespaces) == "```" { b.removeLast() }
            body = b.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A fence opened before the `TITLE:` line (around the whole reply) leaves its closing line behind.
        var bodyLines = body.components(separatedBy: "\n")
        if bodyLines.filter({ $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }).count % 2 == 1,
           bodyLines.last?.trimmingCharacters(in: .whitespaces) == "```" {
            bodyLines.removeLast()
            body = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !title.isEmpty else { return nil }
        return (title, body)
    }

    /// The reply from its first `TITLE:` on, dropping what the agent said before it (narration between tool calls, a
    /// preamble, an opening fence): the first one starting a line, else the first anywhere; the whole reply without one.
    static func fromTitle(_ reply: String) -> String {
        var start: String.Index?
        var searchFrom = reply.startIndex
        while let r = reply.range(of: "TITLE:", options: .caseInsensitive, range: searchFrom..<reply.endIndex) {
            let lineStart = reply[..<r.lowerBound].lastIndex(of: "\n").map { reply.index(after: $0) } ?? reply.startIndex
            if reply[lineStart..<r.lowerBound].allSatisfy({ $0 == " " || $0 == "\t" }) { start = r.lowerBound; break }
            if start == nil { start = r.lowerBound }
            searchFrom = r.upperBound
        }
        return start.map { String(reply[$0...]) } ?? reply
    }

    /// The description IDEm assembles itself when no agent writes one: the template (as is) when the repository has
    /// one, then the outline sections it has material for, then the signature.
    public static func fallback(_ c: PRContext, template: String?, title: String) -> String {
        var parts: [String] = []
        if let template { parts.append(template.trimmingCharacters(in: .whitespacesAndNewlines)) }
        var summary = title
        if let t = c.task { summary += "\n\n\(t.key): \(t.title)" + (t.url.map { " (\($0.absoluteString))" } ?? "") }
        parts.append("## Summary\n" + summary)
        if let r = c.request, !r.isEmpty { parts.append("## Why\n" + cap(r, messageLimit)) }
        var changed: [String] = []
        if let s = c.specFolder { changed.append("Spec: `\(s)`") }
        if !c.files.isEmpty { changed.append(cappedFiles(c.files).map { "- `\($0)`" }.joined(separator: "\n")) }
        if let d = c.diffStat?.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces), !d.isEmpty {
            changed.append(d)
        }
        parts.append("## What changed\n" + (changed.isEmpty ? "See the diff." : changed.joined(separator: "\n\n")))
        if !c.checks.isEmpty { parts.append("## How it was checked\n" + c.checks.map { "- " + $0 }.joined(separator: "\n")) }
        parts.append(signature(c.agentName))
        return parts.joined(separator: "\n\n")
    }
}
