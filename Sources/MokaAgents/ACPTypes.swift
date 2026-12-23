import Foundation

public enum ContentBlock: Hashable {
    case text(String)
    case resourceLink(uri: String, name: String)
    case resource(uri: String, text: String, mimeType: String?)

    public var json: [String: Any] {
        switch self {
        case .text(let t):
            return ["type": "text", "text": t]
        case .resourceLink(let uri, let name):
            return ["type": "resource_link", "uri": uri, "name": name]
        case .resource(let uri, let text, let mime):
            var r: [String: Any] = ["uri": uri, "text": text]
            if let mime { r["mimeType"] = mime }
            return ["type": "resource", "resource": r]
        }
    }
}

public enum ToolKind: String {
    case read, edit, delete, move, search, execute, think, fetch, switch_mode, other
}

public enum ToolStatus: String {
    case pending, in_progress, completed, failed
}

public struct ToolCallInfo {
    public var id: String
    public var title: String
    public var kind: ToolKind
    public var status: ToolStatus
    public var locations: [(path: String, line: Int?)]
    public var diffs: [(path: String, oldText: String?, newText: String)] {
        didSet { diffRevision = UUID() }
    }
    public var text: String {
        didSet { textRevision = UUID() }
    }
    // Tool updates can replace content with the same byte count.
    private(set) var diffRevision = UUID()
    private(set) var textRevision = UUID()

    public init(id: String, title: String = "", kind: ToolKind = .other, status: ToolStatus = .pending,
                locations: [(path: String, line: Int?)] = [],
                diffs: [(path: String, oldText: String?, newText: String)] = [], text: String = "") {
        self.id = id; self.title = title; self.kind = kind; self.status = status
        self.locations = locations; self.diffs = diffs; self.text = text
    }

    /// Parses a `tool_call` update or the `toolCall` of a permission request. Lenient: missing fields get defaults.
    public init(json: [String: Any]) {
        self.init(id: json["toolCallId"] as? String ?? "")
        title = json["title"] as? String ?? ""
        kind = (json["kind"] as? String).flatMap(ToolKind.init(rawValue:)) ?? .other
        status = (json["status"] as? String).flatMap(ToolStatus.init(rawValue:)) ?? .pending
        locations = (json["locations"] as? [[String: Any]] ?? []).compactMap { l in
            guard let p = l["path"] as? String else { return nil }
            return (p, (l["line"] as? NSNumber)?.intValue)
        }
        var texts: [String] = []
        for item in json["content"] as? [[String: Any]] ?? [] {
            switch item["type"] as? String {
            case "diff":
                if let p = item["path"] as? String, let n = item["newText"] as? String {
                    diffs.append((p, item["oldText"] as? String, n))
                }
            case "content":
                if let t = (item["content"] as? [String: Any])?["text"] as? String { texts.append(t) }
            default: break
            }
        }
        text = texts.joined(separator: "\n")
    }
}

public enum SessionUpdate {
    case agentMessage(String)
    case agentThought(String)
    case userMessage(String)
    case toolCall(ToolCallInfo)
    case toolCallUpdate(id: String, patch: [String: Any])
    case plan([(content: String, status: String)])
    case currentMode(String)
    case configOptions([AgentConfigOption])
    case usage(UsageReport)
    case other(String)

    /// Parses the `update` object of a `session/update` notification. Never fails.
    public static func parse(_ u: [String: Any]) -> SessionUpdate {
        let kind = u["sessionUpdate"] as? String ?? ""
        let text = (u["content"] as? [String: Any])?["text"] as? String ?? ""
        switch kind {
        case "agent_message_chunk": return .agentMessage(text)
        case "agent_thought_chunk": return .agentThought(text)
        case "user_message_chunk": return .userMessage(text)
        case "tool_call": return .toolCall(ToolCallInfo(json: u))
        case "tool_call_update":
            var patch = u
            patch.removeValue(forKey: "sessionUpdate")
            return .toolCallUpdate(id: u["toolCallId"] as? String ?? "", patch: patch)
        case "plan":
            let entries = (u["entries"] as? [[String: Any]] ?? []).map {
                (content: $0["content"] as? String ?? "", status: $0["status"] as? String ?? "pending")
            }
            return .plan(entries)
        case "current_mode_update":
            return .currentMode(u["currentModeId"] as? String ?? "")
        case "config_option_update":
            return .configOptions(AgentConfigOption.parse(u["configOptions"] as? [[String: Any]] ?? []))
        case "usage_update":
            return .usage(UsageReport(json: u))
        default: return .other(kind)
        }
    }
}

public struct PermissionOption {
    public var id: String
    public var name: String
    public var kind: String  // allow_once | allow_always | reject_once | reject_always
    public init(id: String, name: String, kind: String) { self.id = id; self.name = name; self.kind = kind }

    /// The option an Allow button answers with: `allow_once`, else the first allow_*
    /// (or the first reject_*, preferring `reject_once`, for Deny).
    public static func preferred(in options: [PermissionOption], allow: Bool) -> String? {
        let prefix = allow ? "allow" : "reject"
        return (options.first { $0.kind == prefix + "_once" } ?? options.first { $0.kind.hasPrefix(prefix) })?.id
    }
}

public struct PermissionRequest {
    public var toolCall: ToolCallInfo
    public var options: [PermissionOption]
    public init(toolCall: ToolCallInfo, options: [PermissionOption]) { self.toolCall = toolCall; self.options = options }

    /// Parses the params of a `session/request_permission` request. Never fails.
    public static func parse(_ params: [String: Any]) -> PermissionRequest {
        let tc = ToolCallInfo(json: params["toolCall"] as? [String: Any] ?? [:])
        let opts = (params["options"] as? [[String: Any]] ?? []).compactMap { o -> PermissionOption? in
            guard let id = o["optionId"] as? String else { return nil }
            return PermissionOption(id: id, name: o["name"] as? String ?? id, kind: o["kind"] as? String ?? "")
        }
        return PermissionRequest(toolCall: tc, options: opts)
    }
}

public enum StopReason: String, Codable, Sendable {
    case end_turn, max_tokens, max_turn_requests, refusal, cancelled
}

public struct AgentConfigChoice: Equatable, Sendable {
    public var value: String
    public var name: String
    public var description: String?

    public init(value: String, name: String, description: String? = nil) {
        self.value = value
        self.name = name
        self.description = description
    }
}

/// A session-scoped ACP configuration option, such as a model or thinking effort.
public struct AgentConfigOption: Equatable, Sendable, Identifiable {
    public var id: String
    public var category: String
    public var name: String
    public var currentValue: String
    public var options: [AgentConfigChoice]

    public init(id: String, category: String, name: String, currentValue: String, options: [AgentConfigChoice]) {
        self.id = id
        self.category = category
        self.name = name
        self.currentValue = currentValue
        self.options = options
    }

    public init?(json: [String: Any]) {
        guard let id = json["id"] as? String,
              let currentValue = json["currentValue"] as? String else { return nil }
        self.init(id: id, category: json["category"] as? String ?? "",
                  name: json["name"] as? String ?? id, currentValue: currentValue,
                  options: (json["options"] as? [[String: Any]] ?? []).compactMap { choice in
                      guard let value = choice["value"] as? String else { return nil }
                      return AgentConfigChoice(value: value, name: choice["name"] as? String ?? value,
                                               description: choice["description"] as? String)
                  })
    }

    public static func parse(_ values: [[String: Any]]) -> [AgentConfigOption] {
        values.compactMap(AgentConfigOption.init(json:))
    }
}
