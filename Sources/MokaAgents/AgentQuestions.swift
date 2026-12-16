import Foundation

/// One question of a form an agent asks the user to fill in (an ACP form elicitation).
public struct FormQuestion: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case single, multiple, boolean, text, number, integer }
    public struct Option: Equatable, Sendable {
        public var value: String
        public var label: String
        public var detail: String
        /// A mockup or snippet to show while the option is chosen (Claude's `preview`).
        public var preview: String?
    }

    public var key: String
    public var text: String
    /// A short label above the question ("Database"); empty when the agent gives none.
    public var header = ""
    public var detail = ""
    public var kind: Kind
    public var options: [Option] = []
    /// The form field that takes an answer of the user's own, beside the options.
    var ownAnswerKey: String?
    /// The option Codex expects to be picked together with an own answer.
    var ownAnswerValue: String?
    public var required = false
    public var secret = false

    public var allowsOwnAnswer: Bool { ownAnswerKey != nil }
    /// Answered by typing rather than by choosing.
    public var isTyped: Bool { kind == .text || kind == .number || kind == .integer }
}

/// What the user chose and typed for one question.
public struct FormAnswer: Equatable, Sendable {
    /// Values of the picked options, in the options' order.
    public var picks: [String]
    /// The typed answer, or the own answer beside the options.
    public var text: String
    public init(picks: [String] = [], text: String = "") { self.picks = picks; self.text = text }
    var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isEmpty: Bool { picks.isEmpty && typed.isEmpty }
}

/// How a form ended: the answers as shown, in question order ("" for one left open).
public enum QuestionOutcome: Equatable, Sendable { case answered([String]), skipped, cancelled }

/// The questions an agent asks at once. Claude and Codex describe theirs a little differently (where the question
/// itself is, how an own answer travels), and an MCP server can ask for any flat form.
public struct QuestionForm: Equatable, Sendable {
    /// What the whole form is about; nil when the questions say it all.
    public var message: String?
    public var questions: [FormQuestion]
    /// Codex asked without holding its turn: the question stays open when the turn ends, and can be answered then.
    public var outlivesTurn = false

    /// Nil for what cannot be shown as a form: a URL request or a nested schema.
    public init?(params: [String: Any]) {
        guard (params["mode"] as? String ?? "form") == "form",
              let schema = params["requestedSchema"] as? [String: Any],
              let properties = schema["properties"] as? [String: Any], !properties.isEmpty else { return nil }
        outlivesTurn = Self.codex(params)["delivery"] as? String == "async"
        let required = schema["required"] as? [String] ?? []

        // Fields that only carry the own answer of another question.
        var ownAnswer: [String: String] = [:]
        for (key, value) in properties {
            let meta = Self.codex(value as? [String: Any] ?? [:])
            if meta["role"] as? String == "user_note", let question = meta["questionId"] as? String { ownAnswer[question] = key }
            if key.hasSuffix("_custom"), properties[String(key.dropLast(7))] != nil { ownAnswer[String(key.dropLast(7))] = key }
        }
        let companions = Set(ownAnswer.values)
        // A decoded JSON object has no order: `required` lists Codex's questions in theirs, Claude's keys are numbered.
        let keys = properties.keys.filter { !companions.contains($0) }.sorted { a, b in
            switch (required.firstIndex(of: a), required.firstIndex(of: b)) {
            case let (i?, j?): return i < j
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.compare(b, options: .numeric) == .orderedAscending
            }
        }
        let message = params["message"] as? String ?? ""
        var usesMessage = false
        questions = []
        for key in keys {
            guard let field = properties[key] as? [String: Any], var q = Self.question(key, field) else { return nil }
            q.required = required.contains(key)
            q.ownAnswerKey = ownAnswer[key]
            if q.ownAnswerKey != nil, let i = q.options.firstIndex(where: { $0.value == Self.codexOther }) {
                q.ownAnswerValue = q.options.remove(at: i).value
            }
            let title = field["title"] as? String ?? "", description = field["description"] as? String ?? ""
            if !Self.codex(field).isEmpty {
                q.text = title; q.header = description
            } else if q.ownAnswerKey != nil {   // Claude: the header is the title; a lone question is the message
                q.header = title
                q.text = description.isEmpty ? message : description
                usesMessage = true
            } else if keys.count == 1, title.isEmpty, description.isEmpty {
                q.text = message
                usesMessage = true
            } else {
                q.text = title.isEmpty ? key : title; q.detail = description
            }
            if q.header == q.text { q.header = "" }
            questions.append(q)
        }
        // A background question's message only repeats the first question.
        self.message = usesMessage || outlivesTurn || message.isEmpty ? nil : message
    }

    private static let codexOther = "None of the above"

    private static func codex(_ d: [String: Any]) -> [String: Any] {
        (d["_meta"] as? [String: Any])?["codex"] as? [String: Any] ?? [:]
    }

    private static func question(_ key: String, _ field: [String: Any]) -> FormQuestion? {
        var q = FormQuestion(key: key, text: "", kind: .text)
        q.secret = codex(field)["isSecret"] as? Bool ?? false
        switch field["type"] as? String {
        case "string":
            q.options = options(field)
            q.kind = q.options.isEmpty ? .text : .single
        case "array":
            q.options = options(field["items"] as? [String: Any] ?? [:])
            q.kind = .multiple
            if q.options.isEmpty { return nil }
        case "boolean":
            q.kind = .boolean
            q.options = [.init(value: "true", label: "Yes", detail: ""), .init(value: "false", label: "No", detail: "")]
        case "number": q.kind = .number
        case "integer": q.kind = .integer
        default: return nil
        }
        return q
    }

    private static func options(_ d: [String: Any]) -> [FormQuestion.Option] {
        if let titled = (d["oneOf"] ?? d["anyOf"]) as? [[String: Any]] {
            return titled.compactMap { o in
                guard let value = o["const"] as? String else { return nil }
                let claude = (o["_meta"] as? [String: Any])?["_claude/askUserQuestionOption"] as? [String: Any]
                return .init(value: value, label: o["title"] as? String ?? value, detail: o["description"] as? String ?? "",
                             preview: claude?["preview"] as? String)
            }
        }
        let names = d["enumNames"] as? [String] ?? []
        return (d["enum"] as? [String] ?? []).enumerated().map { i, value in
            .init(value: value, label: names.indices.contains(i) ? names[i] : value, detail: "")
        }
    }

    // MARK: Answers

    /// The reply's `content`; nil while the answers cannot be sent: none given, a required one open, or not a number.
    public func content(_ answers: [FormAnswer]) -> [String: Any]? {
        var out: [String: Any] = [:]
        for (q, a) in zip(questions, answers) {
            if a.isEmpty {
                if q.required { return nil }
                continue
            }
            switch q.kind {
            case .text: out[q.key] = a.typed
            case .integer:
                guard let n = Int(a.typed) else { return nil }
                out[q.key] = n
            case .number:
                guard let n = Double(a.typed), n.isFinite else { return nil }
                out[q.key] = n
            case .boolean: out[q.key] = a.picks.first == "true"
            case .single, .multiple:
                if q.kind == .multiple { if !a.picks.isEmpty { out[q.key] = a.picks } } else if let pick = a.picks.first { out[q.key] = pick }
                if let key = q.ownAnswerKey, !a.typed.isEmpty {
                    out[key] = a.typed
                    if a.picks.isEmpty, let other = q.ownAnswerValue { out[q.key] = other }
                }
            }
        }
        return out.isEmpty ? nil : out
    }

    /// The answers as the transcript keeps and shows them; a secret one is never kept.
    public func summary(_ answers: [FormAnswer]) -> [String] {
        zip(questions, answers).map { q, a in
            if q.secret, !a.isEmpty { return "Hidden" }
            let labels = q.options.filter { a.picks.contains($0.value) }.map(\.label)
            return (labels + [a.typed]).filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }
}

/// What goes back to the agent.
public enum QuestionReply {
    case accept([String: Any]), decline, cancel
    /// The request closes unanswered: for a question that outlives its turn, whose answer goes as a message. Codex
    /// would pass a decline or a cancel on to the model.
    case withdraw

    /// Nil when the request gets an error instead.
    var json: [String: Any]? {
        switch self {
        case .accept(let content): return ["action": "accept", "content": content]
        case .decline: return ["action": "decline"]
        case .cancel: return ["action": "cancel"]
        case .withdraw: return nil
        }
    }
}
