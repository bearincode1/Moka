import Foundation
import IDEmCodeReview

public enum PlannerReply: Equatable {
    case questions([FlowQuestion])
    case spec(String)
}

public enum FlowPrompts {
    static let maxQuestions = 5

    /// Blockers + Should fix: critical/high/medium severity that the user has not rejected.
    public static func isBlocking(_ f: ReviewFinding) -> Bool {
        switch f.severity {
        case .critical, .high, .medium: return f.status != .rejected
        default: return false
        }
    }

    public static func plan(task: String, allowQuestions: Bool) -> String {
        var p = """
        Plan this task. Investigate the codebase freely (read and search), but do not modify anything and do not use the network.

        Task:
        \(task)

        """
        if allowQuestions {
            p += """

            Before writing the spec you may instead reply with at most 5 questions, only about things the code cannot answer and that would change the plan. Give each your best guess. Format exactly:
            ## Questions
            1. <question> — Guess: <guess>

            """
        }
        p += """

        Otherwise reply with the spec only, as Markdown, about one screen long, with exactly these sections:
        ## Goal (2-3 sentences)
        ## Approach (one short paragraph)
        ## Changes (one line per file or area)
        ## Tests (a few lines)
        ## Open questions (only if there are any)
        No filler, no restating the task, no long lists. Include only what the coder needs.
        """
        return p
    }

    public static func answers(_ questions: [FlowQuestion]) -> String {
        var p = "Answers to your questions:\n"
        for (i, q) in questions.enumerated() {
            let a = (q.answer?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? "use your best guess: \(q.guess)"
            p += "\(i + 1). \(q.text) — \(a)\n"
        }
        p += "\nNow reply with the spec only."
        return p
    }

    public static func revise(feedback: String) -> String {
        "Revise the spec with this feedback, keeping it short and in the same sections. Reply with the full updated spec only.\n\nFeedback:\n\(feedback)"
    }

    public static func code(task: String, spec: String) -> String {
        """
        Implement this task exactly as the approved spec says.

        Task:
        \(task)

        Approved spec:
        \(spec)

        Run the project's tests if there are any. Reply with a short summary of what changed and anything left undone.
        """
    }

    public static func fixFindings(_ findings: [ReviewFinding],
                                   fullContext: (task: String, spec: String, diffStat: String)?) -> String {
        var p = ""
        if let c = fullContext {
            p += "Task:\n\(c.task)\n\nApproved spec:\n\(c.spec)\n\nChanges so far:\n\(c.diffStat)\n\n"
        }
        p += "Address these review findings:\n"
        for f in findings where isBlocking(f) {
            p += "\n- \(f.file):\(f.line) \(f.title)\n  \(f.comment)\n  Suggested change: \(f.nextAction)\n"
        }
        p += "\nRun the project's tests if there are any. Reply with a short summary of what changed."
        return p
    }

    public static func parsePlanner(_ reply: String) -> PlannerReply {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.components(separatedBy: .newlines)
        guard let h = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == "## questions"
        }) else { return .spec(trimmed) }

        var qs: [FlowQuestion] = []
        for line in lines[(h + 1)...] {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let r = t.range(of: #"^\d+[.)]\s*"#, options: .regularExpression) else { continue }
            let body = String(t[r.upperBound...])
            var text = body, guess = ""
            if let g = body.range(of: #"\s*(—|–|-|\()?\s*guess\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) {
                text = String(body[..<g.lowerBound])
                guess = String(body[g.upperBound...]).trimmingCharacters(in: .whitespaces)
                if guess.hasSuffix(")"), body[g.lowerBound...].contains("(") { guess.removeLast() }
            }
            text = text.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { qs.append(FlowQuestion(text: text, guess: guess)) }
            if qs.count == maxQuestions { break }
        }
        return qs.isEmpty ? .spec(trimmed) : .questions(qs)
    }
}
