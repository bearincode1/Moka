import Foundation

public enum XalJSONLEvent: Equatable, Sendable {
    case sessionStarted(provider: String?, model: String?, thinking: String?)
    case userMessage(String)
    case assistantMessage(String)
    case textDelta(String)
    case reasoning(String)
    case toolStarted(callID: String, tool: String, title: String, readOnly: Bool)
    case toolFinished(callID: String, tool: String, title: String, output: String, readOnly: Bool)
    case stateChanged(String)
    /// `usage` is what the turn's provider requests reported, `context` the occupancy of the context window.
    case turnEnded(usage: TokenUsage?, context: ContextUsage?)
    case turnFailed(String, usage: TokenUsage?, context: ContextUsage?)
    case turnInterrupted
    case error(String)
    case ignored
}

public enum XalJSONLParseError: Error, LocalizedError {
    case malformedJSON
    case missingType
    case invalidEvent(String)

    public var errorDescription: String? {
        switch self {
        case .malformedJSON: "Malformed Xal JSONL event"
        case .missingType: "Xal JSONL event is missing its type"
        case .invalidEvent(let type): "Invalid Xal JSONL event: \(type)"
        }
    }
}

public enum XalJSONLParser {
    public static func parseLine(_ line: String) throws -> XalJSONLEvent {
        guard let data = line.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data),
              let object = value as? [String: Any] else { throw XalJSONLParseError.malformedJSON }
        guard let type = object["type"] as? String else { throw XalJSONLParseError.missingType }
        func string(_ key: String) -> String? { object[key] as? String }
        /// Every count in a report. Fractions are not counts and are passed over; a whole number that is negative or
        /// too large to sum safely rejects the whole report rather than leaving a field out and understating the turn.
        func counts(_ value: Any?) -> [String: Int]? {
            guard let o = value as? [String: Any] else { return nil }
            var result: [String: Int] = [:]
            for (key, raw) in o {
                guard let number = raw as? NSNumber else { continue }
                let d = number.doubleValue
                guard d.isFinite, d == d.rounded(.towardZero) else { continue }
                guard let n = TokenCount.reported(number) else { return nil }
                result[key] = n
            }
            return result
        }
        /// The turn's own counts: `totalInputTokens` includes the cached input, so a report without it falls back to
        /// the two cache counts.
        func usage(_ value: Any?) -> TokenUsage? {
            guard let c = counts(value), let output = c["outputTokens"] else { return nil }
            let read = c["cacheReadInputTokens"] ?? 0, write = c["cacheWriteInputTokens"] ?? 0
            guard let input = c["totalInputTokens"] ?? (c["cacheReadInputTokens"] != nil || c["cacheWriteInputTokens"] != nil
                                                        ? TokenCount.adding(read, write) : nil) else { return nil }
            return TokenUsage(input: input, output: output, cachedInput: read)
        }
        /// What the last provider request held in context: its input plus what it produced.
        func context(_ value: Any?) -> ContextUsage? {
            guard let c = counts(value), let input = c["totalInputTokens"] else { return nil }
            return ContextUsage(used: TokenCount.adding(input, c["outputTokens"] ?? 0))
        }
        switch type {
        case "session_started":
            return .sessionStarted(provider: string("provider"), model: string("model"), thinking: string("thinking"))
        case "user_message":
            guard let text = string("text") else { throw XalJSONLParseError.invalidEvent(type) }
            return .userMessage(text)
        case "assistant_message":
            guard let text = string("text") else { throw XalJSONLParseError.invalidEvent(type) }
            return .assistantMessage(text)
        case "text_delta":
            guard let text = string("text") ?? string("delta") else { throw XalJSONLParseError.invalidEvent(type) }
            return .textDelta(text)
        case "reasoning_summary", "reasoning":
            guard let text = string("text") ?? string("summary") else { throw XalJSONLParseError.invalidEvent(type) }
            return .reasoning(text)
        case "tool_started":
            guard let callID = string("callId"), let tool = string("tool"), let title = string("title") else {
                throw XalJSONLParseError.invalidEvent(type)
            }
            return .toolStarted(callID: callID, tool: tool, title: title, readOnly: object["readOnly"] as? Bool ?? false)
        case "tool_finished":
            guard let callID = string("callId"), let tool = string("tool"), let title = string("title"),
                  let output = string("output") else { throw XalJSONLParseError.invalidEvent(type) }
            return .toolFinished(callID: callID, tool: tool, title: title, output: output,
                                 readOnly: object["readOnly"] as? Bool ?? false)
        case "state_changed":
            guard let state = string("state") else { throw XalJSONLParseError.invalidEvent(type) }
            return .stateChanged(state)
        case "turn_ended": return .turnEnded(usage: usage(object["usage"]), context: context(object["context"]))
        case "turn_failed":
            guard let message = string("message") else { throw XalJSONLParseError.invalidEvent(type) }
            return .turnFailed(message, usage: usage(object["usage"]), context: context(object["context"]))
        case "turn_interrupted": return .turnInterrupted
        case "error":
            guard let message = string("message") else { throw XalJSONLParseError.invalidEvent(type) }
            return .error(message)
        default: return .ignored
        }
    }
}
