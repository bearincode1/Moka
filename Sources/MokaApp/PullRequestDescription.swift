import AppKit
import IDEmCore
import IDEmAgents
import IDEmWorkflows

/// The material the Finish sheet's PR writer works from, and the agent that writes it.
extension ProjectWindowController {
    /// What IDEm knows about `session`'s change: its run's request, artifacts and checks when it is a run's anchor,
    /// else the session's own messages; then the files changed since the session's base.
    func pullRequestContext(for session: UUID) async -> PRContext {
        guard let m = agentManager, let rec = m.sessions.first(where: { $0.id == session }) else {
            return PRContext(agentName: "agent")
        }
        let agentName = m.profile(rec.profileID)?.name ?? rec.profileID
        var c: PRContext
        if let runner = workflowRunner, let run = runner.runs.first(where: { $0.anchorSession == session }) {
            c = Self.runContext(run, agentName: agentName, output: { runner.output(run.id, key: $0) },
                                readFile: { try? String(contentsOfFile: $0, encoding: .utf8) })
            if c.task == nil { c.task = rec.taskOrigin }
        } else {
            c = Self.sessionContext(rec, items: m.transcript(session).items, agentName: agentName)
        }
        if let base = await Self.sessionBase(rec) {
            let change = await Self.changeSummary(worktree: rec.worktreePath, base: base)
            c.files = change.files
            c.diffStat = change.stat
        }
        return c
    }

    /// A fresh writer each call (the sheet stops it when it closes): the `pr-writer` role's agent when Workflows is on,
    /// else the default profile; nil when there is no profile.
    func pullRequestWriterAgent() -> PRWriterAgent? {
        let role = workflowRunner == nil ? nil : workflowLibrary?.role("pr-writer")
        guard let choice = Self.pullRequestWriterChoice(role: role, settings: settings, projectSettings: projectSettings)
        else { return nil }
        return ACPPRWriterAgent(profile: choice.profile, model: choice.model)
    }

    /// The writer's profile and model: `role` resolved as a launch resolves roles (this project's choice for it, the
    /// role file, the default profile), or the default profile without a role.
    static func pullRequestWriterChoice(role: WorkflowRole?, settings: AppSettings, projectSettings: ProjectSettings,
                                        profiles: [AgentProfile]? = nil) -> (profile: AgentProfile, model: String?)? {
        let profiles = profiles ?? settings.effectiveAgentProfiles
        let fallback = profiles.contains { $0.id == settings.defaultAgentProfileID } ? settings.defaultAgentProfileID
            : (profiles.first?.id ?? "")
        var id = fallback
        var model: String?
        if let role {
            let resolved = RoleResolver.resolve(role: role, stepProfile: nil, stepModel: nil,
                                                projectSetting: projectSettings.workflowRoleAgents[role.id],
                                                defaultProfile: fallback,
                                                profileExists: { p in profiles.contains { $0.id == p } },
                                                profileName: { p in profiles.first { $0.id == p }?.name ?? p })
            id = resolved.profileID
            model = resolved.model
        }
        guard let profile = profiles.first(where: { $0.id == id }) else { return nil }
        return (profile, model)
    }

    /// A plain session's material: its first message as the request, every message of the user's, the agent's last.
    static func sessionContext(_ rec: AgentSessionRecord, items: [TranscriptItem], agentName: String) -> PRContext {
        var c = PRContext(task: rec.taskOrigin, agentName: agentName)
        for item in items {
            switch item {
            case .user(_, let text, _):
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { c.userMessages.append(t) }
            case .agent(_, let text):
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { c.lastAgentMessage = t }
            default: break
            }
        }
        c.request = c.userMessages.first
        return c
    }

    /// A run's material: its request input, the artifacts it wrote (read from its worktree; missing files and paths
    /// outside it are left out), what the first review asked for, and every verdict and command result in order.
    static func runContext(_ run: WorkflowRun, agentName: String, output: (String) -> String?,
                           readFile: (String) -> String?) -> PRContext {
        let request = run.inputs["request"] ?? run.inputs.keys.sorted().compactMap { run.inputs[$0] }.first { !$0.isEmpty }
        var c = PRContext(request: request, task: run.taskOrigin, agentName: agentName)
        if let worktree = run.worktree {
            for name in run.artifacts.keys.sorted() {
                guard let path = run.artifacts[name], let full = contained(path, in: worktree),
                      let text = readFile(full), !text.isEmpty else { continue }
                c.artifacts.append(PRArtifact(name: name, text: text))
            }
        }
        c.specFolder = run.artifacts.keys.sorted().lazy.compactMap { specFolder(run.artifacts[$0] ?? "") }.first
        let finished = run.executions.values
            .filter { $0.verdict != nil || $0.exitCode != nil }
            .sorted { ($0.endedAt ?? .distantPast, $0.key) < ($1.endedAt ?? .distantPast, $1.key) }
        if let first = finished.first(where: { $0.verdict == .changesRequested }),
           let text = output(first.key)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            c.artifacts.append(PRArtifact(name: "first review (\(first.nodeID))", text: text))
        }
        c.checks = finished.map { e in
            let pass = e.pass.map { " (pass \($0))" } ?? ""
            if let v = e.verdict { return "\(e.nodeID)\(pass): \(verdictText(v))" }
            let code = e.exitCode ?? 0
            return "\(e.nodeID)\(pass): " + (code == 0 ? "passed" : "failed (exit \(code))")
        }
        return c
    }

    /// The files changed in `worktree` since `base` (commits, uncommitted and untracked files), and the diff's stat.
    /// Nothing when the worktree is gone or git fails.
    static func changeSummary(worktree: String, base: String) async -> (files: [String], stat: String?) {
        guard FileManager.default.fileExists(atPath: worktree),
              let changed = try? await Shell.run("git", ["diff", "--name-only", base], cwd: worktree), changed.succeeded
        else { return ([], nil) }
        var files = Set(lines(changed.stdout))
        if let untracked = try? await Shell.run("git", ["ls-files", "--others", "--exclude-standard"], cwd: worktree),
           untracked.succeeded {
            files.formUnion(lines(untracked.stdout))
        }
        let stat = try? await Shell.run("git", ["diff", "--stat", base], cwd: worktree)
        let statText = stat.flatMap { $0.succeeded ? $0.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
        return (files.sorted(), statText?.isEmpty == false ? statText : nil)
    }

    /// The commit the session's change starts from: the one it was started at, else where its branch left its base.
    private static func sessionBase(_ rec: AgentSessionRecord) async -> String? {
        if let b = rec.baseCommit, !b.isEmpty { return b }
        guard FileManager.default.fileExists(atPath: rec.worktreePath),
              let r = try? await Shell.run("git", ["merge-base", rec.baseBranch, "HEAD"], cwd: rec.worktreePath), r.succeeded
        else { return nil }
        let sha = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    private static func lines(_ s: String) -> [String] {
        s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// `path` as a full path when it is inside `worktree`; nil when it leaves it.
    private static func contained(_ path: String, in worktree: String) -> String? {
        let root = (worktree as NSString).standardizingPath
        let full = ((path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)) as NSString).standardizingPath
        return full.hasPrefix(root + "/") ? full : nil
    }

    /// `openspec/changes/<id>` when `path` lies in one.
    private static func specFolder(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let i = parts.firstIndex(of: "openspec"), i + 2 < parts.count, parts[i + 1] == "changes",
              parts[i + 2] != "archive" else { return nil }
        return parts[i...(i + 2)].joined(separator: "/")
    }

    private static func verdictText(_ v: Verdict) -> String {
        switch v {
        case .approved: return "approved"
        case .changesRequested: return "changes requested"
        case .passed: return "passed"
        case .failed: return "failed"
        }
    }
}
