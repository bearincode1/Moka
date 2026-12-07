import Foundation
import MokaCore

/// Which kinds of sessions the Agents list shows. The list is for the sessions started from the panel (`mine`);
/// the others are shown on demand.
public struct SessionSources: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let mine = SessionSources(rawValue: 1 << 0)
    // 1 << 1 was Flows (removed); a saved set may still carry the bit, which no session matches.
    public static let workflows = SessionSources(rawValue: 1 << 2)
    /// Claude Code sessions that ran outside Moka.
    public static let outside = SessionSources(rawValue: 1 << 3)
    public static let `default`: SessionSources = [.mine]
}

public extension SessionOrigin {
    /// The filter source a session of this origin belongs to; nil for a flow's (Flows were removed: not listed).
    var source: SessionSources? {
        switch self {
        case .agents: return .mine
        case .flow: return nil
        case .workflow: return .workflows
        }
    }
}

/// The list's groups, in display order: what needs attention first.
public enum SessionGroup: String, CaseIterable, Sendable {
    case needsYou = "Needs you"
    case working = "Working"
    case readyForReview = "Ready for review"
    case idle = "Idle"
    case done = "Done"

    public static func group(of status: SessionStatus) -> SessionGroup {
        switch status {
        case .needsApproval, .needsInput: return .needsYou
        case .starting, .working: return .working
        case .doneUnreviewed: return .readyForReview
        case .idle, .failed: return .idle
        case .done: return .done
        }
    }
}

/// What the Agents list shows: groups, focus-mode tabs, and the source filter. Pure; the panel renders it.
public struct AgentListModel {
    public let sessions: [AgentSessionRecord]
    public let source: (AgentSessionRecord) -> SessionOrigin
    public let sources: SessionSources
    public let search: String

    public init(sessions: [AgentSessionRecord], source: @escaping (AgentSessionRecord) -> SessionOrigin,
                sources: SessionSources, search: String) {
        self.sessions = sessions; self.source = source; self.sources = sources; self.search = search
    }

    private func visible(_ r: AgentSessionRecord) -> Bool {
        guard let s = source(r).source, sources.contains(s) else { return false }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || r.title.localizedCaseInsensitiveContains(q)
    }

    /// Non-empty groups in display order, each most recent activity first.
    public func groups() -> [(SessionGroup, [AgentSessionRecord])] {
        let shown = sessions.filter(visible)
        return SessionGroup.allCases.compactMap { g in
            let recs = shown.filter { SessionGroup.group(of: $0.status) == g }.sorted { $0.lastActivity > $1.lastActivity }
            return recs.isEmpty ? nil : (g, recs)
        }
    }

    /// Focus-mode tabs: the listed sessions outside Done, in list order, plus the selected one wherever it is.
    public func tabs(selected: UUID?) -> [AgentSessionRecord] {
        var out = groups().filter { $0.0 != .done }.flatMap(\.1)
        if let selected, !out.contains(where: { $0.id == selected }), let r = sessions.first(where: { $0.id == selected }) {
            out.append(r)
        }
        return out
    }

    /// The filter with `r`'s source turned on, so a selected session is always listed.
    public func sourcesRevealing(_ r: AgentSessionRecord) -> SessionSources { sources.union(source(r).source ?? []) }

    /// Where a new session should work by default: the current checkout, unless another session there is busy
    /// (working or waiting for the user), whose title is returned so the draft can say why.
    public static func defaultIsolation(sessions: [AgentSessionRecord], currentRoot: String,
                                        isInPlace: (AgentSessionRecord) -> Bool) -> (isolate: Bool, busyTitle: String?) {
        let root = canonicalPath(currentRoot)
        let busy = sessions
            .filter { isInPlace($0) && canonicalPath($0.worktreePath) == root }
            .filter { [.needsYou, .working].contains(SessionGroup.group(of: $0.status)) }
            .max { $0.lastActivity < $1.lastActivity }
        return busy.map { (true, $0.title) } ?? (false, nil)
    }
}
