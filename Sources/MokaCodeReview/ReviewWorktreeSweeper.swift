import Foundation
import MokaCore

/// Removes review worktrees left behind by a crash or a force-quit. A review in progress is never older than its
/// timeout, so only entries that have not been touched for hours count as abandoned.
public enum ReviewWorktreeSweeper {
    public static let defaultMinimumAge: TimeInterval = 6 * 3600

    /// Best effort: a leftover directory is harmless, and the next launch tries again.
    public static func sweep(projectRoot: String, worktreeRoot: URL, projectID: String,
                             minimumAge: TimeInterval = defaultMinimumAge) async {
        let fm = FileManager.default
        let directory = worktreeRoot.appendingPathComponent(projectID, isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsSubdirectoryDescendants]) else { return }
        let now = Date()
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey]),
                  values.isDirectory == true, let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) >= minimumAge else { continue }
            // A crashed run may have left the worktree read-only.
            _ = try? await Shell.run("chmod", ["-R", "u+w", entry.path], cwd: nil)
            _ = try? await Shell.run("git", ["worktree", "remove", "--force", entry.path], cwd: projectRoot)
            try? fm.removeItem(at: entry)
        }
        _ = try? await Shell.run("git", ["worktree", "prune"], cwd: projectRoot)
    }
}
