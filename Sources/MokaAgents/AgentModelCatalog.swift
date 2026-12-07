import Foundation
import MokaCore

/// The models an ACP profile's agent advertises. The list last seen for a profile is remembered in UserDefaults, so a
/// model can be chosen before any session of that agent has connected; `discover` asks the agent itself.
public enum AgentModelCatalog {
    private static func key(_ profileID: String) -> String { "IDEm.advertisedModels.\(profileID)" }

    /// Models the profile's agent advertised the last time a session of it connected; empty when never seen.
    public static func advertised(profileID: String) -> [AgentConfigChoice] {
        guard let rows = UserDefaults.standard.array(forKey: key(profileID)) as? [[String: String]] else { return [] }
        return rows.compactMap { r in
            guard let v = r["value"] else { return nil }
            return AgentConfigChoice(value: v, name: r["name"] ?? v, description: r["description"])
        }
    }

    /// Remembers the model choices of an agent's session config.
    public static func cache(profileID: String, options: [AgentConfigOption]) {
        guard let opt = options.first(where: { $0.category.lowercased() == "model" }), !opt.options.isEmpty else { return }
        let rows: [[String: String]] = opt.options.map {
            var r = ["value": $0.value, "name": $0.name]
            if let d = $0.description { r["description"] = d }
            return r
        }
        UserDefaults.standard.set(rows, forKey: key(profileID))
    }

    /// Uses an ACP session with no prompt, transcript or worktree to obtain the profile's advertised models, and
    /// remembers them. Empty when the agent advertises none, does not start, or is not an ACP agent.
    public static func discover(profile: AgentProfile, cwd: String) async -> [AgentConfigChoice] {
        guard profile.runner != .xalHeadless else { return [] }
        let client = ACPClient(profile: profile, cwd: cwd)
        client.readOnly = true
        defer { client.stop() }
        do {
            try await client.start()
            _ = try await raceTimeout(15, onTimeout: {
                JSONRPCError(code: -32001, message: "Agent did not respond to session/new within 15 s")
            }) { try await client.newSession() }
        } catch {
            return []
        }
        let options = await MainActor.run { client.configOptions }
        cache(profileID: profile.id, options: options)
        return advertised(profileID: profile.id)
    }
}
