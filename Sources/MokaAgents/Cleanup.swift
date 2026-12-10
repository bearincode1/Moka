import Foundation
import MokaCore
import MokaReview

/// After a session's pull/merge request is merged or closed: remove what the session left behind. And, when the user
/// deletes or discards a session whose request is still open, close it or leave it open and stop watching it.
extension Finisher {
    /// Whether Clean up offers deleting the remote branch by default: yes after a merge, no after a close.
    public static func defaultDeleteRemote(_ phase: ReviewPhase) -> Bool { phase == .merged }

    /// Merged or closed requests only: saves the history, removes the worktree and the local branch, and (when asked)
    /// the remote branch. A remote branch that is already gone is not a warning. Returns non-fatal warnings.
    public func cleanUp(_ id: UUID, deleteRemoteBranch: Bool) async throws -> [String] {
        guard let rec = manager.sessions.first(where: { $0.id == id }) else { throw SessionManagerError.unknownSession }
        guard let phase = rec.reviewPhase, phase != .inReview else {
            throw SessionManagerError.failed("The pull/merge request is still open. Clean up is offered once it is merged or closed.")
        }
        var warnings = try await manager.removeWorktree(id, branch: .force)
        manager.stopWatching(id)
        if deleteRemoteBranch, !manager.isInPlace(rec) {
            let r = try? await Shell.run("git", ["push", "origin", "--delete", rec.branch], cwd: mainWorktree)
            if let r, !r.succeeded, !r.stderr.contains("remote ref does not exist") {
                warnings.append("Could not delete the remote branch \(rec.branch): \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            } else if r == nil {
                warnings.append("Could not delete the remote branch \(rec.branch).")
            }
        }
        return warnings
    }

    /// The session is being deleted or discarded while its request is open: close the request when `close`, and stop
    /// watching it either way. Call before removing anything.
    public func letGoOfOpenRequest(_ id: UUID, close: Bool) async throws {
        guard let rec = manager.sessions.first(where: { $0.id == id }), let pr = rec.pr else { return }
        if close {
            let b: ReviewBackend
            if let given = backend { b = given }
            else if let detected = await ReviewBackendFactory.detect(worktree: mainWorktree, gitlabHost: manager.gitlabHost) { b = detected }
            else { throw SessionManagerError.failed("Could not detect a GitHub or GitLab remote, so #\(pr.number) was not closed.") }
            try await b.close(number: pr.number)
        }
        manager.stopWatching(id)
    }
}
