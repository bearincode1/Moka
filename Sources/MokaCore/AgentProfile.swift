import Foundation

public struct AgentProfile: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var icon: String
    public var command: String
    public var args: [String]
    public var env: [String: String]
    public var installHint: String
    /// The repository instruction files this agent reads by itself; nil means the built-in default for its id.
    public var nativeInstructions: NativeInstructions?

    public var effectiveNativeInstructions: NativeInstructions { nativeInstructions ?? .builtIn(for: id) }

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
        AgentProfile(id: "opencode", name: "OpenCode", icon: "chevron.left.forwardslash.chevron.right", command: "opencode",
                     args: ["acp"], installHint: "Install OpenCode CLI and run `opencode auth login`"),
    ]
}
