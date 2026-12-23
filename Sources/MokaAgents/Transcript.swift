import Foundation

public enum TranscriptItem: Identifiable {
    case user(id: UUID, text: String, attachments: [String])
    case agent(id: UUID, text: String)
    case thought(id: UUID, text: String)
    case tool(ToolCallInfo)
    case plan(id: UUID, entries: [(content: String, status: String)])
    case permission(id: UUID, request: PermissionRequest, answer: String?)
    /// Questions the agent asked; `outcome` is nil while they wait for the user.
    case question(id: UUID, form: QuestionForm, outcome: QuestionOutcome?)
    case error(id: UUID, text: String)
    /// Something Moka did or saw that is no error: a turn tried again, one cut off by the agent's limit.
    case note(id: UUID, text: String)
    /// The project-instructions block Moka put before the session's first prompt, and the files inlined in it.
    case instructions(id: UUID, text: String, files: [String])

    /// Stable identity: the ACP toolCallId for tools, the insertion UUID's string for everything else.
    public var id: String {
        switch self {
        case .user(let id, _, _), .agent(let id, _), .thought(let id, _), .plan(let id, _),
             .permission(let id, _, _), .question(let id, _, _), .error(let id, _), .note(let id, _), .instructions(let id, _, _):
            return id.uuidString
        case .tool(let info): return info.id
        }
    }
}

public struct Transcript {
    public private(set) var items: [TranscriptItem] = []
    /// Where each tool call is in `items`, which only grows and is edited in place: agents update their calls many
    /// times over a long session.
    private var toolIndexes: [String: Int] = [:]

    public init() {}

    private mutating func appendTool(_ info: ToolCallInfo) {
        if toolIndexes[info.id] == nil { toolIndexes[info.id] = items.count }
        items.append(.tool(info))
    }

    public mutating func apply(_ u: SessionUpdate) {
        switch u {
        case .agentMessage(let s):
            if case .agent(let id, var text)? = items.last {
                items[items.count - 1] = .agent(id: id, text: "")  // release the old buffer so append stays in place
                text += s
                items[items.count - 1] = .agent(id: id, text: text)
            } else {
                items.append(.agent(id: UUID(), text: s))
            }
        case .agentThought(let s):
            if case .thought(let id, var text)? = items.last {
                items[items.count - 1] = .thought(id: id, text: "")
                text += s
                items[items.count - 1] = .thought(id: id, text: text)
            } else {
                items.append(.thought(id: UUID(), text: s))
            }
        case .toolCall(let info):
            if let i = toolIndex(info.id), case .tool(var old) = items[i] {
                // An update may have arrived first: keep what only it provided, let the call's fields win.
                if !info.title.isEmpty { old.title = info.title }
                if info.kind != .other { old.kind = info.kind }
                if info.status != .pending { old.status = info.status }
                if !info.locations.isEmpty { old.locations = info.locations }
                if !info.diffs.isEmpty { old.diffs = info.diffs }
                if !info.text.isEmpty { old.text = info.text }
                items[i] = .tool(old)
            } else {
                appendTool(info)
            }
        case .toolCallUpdate(let id, let patch):
            var info: ToolCallInfo
            let idx = toolIndex(id)
            if let idx, case .tool(let existing) = items[idx] {
                info = existing
            } else {
                var seed = patch
                seed["toolCallId"] = id
                info = ToolCallInfo(json: seed)  // placeholder until the tool_call arrives
            }
            if let t = patch["title"] as? String { info.title = t }
            if let k = (patch["kind"] as? String).flatMap(ToolKind.init(rawValue:)) { info.kind = k }
            if let s = (patch["status"] as? String).flatMap(ToolStatus.init(rawValue:)) { info.status = s }
            if patch["locations"] != nil || patch["content"] != nil {
                let parsed = ToolCallInfo(json: patch)
                if patch["locations"] != nil { info.locations = parsed.locations }
                if patch["content"] != nil { info.diffs = parsed.diffs; info.text = parsed.text }
            }
            if let idx { items[idx] = .tool(info) } else { appendTool(info) }
        case .plan(let entries):
            if let i = items.firstIndex(where: { if case .plan = $0 { return true } else { return false } }),
               case .plan(let id, _) = items[i] {
                items[i] = .plan(id: id, entries: entries)
            } else {
                items.append(.plan(id: UUID(), entries: entries))
            }
        case .userMessage, .currentMode, .configOptions, .usage, .other:
            break  // user turns are added via addUser; the rest are not transcript content
        }
    }

    public mutating func addUser(_ text: String, attachments: [String]) {
        items.append(.user(id: UUID(), text: text, attachments: attachments))
    }

    @discardableResult
    public mutating func addPermission(_ r: PermissionRequest) -> UUID {
        addPermission(r, id: UUID())
    }

    @discardableResult
    public mutating func addPermission(_ r: PermissionRequest, id: UUID) -> UUID {
        items.append(.permission(id: id, request: r, answer: nil))
        return id
    }

    public mutating func answerPermission(_ id: UUID, optionId: String?) {
        guard let i = items.firstIndex(where: { if case .permission(let pid, _, _) = $0 { return pid == id } else { return false } }),
              case .permission(_, let r, _) = items[i] else { return }
        items[i] = .permission(id: id, request: r, answer: optionId ?? "cancelled")
    }

    public mutating func addQuestion(_ form: QuestionForm, id: UUID) {
        items.append(.question(id: id, form: form, outcome: nil))
    }

    public mutating func closeQuestion(_ id: UUID, _ outcome: QuestionOutcome) {
        for (i, item) in items.enumerated() {
            if case .question(id, let form, _) = item { items[i] = .question(id: id, form: form, outcome: outcome); return }
        }
    }

    public mutating func addInstructions(_ text: String, files: [String]) {
        items.append(.instructions(id: UUID(), text: text, files: files))
    }

    public mutating func addError(_ s: String) {
        items.append(.error(id: UUID(), text: s))
    }

    public mutating func addNote(_ s: String) {
        items.append(.note(id: UUID(), text: s))
    }

    private func toolIndex(_ id: String) -> Int? { toolIndexes[id] }
}

// MARK: - Persistence events

public enum TranscriptEvent {
    case update([String: Any])
    case user(text: String, attachments: [String])
    case permission(id: UUID, params: [String: Any])
    case answer(id: UUID, option: String?)
    case question(id: UUID, params: [String: Any])
    case questionAnswer(id: UUID, QuestionOutcome)
    case error(text: String)
    case note(text: String)
    case instructions(text: String, files: [String])

    /// One JSON line (no trailing newline, no embedded newlines).
    public func data() -> Data {
        var d: [String: Any]
        switch self {
        case .update(let u): d = ["t": "update", "u": u]
        case .user(let text, let atts): d = ["t": "user", "text": text, "attachments": atts]
        case .permission(let id, let params): d = ["t": "permission", "id": id.uuidString, "params": params]
        case .answer(let id, let opt): d = ["t": "answer", "id": id.uuidString, "option": opt ?? NSNull()]
        case .question(let id, let params): d = ["t": "question", "id": id.uuidString, "params": params]
        case .questionAnswer(let id, let outcome):
            d = ["t": "questionAnswer", "id": id.uuidString]
            switch outcome {
            case .answered(let answers): d["answers"] = answers
            case .skipped: d["skipped"] = true
            case .cancelled: break
            }
        case .error(let text): d = ["t": "error", "text": text]
        case .note(let text): d = ["t": "note", "text": text]
        case .instructions(let text, let files): d = ["t": "instructions", "text": text, "files": files]
        }
        return (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    /// The events of a transcript file, in order; lines that don't parse are left out. The lines are independent, and a
    /// long session has tens of megabytes of them, so they are parsed on every core.
    static func events(in file: Data) -> [TranscriptEvent] {
        let lines = lines(of: file)
        guard lines.count > 512 else { return lines.compactMap { TranscriptEvent(line: $0) } }
        let chunk = max(128, lines.count / (ProcessInfo.processInfo.activeProcessorCount * 4))
        let chunks = (lines.count + chunk - 1) / chunk
        var parsed = [[TranscriptEvent]](repeating: [], count: chunks)
        parsed.withUnsafeMutableBufferPointer { buffer in
            // Each iteration writes only its own slot.
            nonisolated(unsafe) let slots = buffer
            DispatchQueue.concurrentPerform(iterations: chunks) { n in
                autoreleasepool {
                    slots[n] = lines[(n * chunk)..<min(lines.count, (n + 1) * chunk)].compactMap { TranscriptEvent(line: $0) }
                }
            }
        }
        return parsed.flatMap { $0 }
    }

    /// The non-empty lines of `file`, as slices of it (`memchr`: `split` looks at every byte through a closure).
    private static func lines(of file: Data) -> [Data] {
        var ranges: [Range<Int>] = []
        file.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var start = 0
            while start < raw.count {
                let end = memchr(base + start, 0x0A, raw.count - start).map { UnsafeRawPointer($0) - base } ?? raw.count
                if end > start { ranges.append(start..<end) }
                start = end + 1
            }
        }
        let first = file.startIndex
        return ranges.map { file[(first + $0.lowerBound)..<(first + $0.upperBound)] }
    }

    public init?(line: Data) {
        guard let d = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let t = d["t"] as? String else { return nil }
        switch t {
        case "update":
            guard let u = d["u"] as? [String: Any] else { return nil }
            self = .update(u)
        case "user":
            guard let text = d["text"] as? String else { return nil }
            self = .user(text: text, attachments: d["attachments"] as? [String] ?? [])
        case "permission":
            guard let s = d["id"] as? String, let id = UUID(uuidString: s),
                  let p = d["params"] as? [String: Any] else { return nil }
            self = .permission(id: id, params: p)
        case "answer":
            guard let s = d["id"] as? String, let id = UUID(uuidString: s) else { return nil }
            self = .answer(id: id, option: d["option"] as? String)
        case "question":
            guard let s = d["id"] as? String, let id = UUID(uuidString: s),
                  let p = d["params"] as? [String: Any] else { return nil }
            self = .question(id: id, params: p)
        case "questionAnswer":
            guard let s = d["id"] as? String, let id = UUID(uuidString: s) else { return nil }
            let outcome = (d["answers"] as? [String]).map(QuestionOutcome.answered)
            self = .questionAnswer(id: id, outcome ?? (d["skipped"] as? Bool == true ? .skipped : .cancelled))
        case "error":
            guard let text = d["text"] as? String else { return nil }
            self = .error(text: text)
        case "note":
            guard let text = d["text"] as? String else { return nil }
            self = .note(text: text)
        case "instructions":
            guard let text = d["text"] as? String else { return nil }
            self = .instructions(text: text, files: d["files"] as? [String] ?? [])
        default: return nil
        }
    }
}

extension Transcript {
    public mutating func apply(_ event: TranscriptEvent) {
        switch event {
        case .update(let u): apply(SessionUpdate.parse(u))
        case .user(let text, let atts): addUser(text, attachments: atts)
        case .permission(let id, let params): addPermission(PermissionRequest.parse(params), id: id)
        case .answer(let id, let opt): answerPermission(id, optionId: opt)
        case .question(let id, let params): if let form = QuestionForm(params: params) { addQuestion(form, id: id) }
        case .questionAnswer(let id, let outcome): closeQuestion(id, outcome)
        case .error(let text): addError(text)
        case .note(let text): addNote(text)
        case .instructions(let text, let files): addInstructions(text, files: files)
        }
    }
}

// MARK: - Questions

/// Whether an agent's final reply hands the turn back with a question: its last paragraph asks one, or the one before
/// it ends on one and the last is a short sign-off ("Let me know."). Agents usually ask in prose rather than through a tool,
/// so this is what tells a session that waits for the user apart from one that finished. A `?` in inline code, a URL
/// or a trailing code block does not count.
public func replyAsksUser(_ reply: String) -> Bool {
    var lines = reply.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
    // Paragraphs outside code fences; a reply that ends inside or with a code block asks nothing.
    var paragraphs: [String] = []
    var current: [String] = []
    var inFence = false
    var endsInCode = false
    for line in lines {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("```") || t.hasPrefix("~~~") {
            if !current.isEmpty { paragraphs.append(current.joined(separator: " ")); current = [] }
            inFence.toggle()
            endsInCode = true
            continue
        }
        if inFence { continue }
        if t.isEmpty {
            if !current.isEmpty { paragraphs.append(current.joined(separator: " ")); current = [] }
        } else {
            current.append(t)
            endsInCode = false
        }
    }
    if !current.isEmpty { paragraphs.append(current.joined(separator: " ")) }
    guard !endsInCode, !inFence, let last = paragraphs.last else { return false }
    if asksQuestion(last) { return true }
    guard last.count <= 80, paragraphs.count >= 2 else { return false }
    return asksQuestion(paragraphs[paragraphs.count - 2], atEnd: true)
}

/// A `?` that ends a sentence (followed by a space, closing markup or the end), outside inline code; with `atEnd`,
/// only one that ends the paragraph.
private func asksQuestion(_ paragraph: String, atEnd: Bool = false) -> Bool {
    var prose = ""
    var inCode = false
    for c in paragraph {
        if c == "`" { inCode.toggle(); continue }
        if !inCode { prose.append(c) }
    }
    let closers: Set<Character> = ["*", "_", ")", "\"", "'", "\u{201D}", "\u{2019}", "]"]
    let chars = Array(prose)
    for (i, c) in chars.enumerated() where c == "?" {
        var j = i + 1
        while j < chars.count, closers.contains(chars[j]) { j += 1 }
        if j == chars.count || (!atEnd && chars[j].isWhitespace) { return true }
    }
    return false
}

// MARK: - Status machine

public enum StatusEvent {
    case promptSent, permissionAsked, permissionAnswered, questionAsked
    case turnEnded(StopReason)
    case processExited, reviewed, markedDone
    /// A review-only rescan: Ready for review iff `hasChanges`, no other state is touched.
    case reviewChanged
}

public func nextStatus(_ s: SessionStatus, _ e: StatusEvent, hasChanges: Bool) -> SessionStatus {
    switch e {
    case .promptSent: return .working
    case .permissionAsked: return .needsApproval
    case .permissionAnswered: return .working
    case .questionAsked: return .asking
    case .turnEnded(let r):
        switch r {
        case .refusal: return .idle
        case .end_turn, .max_tokens, .max_turn_requests, .cancelled: return hasChanges ? .doneUnreviewed : .idle
        }
    case .processExited:
        return s.isActive ? .failed : s
    case .reviewed: return s == .doneUnreviewed ? .idle : s
    case .markedDone: return .done
    case .reviewChanged: return (s == .idle || s == .doneUnreviewed) ? (hasChanges ? .doneUnreviewed : .idle) : s
    }
}
