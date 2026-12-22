import XCTest
import AppKit
import MokaCore
import MokaGit
@testable import MokaGitUI

/// The Commit tab shows a file's diff in the host's editor area (through `onShowDiff`), not in a separate window.
@MainActor final class CommitDiffPreviewTests: XCTestCase {
    private var base = ""

    override func setUp() async throws {
        base = (NSTemporaryDirectory() + "moka-commit-diff-\(UUID().uuidString)" as NSString).resolvingSymlinksInPath
        try FileManager.default.createDirectory(atPath: base + "/src", withIntermediateDirectories: true)
        let ops = GitOperations(root: base)
        try await ops.git(["init", "-q", "-b", "main"])
        try await ops.git(["config", "user.email", "t@example.com"])
        try await ops.git(["config", "user.name", "T"])
        try "one\n".write(toFile: base + "/src/a.txt", atomically: true, encoding: .utf8)
        try await ops.git(["add", "."])
        try await ops.git(["commit", "-q", "-m", "init"])
        try "two\n".write(toFile: base + "/src/a.txt", atomically: true, encoding: .utf8)
        _ = NSApplication.shared
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: base) }

    private func outline(in view: NSView) -> CommitOutlineView? {
        if let o = view as? CommitOutlineView { return o }
        return view.subviews.lazy.compactMap { self.outline(in: $0) }.first
    }

    private func waitFor(_ what: String, _ cond: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !cond() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(cond(), what)
    }

    private func fileRow(_ o: NSOutlineView) -> Int? {
        (0..<o.numberOfRows).first { (o.item(atRow: $0) as? CommitNode)?.isFile == true }
    }

    func testSelectingAFileShowsItsDiffInPlace() async throws {
        let ctx = GitContext(root: base, settings: AppSettings())
        var requests: [GitDiffRequest] = []
        ctx.onShowDiff = { requests.append($0) }
        let panel = CommitPanel(ctx: ctx)
        let o = try XCTUnwrap(outline(in: panel))
        panel.reload()
        try await waitFor("the change is listed") { fileRow(o) != nil }
        o.selectRowIndexes(IndexSet(integer: try XCTUnwrap(fileRow(o))), byExtendingSelection: false)
        try await waitFor("selecting the file shows its diff") { requests.count == 1 }
        let r = try XCTUnwrap(requests.first)
        XCTAssertEqual(r.path, base + "/src/a.txt")
        XCTAssertEqual(r.title, "src/a.txt")
        XCTAssertEqual(r.leftTitle, "HEAD")
        XCTAssertEqual(r.left, "one\n")
        XCTAssertEqual(r.rightTitle, "Working Copy")
        XCTAssertEqual(r.right, "two\n")
    }

    func testReloadKeepingTheSelectionDoesNotReopenTheDiff() async throws {
        let ctx = GitContext(root: base, settings: AppSettings())
        var count = 0
        ctx.onShowDiff = { _ in count += 1 }
        let panel = CommitPanel(ctx: ctx)
        let o = try XCTUnwrap(outline(in: panel))
        panel.reload()
        try await waitFor("the change is listed") { fileRow(o) != nil }
        o.selectRowIndexes(IndexSet(integer: try XCTUnwrap(fileRow(o))), byExtendingSelection: false)
        try await waitFor("selecting the file shows its diff") { count == 1 }
        panel.reload()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNotNil(o.selectedRowIndexes.first, "the selection survives the reload")
        XCTAssertEqual(count, 1, "restoring the selection must not show the diff again (the user may have closed it)")
    }

    func testContextShowDiffGoesToTheHostWhenOneIsSet() {
        let ctx = GitContext(root: base, settings: AppSettings())
        var got: GitDiffRequest?
        ctx.onShowDiff = { got = $0 }
        ctx.showDiff(path: base + "/src/a.txt", leftTitle: "abc1234", left: "x", rightTitle: "def5678", right: "y")
        XCTAssertEqual(got?.title, "src/a.txt")
        XCTAssertEqual(got?.leftTitle, "abc1234")
        XCTAssertEqual(got?.right, "y")
    }

    func testPreviewShowsTheRequestAndReportsClose() {
        let preview = GitDiffPreview(settings: AppSettings())
        var closed = false, opened: [String] = []
        preview.onClose = { closed = true }
        preview.onOpenFile = { opened.append("\($0):\($1)") }
        preview.show(GitDiffRequest(path: base + "/src/a.txt", title: "src/a.txt", leftTitle: "HEAD", left: "one\n",
                                    rightTitle: "Working Copy", right: "two\n"))
        XCTAssertEqual(preview.request?.title, "src/a.txt")
        XCTAssertEqual(preview.diffForTesting.changeCount, 1)
        preview.cancelOperation(nil)
        XCTAssertTrue(closed, "Escape closes the preview")
        preview.diffForTesting.openInEditor()
        XCTAssertEqual(opened, [base + "/src/a.txt:1"])
    }

    /// Past the last change of a file comes the next file of the Commit tab, as in every other review.
    func testSteppingPastTheLastChangeGoesToTheNextFileOfTheList() async throws {
        try "new\n".write(toFile: base + "/src/b.txt", atomically: true, encoding: .utf8)
        try await GitOperations(root: base).git(["add", "-N", "."])
        let ctx = GitContext(root: base, settings: AppSettings())
        let preview = GitDiffPreview(settings: AppSettings())
        ctx.onShowDiff = { preview.show($0) }
        let panel = CommitPanel(ctx: ctx)
        let o = try XCTUnwrap(outline(in: panel))
        panel.reload()
        try await waitFor("the changes are listed") { fileRow(o) != nil }
        o.selectRowIndexes(IndexSet(integer: try XCTUnwrap(fileRow(o))), byExtendingSelection: false)
        try await waitFor("the first file is on show") { preview.request?.title == "src/a.txt" }
        preview.diffForTesting.nextChange()
        try await waitFor("the next file follows") { preview.request?.title == "src/b.txt" }
        XCTAssertEqual((o.item(atRow: o.selectedRow) as? CommitNode)?.entry?.path, "src/b.txt", "the list follows")
        preview.diffForTesting.previousChange()
        try await waitFor("and back") { preview.request?.title == "src/a.txt" }
        XCTAssertEqual(preview.request?.atLastChange, true)
    }

    func testAMissingVersionIsEmptyAndAFailedReadIsNot() async throws {
        let ops = GitOperations(root: base)
        func version(_ ref: String, _ path: String, in ops: GitOperations) async -> String? { await ops.versionAt(ref: ref, path: path) }
        let there = await version("HEAD", "src/a.txt", in: ops), new = await version("HEAD", "src/b[1].txt", in: ops)
        let staged = await version("", "src/a.txt", in: ops), unstaged = await version("", "src/b.txt", in: ops)
        XCTAssertEqual([there, new, staged, unstaged], ["one\n", "", "one\n", ""])
        let folder = await version("HEAD", "src/a.txt", in: GitOperations(root: base + "/nowhere"))
        XCTAssertNil(folder, "Git could not say")

        try FileManager.default.createDirectory(atPath: base + "/fresh", withIntermediateDirectories: true)
        let fresh = GitOperations(root: base + "/fresh")
        try await fresh.git(["init", "-q"])
        let first = await version("HEAD", "a.txt", in: fresh)
        XCTAssertEqual(first, "", "nothing was committed yet")
    }

    func testTheLogStepsThroughTheFilesOfItsCommit() async throws {
        let ops = GitOperations(root: base)
        try "new\n".write(toFile: base + "/src/b.txt", atomically: true, encoding: .utf8)
        try await ops.git(["add", "."])
        try await ops.git(["commit", "-q", "-m", "second"])
        let ctx = GitContext(root: base, settings: AppSettings())
        let preview = GitDiffPreview(settings: AppSettings())
        ctx.onShowDiff = { preview.show($0) }
        let panel = LogPanel(ctx: ctx)
        func tables(_ v: NSView) -> [NSTableView] { ((v as? NSTableView).map { [$0] } ?? []) + v.subviews.flatMap(tables) }
        panel.reload()
        try await waitFor("the commits are listed") { tables(panel).contains { $0.numberOfRows == 2 } }
        try XCTUnwrap(tables(panel).first { $0.numberOfRows == 2 }).selectRowIndexes([0], byExtendingSelection: false)
        try await waitFor("its files are listed") { panel.showFileForTesting(0) }
        try await waitFor("the first file") { preview.request?.title == "src/a.txt" }
        XCTAssertEqual(preview.request?.left, "one\n")
        preview.diffForTesting.nextChange()
        try await waitFor("the next file") { preview.request?.title == "src/b.txt" }
        XCTAssertEqual(preview.request?.left, "", "it is new in that commit")
        XCTAssertEqual(preview.request?.step?(true), false, "the last one")
    }

    func testAFileThatCannotBeReadDoesNotLookDeleted() async throws {
        XCTAssertEqual(GitContext.readFile(base + "/gone.txt"), "", "deleted")
        XCTAssertEqual(GitContext.readFile(base + "/src/a.txt"), "two\n")
        XCTAssertNil(GitContext.readFile(base + "/src"), "there, but not a file to read")
        let preview = GitDiffPreview(settings: AppSettings())
        preview.show(GitDiffRequest(path: base + "/src", title: "src", leftTitle: "HEAD", left: "one\n", rightTitle: "Working Copy", right: nil))
        XCTAssertEqual(preview.diffForTesting.messageForTesting, UncomparedFile.unreadable.message)
    }
}

@MainActor final class GitDiffPreviewRefreshTests: XCTestCase {
    private final class Sides: @unchecked Sendable { var right = "two\n" }

    func testRefreshShowsWhatTheFileHoldsNow() async throws {
        let sides = Sides()
        let preview = GitDiffPreview(settings: AppSettings())
        preview.show(GitDiffRequest(path: "/r/a.txt", title: "a.txt", leftTitle: "HEAD", left: "one\n",
                                    rightTitle: "Working Copy", right: sides.right, reload: { ("one\n", sides.right) }))
        XCTAssertEqual(preview.diffForTesting.changeCount, 1)
        sides.right = "one\n"
        await preview.refresh()
        XCTAssertEqual(preview.request?.right, "one\n")
        XCTAssertEqual(preview.diffForTesting.changeCount, 0)
    }

    func testARefreshThatEndsAfterAnotherFileWasOpenedIsDropped() async throws {
        let preview = GitDiffPreview(settings: AppSettings())
        preview.show(GitDiffRequest(path: "/r/a.txt", title: "a.txt", leftTitle: "HEAD", left: "one\n", rightTitle: "Working Copy",
                                    right: "two\n", reload: { try? await Task.sleep(for: .milliseconds(100)); return ("one\n", "three\n") }))
        let refresh = Task { await preview.refresh() }
        try await Task.sleep(for: .milliseconds(20))
        preview.show(GitDiffRequest(path: "/r/b.txt", title: "b.txt", leftTitle: "HEAD", left: "b\n", rightTitle: "Working Copy", right: "B\n"))
        await refresh.value
        XCTAssertEqual(preview.request?.title, "b.txt")
        XCTAssertEqual(preview.request?.right, "B\n")
    }
}

/// File names in the change lists are coloured from the active theme's palette, not fixed IntelliJ colours.
@MainActor final class StatusColorThemeTests: XCTestCase {
    func testStatusColorsComeFromTheTheme() {
        for roast in [true, false] {
            for dark in [true, false] {
                RoastTestTheme.with(dark: dark, roast: roast) {
                    let t = ChromeTheme.current()
                    XCTAssertEqual(UIStyle.statusColor("A", in: t), t.meadow)
                    XCTAssertEqual(UIStyle.statusColor("M", in: t), t.lagoon)
                    XCTAssertEqual(UIStyle.statusColor("R", in: t), t.lagoon)
                    XCTAssertEqual(UIStyle.statusColor("?", in: t), t.poppy)
                    XCTAssertEqual(UIStyle.statusColor("C", in: t), t.tangerine)
                    XCTAssertEqual(UIStyle.statusColor("D", in: t), t.secondaryText)
                    XCTAssertEqual(UIStyle.statusColor("", in: t), t.text)
                }
            }
        }
    }

    func testFileStringUsesTheThemeColour() {
        RoastTestTheme.with(dark: true, roast: true) {
            let v = NSView()
            let t = ChromeTheme.current(for: v)
            let s = GitStyle.fileString(path: "src/a.txt", code: "A", in: v, showDir: false)
            XCTAssertEqual(s.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, t.meadow)
        }
    }
}
