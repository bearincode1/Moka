import XCTest
import AppKit
@testable import MokaApp
import MokaCore
import MokaGitUI

/// The Git tool's diffs show in the editor area (over the active editor, tab strip still usable), not in a window.
@MainActor
final class GitDiffInEditorTests: XCTestCase {
    private var root = ""
    private var record: ProjectRecord!
    private var controllers: [ProjectWindowController] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "git-diff-editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try "a\n".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
        try "b\n".write(toFile: root + "/b.txt", atomically: true, encoding: .utf8)
        record = ProjectRecord(name: "git-diff", rootPath: root)
    }

    override func tearDown() async throws {
        for c in controllers {
            for key in [c.leftToolKey, c.rightToolKey] { UserDefaults.standard.removeObject(forKey: key) }
            c.close()
        }
        controllers = []
        let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
        for suffix in [".json", "-agents", "-tasks"] {
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    private func controller() -> ProjectWindowController {
        let c = ProjectWindowController(project: record)
        controllers.append(c)
        c.switchToWorktree(path: root)
        return c
    }

    private func request(_ name: String = "a.txt") -> GitDiffRequest {
        GitDiffRequest(path: root + "/" + name, title: name, leftTitle: "HEAD", left: "a\n", rightTitle: "Working Copy", right: "A\n")
    }

    func testDiffShowsOverTheEditorAndSurvivesRefreshes() throws {
        let c = controller()
        c.openFile(root + "/a.txt")
        let doc = try XCTUnwrap(c.current.activeDocument)
        c.showGitDiff(request())
        let preview = try XCTUnwrap(c.gitDiffPreview)
        XCTAssertTrue(preview.isDescendant(of: c.editorArea), "shown in the editor area, not a window")
        XCTAssertTrue(doc.editor.isHidden, "the diff replaces the editor's view")
        c.refreshEditorArea()
        XCTAssertTrue(preview.isDescendant(of: c.editorArea), "an editor refresh keeps the diff")
        XCTAssertTrue(doc.editor.isHidden)
        c.showGitDiff(request("b.txt"))
        XCTAssertTrue(c.gitDiffPreview === preview, "the next file reuses the view")
        XCTAssertEqual(preview.request?.title, "b.txt")
    }

    func testTheDiffFollowsTheFileOnDisk() async throws {
        let c = controller()
        let path = root + "/a.txt"
        c.showGitDiff(GitDiffRequest(path: path, title: "a.txt", leftTitle: "HEAD", left: "a\n", rightTitle: "Working Copy", right: "a\n",
                                     reload: { ("a\n", (try? String(contentsOfFile: path, encoding: .utf8)) ?? "") }))
        try "a\nnew\n".write(toFile: path, atomically: true, encoding: .utf8)
        c.filesChanged([path])
        for _ in 0..<100 where c.gitDiffPreview?.request?.right != "a\nnew\n" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(c.gitDiffPreview?.request?.right, "a\nnew\n")
    }

    func testCloseButtonRestoresTheEditor() throws {
        let c = controller()
        c.openFile(root + "/a.txt")
        let doc = try XCTUnwrap(c.current.activeDocument)
        c.showGitDiff(request())
        let preview = try XCTUnwrap(c.gitDiffPreview)
        preview.cancelOperation(nil)
        XCTAssertNil(c.gitDiffPreview)
        XCTAssertNil(preview.superview)
        XCTAssertFalse(doc.editor.isHidden, "the editor is back")
    }

    func testOpeningAFileClosesTheDiff() throws {
        let c = controller()
        c.showGitDiff(request())
        let preview = try XCTUnwrap(c.gitDiffPreview)
        c.openFile(root + "/b.txt")
        XCTAssertNil(c.gitDiffPreview)
        XCTAssertNil(preview.superview)
        XCTAssertEqual(c.current.activeDocument?.path, root + "/b.txt")
    }

    func testOpenInEditorOpensTheFile() throws {
        let c = controller()
        c.showGitDiff(request("b.txt"))
        try XCTUnwrap(c.gitDiffPreview).onOpenFile?(root + "/b.txt", 1)
        XCTAssertNil(c.gitDiffPreview)
        XCTAssertEqual(c.current.activeDocument?.path, root + "/b.txt")
    }

    func testSelectingATabClosesTheDiff() throws {
        let c = controller()
        c.openFile(root + "/a.txt")
        c.showGitDiff(request())
        c.editorArea.onSelect?(0)
        XCTAssertNil(c.gitDiffPreview)
    }

    func testSwitchingWorktreeClosesTheDiff() throws {
        let other = canonicalPath(NSTemporaryDirectory() + "git-diff-editor-other-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: other) }
        let c = controller()
        c.showGitDiff(request())
        c.switchToWorktree(path: other)
        XCTAssertNil(c.gitDiffPreview, "the diff belongs to the worktree it came from")
    }
}
