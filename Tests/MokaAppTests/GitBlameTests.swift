import XCTest
import AppKit
@testable import MokaApp
import MokaCore
import MokaEditor
@testable import MokaGitUI

/// Git Blame plugin: annotation text, the gutter menu, stale results and the jump to a line's commit.
@MainActor
final class GitBlameTests: XCTestCase {
    private var root = ""
    private var storeDir: URL!
    private var controllers: [ProjectWindowController] = []
    private var commitSha = ""

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "git-blame-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        storeDir = URL(fileURLWithPath: root + "-store", isDirectory: true)
        let ops = GitOperations(root: root)
        for a in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "Tester"],
                  ["config", "commit.gpgsign", "false"]] {
            _ = try await ops.git(a)
        }
        try "one\ntwo\n".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
        try await ops.stage(["a.txt"])
        try await ops.commit(message: "Add a")
        commitSha = try await ops.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try "new\n".write(toFile: root + "/u.txt", atomically: true, encoding: .utf8)
    }

    override func tearDown() async throws {
        for c in controllers {
            for key in [c.leftToolKey, c.rightToolKey] { UserDefaults.standard.removeObject(forKey: key) }
            c.close()
        }
        controllers = []
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(at: storeDir)
    }

    /// A window on the repository with its own settings store, so the user's real settings stay untouched. Agents is
    /// off: with it on, a window on a git repository leaves xctest's main thread inside a finished task, and the next
    /// window test in the process aborts ("freed pointer was not the last allocation"), on main too.
    private func controller() async -> ProjectWindowController {
        let environment = AppEnvironment(store: ProjectStore(baseURL: storeDir.appendingPathComponent("app-data")))
        environment.update { $0.enabledPlugins.remove(.agents) }
        let c = ProjectWindowController(project: ProjectRecord(name: "git-blame", rootPath: root), environment: environment)
        controllers.append(c)
        await c.bootstrapTask?.value
        return c
    }

    private func waitFor(_ what: String, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func open(_ c: ProjectWindowController, _ name: String) throws -> Document {
        c.openFile(root + "/" + name)
        return try XCTUnwrap(c.current.activeDocument)
    }

    func testAnnotationFormat() {
        let d = Date(timeIntervalSince1970: 1763424000) // 2025-11-18 UTC
        let lines = [BlameLine(line: 0, sha: "abc1234", author: "Yusifli Abdullayev", date: d, summary: "Fix toc",
                               fullSha: "abc1234" + String(repeating: "0", count: 33)),
                     BlameLine(line: 1, sha: "0000000", author: "Not Committed Yet", date: d, summary: "",
                               fullSha: String(repeating: "0", count: 40))]
        let a = BlameAnnotations.make(lines, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(a[0]?.text, "18.11.25 Yusifli Abdullayev")
        XCTAssertEqual(a[0]?.group, lines[0].fullSha)
        XCTAssertTrue(a[0]!.tooltip.contains("abc1234") && a[0]!.tooltip.contains("Fix toc"))
        XCTAssertNil(a[1])
    }

    /// Every scenario in one window on one repository.
    func testBlameInTheProjectWindow() async throws {
        let c = await controller()
        let doc = try open(c, "a.txt")
        try await waitFor("blame") { c.blameCache[doc.path] != nil }

        // The menu toggles the column, which starts hidden.
        XCTAssertNil(doc.editor.gutterAnnotations, "the column starts hidden")
        var menu = c.gutterMenu(for: doc, line: 0, onAnnotation: false)
        let item = try XCTUnwrap(menu.items.first { $0.title == "Annotate with Git Blame" })
        XCTAssertTrue(item.isEnabled)
        XCTAssertEqual(item.state, .off)
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertTrue(c.settings.blameAnnotations)
        XCTAssertEqual(doc.editor.gutterAnnotations?[0]?.text.hasSuffix("Tester"), true)

        // On an annotation: show the commit, or copy its hash.
        menu = c.gutterMenu(for: doc, line: 0, onAnnotation: true)
        XCTAssertEqual(menu.items.map(\.title).filter { !$0.isEmpty },
                       ["Annotate with Git Blame", "Show Commit in Log", "Copy Revision Hash"])
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Copy Revision Hash"))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), commitSha)

        // A result older than the latest request is dropped.
        c.blameGeneration[doc.path] = 99
        c.applyBlameResult(path: doc.path, generation: 98, lines: [])
        XCTAssertEqual(c.blameCache[doc.path]?.isEmpty, false, "the older result did not overwrite the newer one")

        // Blame follows the buffer: an unsaved new line is not committed, and has no annotation.
        doc.editor.text = "zero\none\ntwo\n"
        c.loadBlame(doc)
        try await waitFor("re-blame") { c.blameCache[doc.path]?.count == 3 }
        XCTAssertEqual(c.blameCache[doc.path]?[0]?.isUncommitted, true)
        XCTAssertEqual(c.blameCache[doc.path]?[1]?.fullSha, commitSha)
        XCTAssertNil(doc.editor.gutterAnnotations?[0])
        XCTAssertNotNil(doc.editor.gutterAnnotations?[1])

        // An edit that shifts lines blanks the column and the status bar until the next blame, and drops any blame
        // already running for the older text.
        try await waitFor("annotations") { doc.editor.gutterAnnotations?[1] != nil }
        c.loadBlame(doc)                                   // in flight for the text before the edit
        doc.editor.text = "zero\nzero\none\ntwo\n"
        c.documentTextChanged(doc)
        XCTAssertEqual(doc.editor.gutterAnnotations, [:], "shifted annotations are not shown")
        XCTAssertEqual(c.statusBar.blame.stringValue, "")
        try await Task.sleep(nanoseconds: 600_000_000)      // the older blame has landed; the new one is debounced
        XCTAssertEqual(doc.editor.gutterAnnotations, [:], "the older blame was dropped")
        try await waitFor("re-blame after the pause") { doc.editor.gutterAnnotations?[2] != nil }
        XCTAssertNil(doc.editor.gutterAnnotations?[1])

        // Clicking an annotation opens its commit in the Log, with the file selected.
        c.showBlameCommit(doc, line: 2)
        try await waitFor("commit in Log") { c.gitPanel?.logPanelForTests.selectedCommitSha == self.commitSha }
        try await waitFor("file in commit") { c.gitPanel?.logPanelForTests.selectedFilePath == "a.txt" }

        // An untracked file: the item is disabled, there is no column and no status-bar blame.
        let untracked = try open(c, "u.txt")
        try await Task.sleep(nanoseconds: 500_000_000)
        menu = c.gutterMenu(for: untracked, line: 0, onAnnotation: false)
        XCTAssertEqual(menu.items.first { $0.title == "Annotate with Git Blame" }?.isEnabled, false)
        XCTAssertNil(untracked.editor.gutterAnnotations)
        XCTAssertEqual(c.statusBar.blame.stringValue, "")

        // The plugin turned off hides the column and the menu.
        c.environment.update { $0.enabledPlugins.remove(.gitBlame) }
        c.settingsChanged()
        XCTAssertNil(doc.editor.gutterAnnotations)
        XCTAssertNil(doc.editor.gutterMenuProvider?(0, false))
    }
}
