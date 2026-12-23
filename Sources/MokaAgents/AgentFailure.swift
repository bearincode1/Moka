import Foundation

/// Why an agent could not finish a turn, read from the error it answered the prompt with.
public struct AgentFailure: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The account's quota is used up; nothing works until it resets (`resetsAt`, when the agent says it).
        case usageLimit
        /// A passing problem between the agent and its model (overloaded, a dropped connection): trying again may work.
        case transient
        /// The agent needs the user to sign in.
        case signIn
        /// Anything else. Not tried again: nothing says it would help.
        case other
    }

    public var kind: Kind
    /// What to show: the agent's own words, without protocol noise ("Internal error").
    public var message: String
    public var resetsAt: Date?
    /// The agent gave no reason at all ("Internal error"): one more try is worth it, and tells a hiccup from a fault.
    public var isUnexplained = false

    public init(kind: Kind, message: String, resetsAt: Date? = nil) {
        self.kind = kind; self.message = message; self.resetsAt = resetsAt
    }

    public init(_ error: Error, now: Date = Date()) {
        guard let rpc = error as? JSONRPCError else {
            self.init(kind: .other, message: error.localizedDescription)
            return
        }
        let data = rpc.data as? [String: Any]
        let message = Self.message(rpc.message, data: rpc.data)
        let errorKind = data?["errorKind"] as? String
        let limit = data?["rateLimit"] as? [String: Any]

        // -32003 is the protocol's "Quota exceeded".
        if rpc.code == -32003 || errorKind == "billing_error"
            || (errorKind == "rate_limit" && limit?["status"] as? String == "rejected")
            || Self.matches(message, Self.limitWords) {
            let reset = Self.date(data?["resetsAt"]) ?? Self.date(limit?["resetsAt"]) ?? Self.resetTime(in: message, now: now)
            self.init(kind: .usageLimit, message: message, resetsAt: reset)
        } else if errorKind == "authentication_failed" || errorKind == "oauth_org_not_allowed"
                    || Self.matches(message, Self.signInWords) {
            self.init(kind: .signIn, message: message)
        } else if ["overloaded", "rate_limit", "server_error"].contains(errorKind) || Self.matches(message, Self.transientWords) {
            self.init(kind: .transient, message: message)
        } else {
            self.init(kind: .other, message: message)
            isUnexplained = rpc.code == -32603 && Self.generic.contains(message.lowercased())
        }
    }

    // MARK: Text

    private static let generic: Set<String> = ["internal error", "error", "unknown error", ""]

    /// The error's message, or the detail attached to it when the message says nothing.
    private static func message(_ message: String, data: Any?) -> String {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("internal error:") {
            text = String(text.dropFirst("internal error:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard generic.contains(text.lowercased()) else { return text }
        return detail(data) ?? (text.isEmpty ? "The agent reported an error without saying which." : text)
    }

    private static func detail(_ data: Any?) -> String? {
        if let text = data as? String {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : String(t.prefix(2000))
        }
        guard let d = data as? [String: Any] else { return nil }
        for key in ["details", "message", "error", "reason"] {
            if let found = detail(d[key]) { return found }
        }
        return nil
    }

    private static let limitWords = #"usage limit|hit your limit|(?:5-hour|five-hour|hourly|daily|weekly|monthly|session|spend(?:ing)?) limit|quota (?:exceeded|exhausted)|insufficient_quota|out of (?:extra usage|credits)"#
    private static let signInWords = #"authentication required|not logged in|run /login|login expired|please (?:log|sign) in"#
    private static let transientWords = #"overloaded|in use by another|socket connection was closed|stream (?:disconnected|timed out|failed|closed)|connection (?:reset|refused|error|timed out)|econnreset|etimedout|enotfound|eai_again|fetch failed|network error|bad gateway|service unavailable|temporarily unavailable|too many requests|(?:error|status|http)(?: code)?:? ?(?:429|5\d\d)\b"#

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: Reset time

    /// An ISO 8601 text or Unix seconds.
    private static func date(_ value: Any?) -> Date? {
        if let seconds = value as? NSNumber, seconds.doubleValue > 0 { return Date(timeIntervalSince1970: seconds.doubleValue) }
        guard let text = value as? String else { return nil }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: text) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: text)
    }

    /// "resets 9:30am (Europe/Berlin)": the next time that clock shows it. Nil for anything with a date in it.
    private static func resetTime(in text: String, now: Date) -> Date? {
        let pattern = #"resets?(?: at)? (\d{1,2})(?::(\d{2}))? ?(am|pm)?(?: \(([A-Za-z0-9_+\-/]+)\))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func group(_ i: Int) -> String? { Range(m.range(at: i), in: text).map { String(text[$0]) } }
        guard var hour = group(1).flatMap(Int.init) else { return nil }
        let half = group(3)?.lowercased()
        guard half != nil || group(2) != nil else { return nil }
        if let half {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (half == "pm" ? 12 : 0)
        }
        let minute = group(2).flatMap(Int.init) ?? 0
        guard hour < 24, minute < 60 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        if let name = group(4) {
            guard let zone = TimeZone(identifier: name) else { return nil }
            calendar.timeZone = zone
        }
        return calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime)
    }
}
