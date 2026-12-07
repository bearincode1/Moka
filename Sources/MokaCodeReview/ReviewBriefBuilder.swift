import Foundation
import MokaCore
import MokaReview

/// Where a review looks up the ticket a change belongs to (Jira today; any task manager can fill the slot).
public protocol ReviewTicketSource: Sendable {
    /// The ticket's summary and description as plain text; nil when there is no such ticket.
    func ticket(key: String) async throws -> String?
}

/// Gathers a PR review's brief. Every source is optional: what can't be fetched becomes a limitation, never an error.
public enum ReviewBriefBuilder {
    /// The team's review bar, read from the base revision like the project's instructions.
    public static let reviewGuidelinesPath = ".moka/review-guidelines.md"
    /// How long one ticket lookup may take.
    static let ticketTimeout: TimeInterval = 10
    /// Keys looked up at most, in order.
    static let maxTicketKeys = 5
    /// Things shaped like ticket keys that are not.
    static let notTickets: Set<String> = ["UTF", "ISO", "SHA", "RFC", "HTTP", "TLS", "ES", "CVE", "GPT"]

    /// Ticket keys (`ABC-123`) in the branch name, then the title, then the description; unique, in that order.
    public static func ticketKeys(branch: String, title: String, body: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\b[A-Z][A-Z0-9]+-\d+\b"#) else { return [] }
        var keys: [String] = []
        for text in [branch, title, body] {
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                guard let r = Range(match.range, in: text) else { continue }
                let key = String(text[r])
                let project = String(key.prefix { $0 != "-" })
                if !notTickets.contains(project), !keys.contains(key) { keys.append(key) }
            }
        }
        return keys
    }

    /// The brief for reviewing a pull request. `base` is the revision the project's rules are read from (never the
    /// head, which the PR controls); `root` a checkout that has it. `changedFiles` decide which `fileMatch` steering
    /// rules apply.
    public static func forPullRequest(details: PullRequestDetails?, summary: PullRequestSummary, checks: [ReviewCheck],
                                      base: String, changedFiles: [String], root: String,
                                      tickets: (any ReviewTicketSource)?, projectInstructions: Bool) async -> ReviewBrief {
        var brief = ReviewBrief()
        let body = details?.body.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        brief.goal = body.isEmpty ? summary.title : summary.title + "\n\n" + body

        if let tickets {
            let found = await ticket(keys: ticketKeys(branch: summary.sourceBranch, title: summary.title, body: body),
                                     from: tickets)
            brief.ticket = found.ticket
            brief.limitations += found.limitations
        }

        brief.discussion = (details?.comments ?? []).compactMap { comment in
            let text = comment.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            var who = comment.author
            if let path = comment.path { who += " on " + path + (comment.line.map { ":\($0)" } ?? "") }
            if comment.isResolved == true { who += " (resolved)" }
            return who + ": " + text
        }
        brief.checks = checks.map { ReviewBrief.Check(name: $0.name, state: $0.state, detail: $0.logTail) }

        let rules = await projectRules(base: base, root: root, changedFiles: changedFiles,
                                       projectInstructions: projectInstructions)
        brief.projectRules = rules.text
        brief.limitations += rules.warnings
        return brief
    }

    /// The first of `keys` the source knows, as `KEY: text`. A lookup that fails or times out stops the search (the
    /// source is down or slow: further keys would fare no better) and is reported as a limitation.
    public static func ticket(keys: [String], from tickets: any ReviewTicketSource) async -> (ticket: String?, limitations: [String]) {
        for key in keys.prefix(maxTicketKeys) {
            do {
                let text = try await withThrowingTimeout(ticketTimeout) { try await tickets.ticket(key: key) }
                if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    return ("\(key): \(text)", [])
                }
            } catch {
                return (nil, ["The ticket \(key) could not be fetched: \(error.localizedDescription)"])
            }
        }
        return (nil, [])
    }

    /// The project's instructions, steering and review guidelines as of `base`, as one block.
    public static func projectRules(base: String, root: String, changedFiles: [String],
                             projectInstructions: Bool) async -> (text: String?, warnings: [String]) {
        let wanted = (projectInstructions ? ProjectInstructions.bridgedFiles + [ProjectInstructions.steeringDirectory] : [])
            + [reviewGuidelinesPath]
        guard let listed = try? await Shell.run("git", ["ls-tree", "-r", "--name-only", "-z", base, "--"] + wanted, cwd: root),
              listed.succeeded else {
            return (nil, ["The project's rules could not be read from the base revision."])
        }
        var files: [String: String] = [:]
        for path in listed.stdout.split(separator: "\0").map(String.init) {
            guard let shown = try? await Shell.run("git", ["show", "\(base):\(path)"], cwd: root), shown.succeeded else { continue }
            files[path] = shown.stdout
        }
        var parts: [String] = []
        var warnings: [String] = []
        if projectInstructions {
            let scan = ProjectInstructions.scan(files: files)
            warnings += scan.warnings.map { "Project rules: \($0)" }
            if let block = ProjectInstructions.block(scan, native: NativeInstructions(files: []), contextPaths: changedFiles) {
                parts.append(block.text)
            }
        }
        if let guidelines = files[reviewGuidelinesPath]?.trimmingCharacters(in: .whitespacesAndNewlines), !guidelines.isEmpty {
            parts.append("## \(reviewGuidelinesPath) (the team's review bar)\n" + guidelines)
        }
        return (parts.isEmpty ? nil : parts.joined(separator: "\n\n"), warnings)
    }
}
