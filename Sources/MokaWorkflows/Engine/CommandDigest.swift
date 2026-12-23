import Foundation

/// What a step that ran a test command hands on (its output, `{{id.output}}`, a review's checks): one line when it
/// passed; when it failed, the lines that look like failures, in order and without repeats, then the last lines; when
/// it timed out, the last lines. At most `maxLines` lines and `maxCharacters` characters (the size a review's brief
/// keeps of a check). The full output is stored next to it.
enum CommandDigest {
    static let tailLines = 20
    static let maxLines = 80
    static let maxCharacters = 4_000

    private static let failureWords = try! NSRegularExpression(
        pattern: #"\b(errors?|fail|fails|failed|failures?|failing|assert\w*|fatal|exceptions?|\w+(Error|Exception)|traceback|panic(ked)?)\b|[✗✘×❌●]|^\s*E\s{2,}|^not ok\b"#,
        options: [.caseInsensitive])
    /// "0 failures", "no errors": summaries of a clean run, not failures.
    private static let noFailures = try! NSRegularExpression(
        pattern: #"\b(0|no)\s+(failures?|errors?|failed|failing)\b|\(0 unexpected\)"#, options: [.caseInsensitive])

    /// A line that reports a test that passed or began, whose name may well hold a failure word ("✓ shows an error").
    private static let passing = try! NSRegularExpression(
        pattern: #"^(?:[✓✔√☑]|PASS\b|ok\b|--- PASS\b)|\b(?:passed|started)\b(?: after)?[^a-z]*(?:m?s|sec(?:ond)?s?)?[).]*$"#,
        options: [.caseInsensitive])
    /// "3 failed, 10 passed (1.2m)": a count of failures makes a summary one, whatever it ends on.
    private static let failureCount = try! NSRegularExpression(
        pattern: #"\b[1-9]\d*\s+(?:failed|failures?|errors?|failing)\b"#, options: [.caseInsensitive])

    static func make(command: String, exitCode: Int32, timedOut: Bool, timeoutSec: Int, output: String) -> String {
        let header: String
        if timedOut {
            header = "timed out after \(timeoutSec) s · \(command)"
        } else if exitCode == 0 {
            return "passed (exit 0) · \(command)"
        } else {
            header = "failed (exit \(exitCode)) · \(command)"
        }
        var lines = output.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        let tail = Array(lines.suffix(tailLines))
        var failures: [String] = []
        if !timedOut {
            var seen: Set<String> = []
            for line in lines where looksLikeFailure(line) && seen.insert(line).inserted {
                failures.append(line)
                if failures.count == maxLines { break } // no more would fit
            }
        }
        return fit(header: header, failures: failures, tail: tail)
    }

    /// The last lines of a command's output, for a node that hands on what it printed.
    static func tail(_ output: String, lines: Int = 200) -> String {
        var start = output.endIndex
        for _ in 0..<lines {
            guard let nl = output[..<start].lastIndex(of: "\n") else { return output }
            start = nl
        }
        return String(output[output.index(after: start)...])
    }

    static func looksLikeFailure(_ line: String) -> Bool {
        let range = NSRange(line.startIndex..., in: line)
        if passing.firstMatch(in: line, range: range) != nil, failureCount.firstMatch(in: line, range: range) == nil { return false }
        let cleaned = noFailures.stringByReplacingMatches(in: line, range: range, withTemplate: "")
        return failureWords.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) != nil
    }

    /// Drops failure lines from the end, then tail lines from the front, until the digest fits; a single line still too
    /// long is cut.
    private static func fit(header: String, failures: [String], tail: [String]) -> String {
        var failures = failures
        var tail = tail
        func joined() -> [String] { [header] + failures + (tail.isEmpty ? [] : ["Last lines:"] + tail) }
        func size(_ l: [String]) -> Int { l.reduce(0) { $0 + $1.count } + max(l.count - 1, 0) }
        while !failures.isEmpty, joined().count > maxLines || size(joined()) > maxCharacters { failures.removeLast() }
        while tail.count > 1, size(joined()) > maxCharacters { tail.removeFirst() }
        var text = joined().joined(separator: "\n")
        if text.count > maxCharacters { text = String(text.prefix(maxCharacters - 1)) + "…" }
        return text
    }
}
