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
    case turnEnded
    case turnFailed(String)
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
        case "turn_ended": return .turnEnded
        case "turn_failed":
            guard let message = string("message") else { throw XalJSONLParseError.invalidEvent(type) }
            return .turnFailed(message)
        case "turn_interrupted": return .turnInterrupted
        case "error":
            guard let message = string("message") else { throw XalJSONLParseError.invalidEvent(type) }
            return .error(message)
        default: return .ignored
        }
    }
}
