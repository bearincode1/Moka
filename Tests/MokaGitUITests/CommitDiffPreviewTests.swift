import XCTest
import AppKit
import MokaCore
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
        var closed = false, opened: String?
        preview.onClose = { closed = true }
        preview.onOpenFile = { opened = $0 }
        preview.show(GitDiffRequest(path: base + "/src/a.txt", title: "src/a.txt", leftTitle: "HEAD", left: "one\n",
                                    rightTitle: "Working Copy", right: "two\n"))
        XCTAssertEqual(preview.request?.title, "src/a.txt")
        XCTAssertEqual(preview.diffForTesting.changeCount, 1)
        preview.cancelOperation(nil)
        XCTAssertTrue(closed, "Escape closes the preview")
        preview.openInEditor()
        XCTAssertEqual(opened, base + "/src/a.txt")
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
