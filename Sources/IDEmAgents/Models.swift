import Foundation

public struct AgentProfile: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var icon: String
    public var command: String
    public var args: [String]
    public var env: [String: String]
    public var installHint: String

    public init(id: String, name: String, icon: String, command: String, args: [String] = [],
                env: [String: String] = [:], installHint: String = "") {
        self.id = id; self.name = name; self.icon = icon; self.command = command
        self.args = args; self.env = env; self.installHint = installHint
    }

    public static let builtIns: [AgentProfile] = [
        AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "npx",
                     args: ["-y", "@agentclientprotocol/claude-agent-acp"],
                     installHint: "npm i -g @agentclientprotocol/claude-agent-acp (requires `claude` to be logged in)"),
        AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "npx",
                     args: ["-y", "@agentclientprotocol/codex-acp"],
                     installHint: "npm i -g @agentclientprotocol/codex-acp"),
        AgentProfile(id: "copilot", name: "GitHub Copilot", icon: "airplane", command: "copilot",
                     args: ["--acp"], installHint: "Install the GitHub Copilot CLI (`copilot`)"),
        AgentProfile(id: "gemini", name: "Gemini CLI", icon: "diamond", command: "gemini",
                     args: ["--experimental-acp"], installHint: "npm i -g @google/gemini-cli"),
    ]
}

public enum SessionStatus: String, Codable, Sendable {
    case starting, working, needsApproval, needsInput, idle, doneUnreviewed, done, failed

    public var needsUser: Bool { self == .needsApproval || self == .needsInput }
    public var isActive: Bool { self == .starting || self == .working || needsUser }
}

public enum FinishState: Codable, Hashable, Sendable {
    case none, mrOpened(String), merged, discarded
}

public struct DiffStat: Codable, Hashable, Sendable {
    public var added: Int
    public var removed: Int
    public var files: Int
    public init(added: Int, removed: Int, files: Int) { self.added = added; self.removed = removed; self.files = files }
}

public struct AgentSessionRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var profileID: String
    public var worktreePath: String
    public var branch: String
    public var baseBranch: String
    public var createdAt: Date
    public var lastActivity: Date
    public var status: SessionStatus
    public var agentSessionID: String?
    public var finish: FinishState
    public var unread: Bool
    public var reviewed: Bool
    public var interrupted: Bool
    public var diffStat: DiffStat?

    public init(id: UUID = UUID(), title: String, profileID: String, worktreePath: String, branch: String,
                baseBranch: String, createdAt: Date = Date(timeIntervalSince1970: Double(Int(Date().timeIntervalSince1970))),
                status: SessionStatus = .starting, agentSessionID: String? = nil, finish: FinishState = .none,
                unread: Bool = false, reviewed: Bool = false, interrupted: Bool = false, diffStat: DiffStat? = nil) {
        self.id = id; self.title = title; self.profileID = profileID; self.worktreePath = worktreePath
        self.branch = branch; self.baseBranch = baseBranch; self.createdAt = createdAt; self.lastActivity = createdAt
        self.status = status; self.agentSessionID = agentSessionID; self.finish = finish
        self.unread = unread; self.reviewed = reviewed; self.interrupted = interrupted; self.diffStat = diffStat
    }
}

public enum BranchNaming {
    public static func slug(_ title: String) -> String {
        var out = ""
        var lastDash = true
        for ch in title.lowercased() {
            if ch.isASCII, ch.isLetter || ch.isNumber { out.append(ch); lastDash = false }
            else if !lastDash { out.append("-"); lastDash = true }
        }
        var s = String(out.prefix(40))
        while s.hasSuffix("-") { s.removeLast() }
        return s.isEmpty ? "session" : s
    }

    public static func branch(for title: String, existing: Set<String>) -> String {
        let base = "agent/" + slug(title)
        if !existing.contains(base) { return base }
        var n = 2
        while existing.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }
}
