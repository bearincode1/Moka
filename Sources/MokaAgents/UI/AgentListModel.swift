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

/// A session's state in broad terms: what needs attention, what is busy.
public enum SessionGroup: String, CaseIterable, Sendable {
    case needsYou = "Needs you"
    case working = "Working"
    case readyForReview = "Ready for review"
    case idle = "Idle"
    case done = "Done"

    public static func group(of status: SessionStatus) -> SessionGroup {
        switch status {
        case .needsApproval, .asking, .needsInput: return .needsYou
        case .starting, .working: return .working
        case .doneUnreviewed: return .readyForReview
        case .idle, .failed: return .idle
        case .done: return .done
        }
    }
}

/// Which sessions the list shows: the recent and live ones, or every one.
public enum SessionListMode: String, Codable, Sendable { case recent, history }

/// What the Agents list shows: one flat list, newest first, under the source filter and search. Pure; the panel
/// renders it.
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

    /// How long a quiet session stays in Recent after its last activity.
    public static let recentWindow: TimeInterval = 3 * 24 * 3600

    /// A session that is running or waiting for the user: always in Recent, however old.
    public static func isLive(_ status: SessionStatus) -> Bool {
        status == .starting || status == .working || status.needsUser
    }

    /// The listed sessions, most recent activity first. Recent keeps the last `recentWindow` plus anything live;
    /// History keeps everything.
    public func rows(mode: SessionListMode, now: Date = Date()) -> [AgentSessionRecord] {
        sessions.filter(visible)
            .filter { mode == .history || Self.isLive($0.status) || now.timeIntervalSince($0.lastActivity) <= Self.recentWindow }
            .sorted { $0.lastActivity > $1.lastActivity }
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
