import Foundation

/// What a step's final message says about it (`StepText.status`).
public enum StepStatus: Equatable, Sendable {
    case done
    /// The step could not be done; the reason, "" when it gave none.
    case blocked(String)
}

public enum StepText {
    static let maxQuestions = 5
    /// Rounds of questions a step may ask in one execution: the first and up to two follow-ups.
    public static let maxQuestionRounds = 3

    /// The last `VERDICT: <value>` line of a reply, in any case and through Markdown decoration (backticks as the role
    /// files show it, emphasis, a bullet, a quote or a heading). `CHANGES_REQUESTED`, `changesRequested` and "changes
    /// requested" are the same; a remark may follow in parentheses or after a dash. A line that names two verdicts (the
    /// instruction repeated) or hedges is none.
    public static func verdict(in reply: String) -> Verdict? {
        var found: Verdict?
        for line in reply.components(separatedBy: .newlines) {
            guard line.range(of: "verdict", options: .caseInsensitive) != nil else { continue }
            let t = line.replacingOccurrences(of: #"^[\s*_`>#-]+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"[*`]"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            guard let head = t.range(of: #"^verdict\s*:\s*"#, options: [.regularExpression, .caseInsensitive]),
                  let word = t.range(of: #"^(approved|changes[_ -]?requested|passed|failed)(?=\s*(?:[.!]?$|[—–(]|- ))"#,
                                     options: [.regularExpression, .caseInsensitive], range: head.upperBound..<t.endIndex)
            else { continue }
            // "PASSED (or FAILED)": the choice as the instruction gives it.
            guard t[word.upperBound...].range(of: #"(?:\bor|[/|])\s*(?:approved|changes[_ -]?requested|passed|failed)\b"#,
                                              options: [.regularExpression, .caseInsensitive]) == nil else { continue }
            switch t[word].lowercased().first {
            case "a": found = .approved
            case "c": found = .changesRequested
            case "p": found = .passed
            default: found = .failed
            }
        }
        return found
    }

    /// A step's result from the agent messages of its turn, oldest first: the latest one that carries a result (a
    /// `STATUS:` first line, a `VERDICT:` line or a questions list), else the last. An agent may add a short aside after
    /// its report ("Acknowledged."); that aside must not replace the report and its verdict.
    public static func finalReport(_ replies: [String]) -> String {
        replies.last { carriesResult($0) } ?? replies.last ?? ""
    }

    static func carriesResult(_ reply: String) -> Bool {
        if verdict(in: reply) != nil || questions(in: reply) != nil { return true }
        guard let first = reply.components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
        let line = first.replacingOccurrences(of: #"^[\s`*_#>-]+"#, with: "", options: .regularExpression)
        return line.range(of: #"^status\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The questions of a questions reply, or nil when the reply has no Questions heading or no numbered question. A
    /// question is a numbered line, optionally followed by a `Why:` line and bulleted options (`- <label> (recommended)
    /// — <what it means>`); an older `— Guess: <guess>` after the question becomes its one, recommended, option.
    public static func questions(in reply: String) -> [WorkflowQuestion]? {
        let lines = reply.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
        guard let h = lines.firstIndex(where: { heading($0) == "questions" }) else { return nil }

        var qs: [WorkflowQuestion] = []
        var current: (text: String, guess: String, why: String, options: [QuestionOption])?
        func flush() {
            guard let c = current, !c.text.isEmpty, qs.count < maxQuestions else { current = nil; return }
            let options = c.options.isEmpty ? nil : c.options
            let guess = c.options.first { $0.recommended }?.label ?? c.options.first?.label ?? c.guess
            qs.append(WorkflowQuestion(text: c.text, guess: guess, why: c.why, options: options))
            current = nil
        }
        for line in lines[(h + 1)...] {
            if heading(line) != nil { break } // the next section
            let t = line.trimmingCharacters(in: .whitespaces)
            if let r = t.range(of: #"^\d+[.)]\s*"#, options: .regularExpression) {
                flush()
                let body = String(t[r.upperBound...]).replacingOccurrences(of: "**", with: "")
                var text = body, guess = ""
                if let g = body.range(of: #"\s*(—|–|-|\()?\s*guess\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) {
                    text = String(body[..<g.lowerBound])
                    guess = String(body[g.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if guess.hasSuffix(")"), body[g.lowerBound...].contains("(") { guess.removeLast() }
                }
                current = (text.trimmingCharacters(in: .whitespaces), guess, "", [])
            } else if current != nil, let r = t.range(of: #"^\**why\**\s*:\s*\**"#, options: [.regularExpression, .caseInsensitive]) {
                current?.why = String(t[r.upperBound...]).replacingOccurrences(of: "**", with: "")
                    .trimmingCharacters(in: .whitespaces)
            } else if current != nil, let r = t.range(of: #"^[-*•]\s+"#, options: .regularExpression) {
                if let option = Self.option(String(t[r.upperBound...])) { current?.options.append(option) }
            }
        }
        flush()
        return qs.isEmpty ? nil : qs
    }

    /// `Yes, include it (recommended) — fixes the flash`: the label, the detail after a dash, and the recommendation
    /// mark (`(recommended)`, `[recommended]` or `**recommended**`, anywhere) taken out.
    static func option(_ text: String) -> QuestionOption? {
        var t = text
        var recommended = false
        if let r = t.range(of: #"\s*[(\[]?\**\s*recommended\s*\**[)\]]?"#, options: [.regularExpression, .caseInsensitive]) {
            recommended = true
            t.removeSubrange(r)
        }
        t = t.replacingOccurrences(of: "**", with: "")
        var label = t, detail = ""
        if let d = t.range(of: #"\s+(—|–|-)\s+"#, options: .regularExpression) {
            label = String(t[..<d.lowerBound])
            detail = String(t[d.upperBound...])
        }
        label = label.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ":")))
        detail = detail.trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : QuestionOption(label: label, detail: detail, recommended: recommended)
    }

    /// What a questions reply says before its Questions heading (the step's answers to the user's questions back, for
    /// one); nil when nothing.
    public static func questionsNote(in reply: String) -> String? {
        let lines = reply.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
        guard let h = lines.firstIndex(where: { heading($0) == "questions" }) else { return nil }
        let note = lines[..<h].filter { $0.range(of: #"^\s*status\s*:"#, options: [.regularExpression, .caseInsensitive]) == nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty ? nil : note
    }

    /// A Markdown heading's text, lowercased and without decoration: `## **Questions:**` becomes "questions". Also a
    /// line that is bold only (`**Questions**`), which models use as a heading. nil for any other line.
    static func heading(_ line: String) -> String? {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("#") {
            t = String(t.drop { $0 == "#" })
        } else if t.hasPrefix("**"), t.hasSuffix("**") || t.hasSuffix("**:"), t.count > 4 {
            // bold-only line
        } else {
            return nil
        }
        t = t.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        t = t.trimmingCharacters(in: .whitespaces)
        while t.hasSuffix(":") { t.removeLast() }
        return t.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// What every recipe step is told about its result: work silently, keep only the final message, and say so when
    /// the step cannot be done. Only recipes call `compose`, so ordinary agent sessions never see it.
    public static let contract = "You are one step of an automated recipe. Nobody reads your messages while you work: do "
        + "not narrate, announce plans or report progress. Only your final message is kept; it is this step's result. Do "
        + "not restate the task, praise the work or offer next steps. If you cannot do the step, make your final message "
        + "only `STATUS: blocked — <reason>`."

    /// A write role's report lines.
    static let writeEnding = "Start your final message with these lines, then add only what the step asks you to reply with:\n"
        + "STATUS: done\nCHANGED: <files you changed, or none>\n"
        + "PROBLEMS: <what failed, is still broken or was left undone, or none>"

    static let readOnlyEnding = "Start your final message with `STATUS: done`, then give only what the step asks you to reply with."

    /// Role instructions, the rendered prompt, what to do with the step's artifacts, then the result contract and the
    /// ending for the kind of step, then the clarifying-questions paragraph (required ones: asked before the task).
    public static func compose(role: WorkflowRole, prompt: String, artifacts: [(name: String, path: String)],
                               allowQuestions: Bool, requireQuestions: Bool = false) -> String {
        var p = "\(role.instructions)\n\n\(prompt)"
        let ending: String
        switch role.access {
        case .write:
            for a in artifacts { p += "\nWrite \(a.name) to \(a.path)." }
            ending = writeEnding
        case .readOnly:
            if artifacts.count == 1, let a = artifacts.first {
                ending = "Your final message is saved as \(a.name) (\(a.path)): reply with the document only."
            } else {
                ending = readOnlyEnding
            }
        }
        p += "\n\n\(contract)\n\(ending)"
        if requireQuestions {
            p += "\n\nDo not write it yet. First reply only with between 1 and 5 questions for the user: what they want, the scope, "
                + "and the trade-offs and options the code cannot settle, the ones whose answers would change the result most. "
                + "You will get the answers, then do the task. " + questionFormat
        } else if allowQuestions {
            p += "\n\nBefore writing it: when something the code cannot answer would change the scope, user-visible "
                + "behavior, compatibility or acceptance criteria, do not guess it: you may instead reply with at most 5 "
                + "questions about such things. Decide anything smaller yourself and note it as an assumption in your result. "
                + questionFormat
        }
        return p
    }

    /// How a step writes its questions: what each decides and 2 or 3 options, the recommended one marked.
    static let questionFormat = "For each, say what the answer decides and give 2 or 3 options, best first, marking the "
        + "one you recommend. Format exactly:\n## Questions\n1. <question>\n   Why: <what the answer decides>\n"
        + "   - <option> (recommended) — <what choosing it means>\n   - <option> — <what choosing it means>"

    /// What a step's final message says about it, from its first non-empty line (case-insensitive, Markdown emphasis
    /// ignored): `STATUS: blocked` with an optional reason after a dash or colon, or done (also when there is no
    /// `STATUS` line: a step never fails for the format).
    public static func status(in reply: String) -> StepStatus {
        guard let first = reply.components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return .done }
        // Markdown decoration around the line (backticks as the contract shows it, emphasis, a quote, heading or bullet)
        // does not hide it.
        let line = first.replacingOccurrences(of: #"^[\s`*_#>-]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[\s`*_]+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let r = line.range(of: #"^status\s*:\s*blocked\b"#, options: [.regularExpression, .caseInsensitive]) else {
            return .done
        }
        var reason = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let sep = reason.range(of: #"^(—|–|-|:)\s*"#, options: .regularExpression) { reason.removeSubrange(sep) }
        return .blocked(reason.trimmingCharacters(in: .whitespaces))
    }

    enum Unfinished: Equatable {
        case cutOff, noReply
        /// The step failed with this error and the user retries it.
        case failed(String)
    }

    /// What a step whose turn ended before it was done is sent.
    static func goOn(_ why: Unfinished) -> String {
        switch why {
        case .cutOff:
            return "You were cut off before you finished. Go on from where you were; do not start again. When you are done, "
                + "give the step's whole result in your final message, as asked."
        case .noReply:
            return "Your turn ended without a final message. If the work is not finished, finish it. Then give the step's "
                + "result, as asked."
        case .failed(let error):
            return "The step ended before it was done" + (error.isEmpty ? "" : ": \(error)") + (error.hasSuffix(".") ? " " : ". ")
                + "Try again from where you were; keep the work that is already done. When you are done, give the step's whole "
                + "result in your final message, as asked."
        }
    }

    /// What a step whose verdict the recipe reads is sent when its reply gave none.
    static func askVerdict(_ choices: [Verdict]) -> String {
        "Your result has no verdict, and the recipe needs one to go on. Reply with exactly one line: "
            + choices.map { "`VERDICT: \(word($0))`" }.joined(separator: " or ") + ". Do not do more work."
    }

    /// How a verdict is written in a reply.
    static func word(_ v: Verdict) -> String {
        switch v {
        case .approved: return "APPROVED"
        case .changesRequested: return "CHANGES_REQUESTED"
        case .passed: return "PASSED"
        case .failed: return "FAILED"
        }
    }

    /// What an approval gate sends the revise step: its artifact names joined with ", ", then the user's feedback, then
    /// the paths of the documents the user changed by hand (`edited`), which the step's own copy does not have.
    public static func revise(artifacts: [String], feedback: String, edited: [String] = []) -> String {
        var text = "Revise \(artifacts.joined(separator: ", ")) based on this feedback:\n\n\(feedback)"
        if !edited.isEmpty {
            text += "\n\nThe user edited \(edited.joined(separator: ", ")) by hand after you wrote it. Read it again as it is now "
                + "and keep their edits."
        }
        return text
    }

    /// The feedback an approval gate sends: the passage comments grouped per artifact (in `order`, then any other
    /// artifact in the order its first comment appears), numbered from 1 in each group, then `General:` and the
    /// general text when there is one. Quotes over 300 characters keep their first 149 and last 150.
    public static func gateFeedback(comments: [GateComment], general: String, order: [String] = []) -> String {
        var names: [String] = order.filter { n in comments.contains { $0.artifact == n } }
        for c in comments where !names.contains(c.artifact) { names.append(c.artifact) }
        var groups: [String] = names.map { name in
            let file = (name as NSString).pathExtension.isEmpty ? name + ".md" : name
            let items = comments.filter { $0.artifact == name }.enumerated().map { i, c in
                "\(i + 1). On \"\(shortQuote(c.quote))\":\n" + c.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: "\n").map { "   " + $0 }.joined(separator: "\n")
            }
            return "Comments on \(file):\n" + items.joined(separator: "\n")
        }
        let general = general.trimmingCharacters(in: .whitespacesAndNewlines)
        if !general.isEmpty { groups.append(comments.isEmpty ? general : "General:\n" + general) }
        return groups.joined(separator: "\n\n")
    }

    static func shortQuote(_ q: String) -> String {
        guard q.count > 300 else { return q }
        return String(q.prefix(149)) + "…" + String(q.suffix(150))
    }

    /// What a step that asked questions is sent: each question, numbered from 1, with the user's answer (their
    /// question back, when they asked one) or, when there is none, its guess. Then what to do next: with `roundsLeft`
    /// it may ask again (and must, to answer the user's questions back); without, it does the task.
    public static func answers(_ questions: [WorkflowQuestion], roundsLeft: Int = 0) -> String {
        let lines = questions.enumerated().map { i, q in
            let a = q.askedBack ? "The user asks back: \(q.answer ?? "")" : (q.answer ?? q.guess)
            return "\(i + 1). \(q.text) — \(a)"
        }
        let askedBack = questions.contains { $0.askedBack && !($0.answer ?? "").isEmpty }
        let rounds = roundsLeft == 1 ? "at most 1 more round" : "at most \(roundsLeft) more rounds"
        let next: String
        if roundsLeft > 0, askedBack {
            next = "First answer the user's questions back in a few lines, then ask again: a ## Questions round in the "
                + "same format with the questions still open, or one asking whether to go ahead (you have \(rounds))."
        } else if roundsLeft > 0 {
            next = "If an answer opens a new decision that would change the result, you may instead reply with another "
                + "## Questions round in the same format (you have \(rounds)). Otherwise, now do the task."
        } else if askedBack {
            next = "Take the user's questions back into account, but do not answer them in your reply. Now do the task."
        } else {
            next = "Now do the task."
        }
        return "Answers:\n\(lines.joined(separator: "\n"))\n\n\(next)"
    }

    /// Lowercase, `[a-z0-9-]`, at most 40 characters; "run" when nothing is left.
    public static func slug(_ title: String) -> String {
        let dash = CharacterSet(charactersIn: "-")
        var s = title.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: dash)
        if s.count > 40 { s = String(s.prefix(40)).trimmingCharacters(in: dash) }
        return s.isEmpty ? "run" : s
    }
}
