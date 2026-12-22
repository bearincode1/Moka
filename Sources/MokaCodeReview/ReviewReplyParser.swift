import Foundation

/// What one agent reply contains once decoded.
public struct ReviewReply: Hashable, Sendable {
    public var summary: ReviewSummary
    public var risk: Int
    public var riskRationale: String
    public var findings: [FindingCandidate]
    /// What could not be read as the contract says, in words the agent can act on. Empty for a good reply.
    public var problems: [String]

    public init(summary: ReviewSummary, risk: Int, riskRationale: String, findings: [FindingCandidate], problems: [String] = []) {
        self.summary = summary; self.risk = risk; self.riskRationale = riskRationale; self.findings = findings
        self.problems = problems
    }
}

public enum ReviewContractError: Error, LocalizedError, Equatable {
    case payloadTooLarge
    case invalidJSON
    /// The object starts but never ends.
    case cutOff
    /// The object is complete but is not JSON; where it goes wrong, when known.
    case malformed(String)
    /// JSON came back, but not the object that was asked for.
    case missingFields([String])
    case unsupportedSchema(Int)

    public var errorDescription: String? {
        switch self {
        case .payloadTooLarge: return "The review reply was larger than 256 KB."
        case .invalidJSON: return "The agent did not return a JSON object."
        case .cutOff: return "The agent's JSON object is cut off before its end."
        case .malformed(let detail): return "The agent's JSON object has a syntax error\(detail.isEmpty ? "." : ": \(detail)")"
        case .missingFields(let names): return "The agent's JSON object has no \(names.map { "\"\($0)\"" }.joined(separator: " and no "))."
        case .unsupportedSchema(let v): return "The agent used unsupported review schema version \(v)."
        }
    }
}

/// Reads the agent's replies. How the JSON is wrapped or its values are written (a fence, prose around it, numbers in
/// quotes) does not matter; what it has to say does: an object without the fields that were asked for is not an answer.
extension ReviewContract {
    public static func decode(_ text: String) throws -> ReviewReply {
        let root = try object(in: text, with: ["summary", "findings"])
        let summary: ReviewSummary
        if let dict = root["summary"] as? [String: Any] {
            summary = ReviewSummary(verdict: ReviewVerdict(rawAIValue: string(dict["verdict"])),
                                    headline: string(dict["headline"]) ?? "",
                                    changeOverview: strings(dict["change_overview"] ?? dict["changeOverview"]),
                                    risks: strings(dict["risks"]),
                                    testGaps: strings(dict["test_gaps"] ?? dict["testGaps"]),
                                    limitations: strings(dict["limitations"]))
        } else {
            summary = ReviewSummary(headline: string(root["summary"]) ?? "")
        }

        var findings: [FindingCandidate] = [], problems: [String] = []
        for (i, item) in (root["findings"] as? [Any] ?? []).enumerated() {
            let (finding, problem) = candidate(item)
            if let finding { findings.append(finding) }
            if let problem { problems.append("Finding \(i + 1) \(problem)") }
        }
        return ReviewReply(summary: summary, risk: snapRisk(int(root["risk"]) ?? 0),
                           riskRationale: string(root["risk_rationale"] ?? root["riskRationale"]) ?? "",
                           findings: findings, problems: problems)
    }

    /// A finding, and what is wrong with it. Without a file or a comment there is nothing to show; without a line it can
    /// still be placed by its excerpt.
    private static func candidate(_ item: Any) -> (FindingCandidate?, problem: String?) {
        guard let f = item as? [String: Any] else { return (nil, "is not an object.") }
        let file = string(f["file"] ?? f["path"] ?? f["filename"]) ?? ""
        let comment = string(f["comment"] ?? f["body"] ?? f["description"] ?? f["message"]) ?? ""
        let title = string(f["title"]) ?? ""
        let (first, last) = lines(f["line"] ?? f["end_line"] ?? f["line_number"])
        let severity = FindingSeverity(rawAIValue: string(f["severity"])), category = FindingCategory(rawAIValue: string(f["category"]))
        var missing: [String] = []
        if file.isEmpty { missing.append("\"file\"") }
        if last == nil { missing.append("a \"line\" above 0") }
        if comment.isEmpty { missing.append("\"comment\"") }
        if severity == .unknown { missing.append("a \"severity\" from the contract") }
        let problem = missing.isEmpty ? nil : (title.isEmpty ? "" : "(\"\(title.prefix(80))\") ") + "has no " + missing.joined(separator: ", no ") + "."
        guard !file.isEmpty, !comment.isEmpty else { return (nil, problem) }
        let side = string(f["side"])?.lowercased()
        return (FindingCandidate(file: file, line: last ?? 0, startLine: lines(f["start_line"] ?? f["startLine"]).0 ?? (first == last ? nil : first),
                                 isRemoved: ["base", "old", "left"].contains(side ?? ""),
                                 title: title, comment: comment, rationale: string(f["rationale"]) ?? "",
                                 nextAction: string(f["next_action"] ?? f["nextAction"] ?? f["suggestion"]) ?? "",
                                 severity: severity, category: category, confidence: share(f["confidence"]),
                                 excerpt: string(f["excerpt"], trimmed: false)), problem)
    }

    // MARK: The object

    /// The last JSON object in `text` that has all of `fields`: agents print examples, notes and drafts before their
    /// answer. Throws what the agent did wrong when there is none.
    static func object(in text: String, with fields: [String]) throws -> [String: Any] {
        guard text.utf8.count <= maxPayloadBytes else { throw ReviewContractError.payloadTooLarge }
        let (found, flaw) = objects(in: text)
        if let version = found.last(where: { $0["schema_version"] != nil }).flatMap({ int($0["schema_version"]) }), version != 1 {
            throw ReviewContractError.unsupportedSchema(version)
        }
        /// An answer needs its fields with something readable in them: a list for "findings", an object or a text for "summary".
        func missing(_ object: [String: Any]) -> [String] {
            fields.filter { name in
                guard let value = object[name] else { return true }
                return name == "summary" ? !(value is [String: Any] || value is String) : !(value is [Any])
            }
        }
        if let answer = found.last(where: { missing($0).isEmpty }) { return answer }
        // What is whole inside a broken answer are only its pieces.
        if let flaw { throw flaw }
        guard let closest = found.min(by: { missing($0).count < missing($1).count }) else { throw ReviewContractError.invalidJSON }
        throw ReviewContractError.missingFields(missing(closest))
    }

    /// Every JSON object in `text` that is not inside another one, in order, and what is wrong with the last one that could
    /// not be read.
    static func objects(in text: String) -> (found: [[String: Any]], flaw: ReviewContractError?) {
        let bytes = Array(text.utf8)
        var found: [[String: Any]] = []
        var flaw: ReviewContractError?, flawed = 0..<0
        /// A brace in prose is followed by words, an object by its first key. Pieces of a broken object do not count.
        func note(_ error: ReviewContractError, _ range: Range<Int>) {
            guard !flawed.contains(range.lowerBound), bytes[(range.lowerBound + 1)...].first(where: { ![9, 10, 13, 32].contains($0) }) == UInt8(ascii: "\"") else { return }
            flaw = error; flawed = range
        }
        var at = 0
        /// Prose may hold any number of loose braces: stop looking before that gets slow.
        var effort = bytes.count * 40 + 10_000
        while effort > 0, let start = bytes[at...].firstIndex(of: UInt8(ascii: "{")) {
            guard let end = closing(bytes, from: start) else {
                effort -= bytes.count - start
                note(.cutOff, start..<bytes.count)
                at = start + 1
                continue
            }
            effort -= end - start
            // Strict first; then JSON5, which forgives what agents often slip into long replies (trailing commas, comments,
            // single quotes) instead of throwing a whole batch of findings away.
            let data = Data(bytes[start...end])
            do {
                let object = try (try? JSONSerialization.jsonObject(with: data)) ?? JSONSerialization.jsonObject(with: data, options: .json5Allowed)
                if let object = object as? [String: Any] { found.append(object) }
                at = end + 1
            } catch {
                note(.malformed((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? ""), start..<end + 1)
                at = start + 1
            }
        }
        return (found, flaw)
    }

    /// The brace that closes the one at `start`; quotes count only from there on, so an odd one in the prose before does
    /// not swallow the object.
    private static func closing(_ bytes: [UInt8], from start: Int) -> Int? {
        var depth = 0, inString = false, escaped = false
        for i in start..<bytes.count {
            let c = bytes[i]
            if inString {
                if escaped { escaped = false } else if c == UInt8(ascii: "\\") { escaped = true } else if c == UInt8(ascii: "\"") { inString = false }
                continue
            }
            switch c {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "{"): depth += 1
            case UInt8(ascii: "}"):
                depth -= 1
                if depth == 0 { return i }
            default: break
            }
        }
        return nil
    }

    // MARK: Values

    static func string(_ value: Any?, trimmed: Bool = true) -> String? {
        guard let text = value as? String else { return nil }
        return trimmed ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }

    static func int(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        return string(value).flatMap { Int($0) ?? Double($0).flatMap { Int(exactly: $0.rounded()) } }
    }

    /// 42, "42", "L42", "40-42" → the first and the last line, nil when there is none above 0.
    static func lines(_ value: Any?) -> (Int?, Int?) {
        let numbers: [Int]
        if let text = string(value) {
            numbers = text.split { !$0.isASCII || !$0.isNumber }.prefix(2).compactMap { Int($0) }
        } else { numbers = int(value).map { [$0] } ?? [] }
        let good = numbers.filter { $0 > 0 }
        return (good.min(), good.max())
    }

    /// 0.8, "0.8", "80%" and 80 → 0.8.
    static func share(_ value: Any?) -> Double? {
        let number: Double?
        if let n = value as? NSNumber { number = n.doubleValue } else {
            number = string(value).flatMap { Double($0.trimmingCharacters(in: CharacterSet(charactersIn: "% "))) }
        }
        return number.map { max(0, min(1, $0 > 1 ? $0 / 100 : $0)) }
    }

    static func snapRisk(_ value: Int) -> Int {
        let bands = [0, 25, 50, 75, 100]
        return bands.min(by: { abs($0 - value) < abs($1 - value) }) ?? 0
    }

    static func strings(_ value: Any?) -> [String] {
        if let one = string(value) { return one.isEmpty ? [] : [one] }
        return (value as? [Any] ?? []).compactMap { string($0).flatMap { $0.isEmpty ? nil : $0 } }
    }
}
