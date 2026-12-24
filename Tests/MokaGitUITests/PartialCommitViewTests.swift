import XCTest
import AppKit
import MokaCore
import MokaGit
@testable import MokaGitUI

/// The boxes beside the changes of a diff, the Commit tab's own, and its conflicts, against a real repository.
@MainActor final class PartialCommitViewTests: XCTestCase {
    private var root = ""
    private var ops: GitOperations { GitOperations(root: root) }
    private let old = "a\nb\nc\nd\ne\nf\ng\nh\n", new = "a\nB\nc\nd\ne\nf\nnew 1\nnew 2\ng\nh\n"

    override func setUp() async throws {
        _ = NSApplication.shared
        for key in ["Moka.diffShowsWholeFile", "Moka.diffIgnoresWhitespace", "Moka.diffViewerMode"] { UserDefaults.standard.removeObject(forKey: key) }
        root = (NSTemporaryDirectory() + "moka-partial-\(UUID().uuidString)" as NSString).resolvingSymlinksInPath
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        for a in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"], ["config", "commit.gpgsign", "false"]] {
            try await ops.git(a)
        }
        try await commit("a.txt", old, "first")
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: root) }

    private func write(_ name: String, _ text: String) throws { try text.write(toFile: root + "/" + name, atomically: true, encoding: .utf8) }
    private func commit(_ name: String, _ text: String, _ message: String) async throws {
        try write(name, text)
        try await ops.stage([name])
        try await ops.commit(message: message)
    }
    private func waitFor(_ what: String, _ cond: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(8)
        while !cond() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(cond(), what)
    }
    private func outline(in view: NSView) -> CommitOutlineView? {
        (view as? CommitOutlineView) ?? view.subviews.lazy.compactMap { self.outline(in: $0) }.first
    }
    private func node(_ path: String, in o: NSOutlineView) -> CommitNode? {
        (0..<o.numberOfRows).compactMap { o.item(atRow: $0) as? CommitNode }.first { $0.entry?.path == path }
    }
    private func select(_ path: String, in o: NSOutlineView) {
        guard let row = (0..<o.numberOfRows).first(where: { (o.item(atRow: $0) as? CommitNode)?.entry?.path == path }) else { return XCTFail("no row for \(path)") }
        o.selectRowIndexes([row], byExtendingSelection: false)
    }
    private func viewer(staged: String?, mode: FileDiffView.Mode) -> FileDiffView {
        let v = FileDiffView(title: "a.txt", leftTitle: "HEAD", left: old, rightTitle: "Working Copy", right: new, language: .plain, settings: AppSettings())
        v.mode = mode
        v.staged = staged
        return v
    }
    private func boxes(_ v: FileDiffView) -> [Int: NSControl.StateValue] {
        var all: [Int: NSControl.StateValue] = [:]
        for row in 0..<20 { if let b = v.box(atRow: row), b.stays { all[row] = b.state } }
        return all
    }

    // MARK: Boxes

    func testEachChangeHasABoxAndItsLinesHaveOneOncePartIsIn() {
        // Rows side by side: a, b|B, c, d, e, f, new 1, new 2, g, h.
        let v = viewer(staged: old, mode: .sideBySide)
        XCTAssertEqual(boxes(v), [1: .off, 6: .off])
        XCTAssertNotNil(v.rightGutter.box); XCTAssertNil(v.leftGutter.box)
        var given: [PartialChanges] = []
        v.onInclude = { given.append($0) }
        v.toggleBox(atRow: 1)
        XCTAssertEqual(boxes(v), [1: .on, 6: .off])
        XCTAssertEqual(given.last?.text, "a\nB\nc\nd\ne\nf\ng\nh\n")
        v.toggleBox(atRow: 7)
        XCTAssertEqual(boxes(v), [1: .on, 6: .mixed, 7: .on])
        XCTAssertEqual(given.last?.text, "a\nB\nc\nd\ne\nf\nnew 2\ng\nh\n")
        XCTAssertEqual(v.titlesForTesting[1], "Working Copy · 1 of 2 changes in the commit")
        v.toggleBox(atRow: 6)
        XCTAssertEqual(given.last?.state, .all)
        v.toggleBox(atRow: 6, lineOnly: true)
        XCTAssertEqual(given.last?.text, "a\nB\nc\nd\ne\nf\nnew 2\ng\nh\n")
        v.toggleBox(atRow: 0)
        XCTAssertEqual(given.count, 4, "an unchanged row has none")
    }

    func testUnifiedBoxesAreInTheOnlyPane() {
        // a, -b, +B, c, d, e, f, +new 1, +new 2
        let v = viewer(staged: "a\nB\nc\nd\ne\nf\ng\nh\n", mode: .unified)
        XCTAssertEqual(boxes(v), [1: .on, 7: .off])
        XCTAssertNotNil(v.leftGutter.box); XCTAssertNil(v.rightGutter.box)
        v.mode = .sideBySide
        XCTAssertEqual(boxes(v), [1: .on, 6: .off], "the same after another way to draw it")
        XCTAssertNil(v.leftGutter.box); XCTAssertNotNil(v.rightGutter.box)
    }

    func testNoBoxesWhereChangesAreHiddenOrThereIsNoIndex() {
        let v = viewer(staged: nil, mode: .sideBySide)
        XCTAssertEqual(boxes(v), [:]); XCTAssertNil(v.rightGutter.box)
        v.staged = old
        v.ignoresWhitespace = true
        XCTAssertEqual(boxes(v), [:]); XCTAssertNil(v.rightGutter.box)
        v.ignoresWhitespace = false
        XCTAssertEqual(boxes(v).count, 2)
        v.show(title: "b", leftTitle: "", left: "1\n", rightTitle: "", right: "2\n", language: .plain)
        XCTAssertEqual(boxes(v), [:], "another file, whose index nobody gave")
    }

    // MARK: Commit tab

    func testAChangeIsCommittedByItself() async throws {
        try write("a.txt", new)
        let ctx = GitContext(root: root, settings: AppSettings())
        let preview = GitDiffPreview(settings: AppSettings())
        ctx.onShowDiff = { preview.show($0) }
        let panel = CommitPanel(ctx: ctx), o = try XCTUnwrap(outline(in: panel))
        panel.reload()
        try await waitFor("listed") { node("a.txt", in: o) != nil }
        select("a.txt", in: o)
        let diff = preview.diffForTesting
        diff.mode = .sideBySide   // tests in other processes share the remembered one
        try await waitFor("the diff has its boxes") { boxes(diff) == [1: .off, 6: .off] }
        diff.toggleBox(atRow: 1)
        diff.toggleBox(atRow: 7)
        diff.toggleBox(atRow: 7)
        await preview.settleForTesting()
        let index = await ops.fileAt(ref: "", path: "a.txt")
        XCTAssertEqual(index, "a\nB\nc\nd\ne\nf\ng\nh\n", "the clicks are written in their order")
        XCTAssertEqual(boxes(diff), [1: .on, 6: .off])
        try await waitFor("part of the file") { node("a.txt", in: o)?.state == .mixed }
        XCTAssertEqual(preview.request?.rightTitle, "Working Copy")

        // Someone else stages the rest.
        try await ops.stage(["a.txt"])
        await preview.refresh()
        XCTAssertEqual(boxes(diff), [1: .on, 6: .on])
        diff.toggleBox(atRow: 1); diff.toggleBox(atRow: 6)
        await preview.settleForTesting()
        let entry = try await ops.status().first
        XCTAssertEqual(entry.map { "\($0.index)\($0.worktree)" }, " M")
    }

    func testConflictsHaveTheirOwnGroupAndNoBox() async throws {
        try await ops.createBranch(name: "feature")
        try await commit("a.txt", old.replacingOccurrences(of: "b\n", with: "theirs\n"), "theirs")
        try await ops.checkout(branch: "main")
        try await commit("a.txt", old.replacingOccurrences(of: "b\n", with: "mine\n"), "mine")
        let ctx = GitContext(root: root, settings: AppSettings())
        var stopped: [String] = [], opened: [String] = []
        ctx.onConflicts = { title, count, _ in stopped.append("\(title) \(count)") }
        ctx.onShowDiff = { _ in }
        ctx.onResolveConflicts = { opened.append($0) }
        let panel = CommitPanel(ctx: ctx), o = try XCTUnwrap(outline(in: panel)), ops = ops
        await ctx.run("Merge", mayConflict: true) { try await ops.merge(branch: "feature") }
        XCTAssertEqual(stopped, ["Merge 1"])
        panel.reload()
        try await waitFor("listed") { node("a.txt", in: o) != nil }
        XCTAssertEqual(node("a.txt", in: o)?.group, .conflicts)
        XCTAssertEqual(panel.noticeForTesting?.message, "Merging feature: 1 file has conflicts")
        XCTAssertEqual(panel.noticeForTesting?.proceed.isEnabled, false)
        select("a.txt", in: o)
        XCTAssertEqual(opened, [root + "/a.txt"])
        let menu = NSMenu()
        panel.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title),
                       ["Resolve Conflicts", "Take Yours", "Take Theirs", "Mark as Resolved", "Open File", "Show History", "Rollback…", "Copy Path"])

        let take = try XCTUnwrap(menu.items.first { $0.title == "Take Theirs" })
        _ = panel.perform(take.action, with: take)
        // The file is written before the index: wait for the index.
        let end = ContinuousClock.now + .seconds(8)
        while try await ops.status().contains(where: \.isConflicted), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(try String(contentsOfFile: root + "/a.txt", encoding: .utf8).contains("theirs\n"))
        panel.reload()
        try await waitFor("nothing left") { panel.noticeForTesting?.message == "Merging feature: no conflicts left" }
        XCTAssertEqual(panel.noticeForTesting?.proceed.isEnabled, true)
        panel.noticeForTesting?.onContinue?()
        while await ops.operation() != nil, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        panel.reload()
        try await waitFor("the merge is done") { panel.noticeForTesting == nil }
        let head = try await ops.log(limit: 1).first
        XCTAssertEqual(head?.parents.count, 2)
    }

    func testTheNoticeSaysWhatIsLeft() {
        XCTAssertNil(OperationNotice.text(nil, conflicts: 0))
        XCTAssertEqual(OperationNotice.text(nil, conflicts: 2), "2 files have conflicts: resolve them before you commit")
        XCTAssertEqual(OperationNotice.text(GitOperation(kind: .rebase, name: "feature", step: 2, steps: 5), conflicts: 1),
                       "Rebasing feature (2 of 5): 1 file has conflicts")
        XCTAssertEqual(OperationNotice.text(GitOperation(kind: .rebase, name: "feature", step: 1, steps: 1), conflicts: 0),
                       "Rebasing feature: no conflicts left")
    }

    // MARK: History

    func testTheHistoryOfAFileShowsWhatEachCommitDidToIt() async throws {
        try await ops.git(["mv", "a.txt", "b.txt"])
        try await ops.commit(message: "renamed")
        try await commit("other.txt", "x\n", "unrelated")
        try await commit("b.txt", new, "second")
        try write("b.txt", "now\n")
        let tool = GitToolWindow(worktreePath: root, settings: AppSettings())
        var requests: [GitDiffRequest] = []
        tool.onShowDiff = { requests.append($0) }
        func tables(_ v: NSView) -> [NSTableView] { ((v as? NSTableView).map { [$0] } ?? []) + v.subviews.flatMap(tables) }
        let table = try XCTUnwrap(tables(tool.logPanelForTests).first)
        tool.showHistory(of: root + "/b.txt")
        try await waitFor("three commits") { table.numberOfRows == 3 }
        table.selectRowIndexes([0], byExtendingSelection: false)
        try await waitFor("its diff") { requests.count == 1 }
        XCTAssertEqual(requests[0].title, "b.txt")
        XCTAssertEqual([requests[0].left, requests[0].right], [old, new])
        XCTAssertEqual(requests[0].step?(true), true, "on to the commit before")
        XCTAssertEqual(table.selectedRow, 1)
        try await waitFor("the rename") { requests.count == 2 }
        XCTAssertEqual([requests[1].left, requests[1].right], [old, old])
        _ = requests[1].step?(true)
        try await waitFor("the first commit") { requests.count == 3 }
        XCTAssertEqual(requests[2].title, "a.txt", "by the name it had")
        XCTAssertEqual(requests[2].step?(true), false)

        let first = try await ops.fileHistory("b.txt", limit: 9)[2].commit
        tool.logPanelForTests.compareWithWorkingCopy(first)
        try await waitFor("the comparison") { requests.count == 4 }
        XCTAssertEqual([requests[3].left, requests[3].right], [old, "now\n"])

        let sha = try await ops.git(["rev-parse", "HEAD~1"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let found = await tool.showCommit(sha: sha, path: nil)
        XCTAssertTrue(found)
        XCTAssertNil(tool.logPanelForTests.historyPath, "a commit is looked for among all of them")
    }
}
