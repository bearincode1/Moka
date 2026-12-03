import Foundation
import IDEmCore
import IDEmGit

/// The reviewer's own copy of a request: a detached worktree at its head revision, so the editor can open the
/// request's files with language servers, the symbol index and the file tree.
public enum ReviewWorkspace {
    /// One directory per request and revision: `<root>/<project-id>/pr-<number>-<head8>`.
    public static func path(root: URL, projectID: String, number: Int, headSHA: String) -> String {
        root.appendingPathComponent(projectID, isDirectory: true)
            .appendingPathComponent("pr-\(number)-\(String(headSHA.prefix(8)))", isDirectory: true).path
    }

    /// Creates the worktree when it is not there yet and returns its path. The head revision must already be in the
    /// repository, which the review run guarantees.
    @discardableResult
    public static func ensure(projectRoot: String, root: URL, projectID: String, number: Int,
                              headSHA: String) async throws -> String {
        let path = self.path(root: root, projectID: projectID, number: number, headSHA: headSHA)
        if FileManager.default.fileExists(atPath: path + "/.git") { return path }
        guard let repo = await GitRepository.discover(path: projectRoot) else {
            throw ReviewEngineError.notARepository(projectRoot)
        }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: path) { try? FileManager.default.removeItem(atPath: path) }
        _ = try await repo.createWorktree(WorktreeCreateRequest(mode: .detached(headSHA), path: path),
                                          settings: ProjectSettings())
        return path
    }

    public static func remove(projectRoot: String, path: String) async {
        if let repo = await GitRepository.discover(path: projectRoot) {
            try? await repo.removeWorktree(path: path, force: true)
            try? await repo.prune()
        }
        try? FileManager.default.removeItem(atPath: path)
    }
}
