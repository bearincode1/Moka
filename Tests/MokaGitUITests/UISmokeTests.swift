import XCTest
import AppKit
import MokaCore
@testable import MokaGitUI

@MainActor final class UISmokeTests: XCTestCase {
    func testCommitRowsStayOneLineAndScrollSidewaysWhenNarrow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("docs/superpowers/specs/2026-12-05-roast-assets/dark-theme")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await GitOperations(root: root.path).git(["init", "-q"])
        for name in ["2026-12-05-roast-themes-redesign-design.md", "short.md"] {
            try "x".write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        _ = NSApplication.shared
        let panel = CommitPanel(ctx: GitContext(root: root.path, settings: AppSettings()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = panel
        func findOutline(in view: NSView) -> CommitOutlineView? {
            if let outline = view as? CommitOutlineView { return outline }
            return view.subviews.lazy.compactMap { findOutline(in: $0) }.first
        }
        let outline = try XCTUnwrap(findOutline(in: panel))
        let clip = try XCTUnwrap(outline.enclosingScrollView?.contentView)
        panel.reload()
        let deadline = ContinuousClock.now + .seconds(5)
        while outline.numberOfRows < 4 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(outline.numberOfRows, 4)
        guard outline.numberOfRows == 4 else { return }
        XCTAssertEqual(outline.enclosingScrollView?.hasHorizontalScroller, true)
        for width in [280, 720, 280] {
            window.setContentSize(NSSize(width: width, height: 600))
            panel.layoutSubtreeIfNeeded()
            outline.layoutSubtreeIfNeeded()
            for row in 0..<4 {
                XCTAssertEqual(outline.rect(ofRow: row).height, UI.Control.row, accuracy: 0.5, "row \(row) at \(width)")
                let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? ChangeCell)
                cell.layoutSubtreeIfNeeded()
                // Shown in full on one line: never squeezed below the width the text needs.
                XCTAssertGreaterThanOrEqual(cell.name.frame.width + 0.5, cell.name.intrinsicContentSize.width, "row \(row) at \(width)")
                XCTAssertLessThanOrEqual(cell.name.frame.height, UI.Control.row)
            }
            if width == 280 {
                ViewSnapshot.write(panel, size: panel.frame.size, dark: true, name: "commit-narrow")
                XCTAssertGreaterThan(outline.frame.width, clip.bounds.width, "long rows scroll sideways")
            } else {
                XCTAssertEqual(outline.frame.width, clip.bounds.width, accuracy: 1, "no sideways scroll when everything fits")
            }
        }
    }

    /// The rows are measured when the tree is rebuilt, not on a later pass: until then the column kept the width of the
    /// collapsed tree, so long names were squeezed (and the smoke test above failed whenever it looked too soon).
    func testRebuiltRowsAreMeasuredAtOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("docs/superpowers/specs/2026-12-05-roast-assets/dark-theme")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await GitOperations(root: root.path).git(["init", "-q"])
        try "x".write(to: directory.appendingPathComponent("2026-12-05-roast-themes-redesign-design.md"),
                      atomically: true, encoding: .utf8)

        _ = NSApplication.shared
        let panel = CommitPanel(ctx: GitContext(root: root.path, settings: AppSettings()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = panel
        func find<T: NSView>(_ type: T.Type, in view: NSView, where match: (T) -> Bool = { _ in true }) -> T? {
            if let v = view as? T, match(v) { return v }
            for sub in view.subviews { if let v = find(type, in: sub, where: match) { return v } }
            return nil
        }
        let outline = try XCTUnwrap(find(CommitOutlineView.self, in: panel))
        let clip = try XCTUnwrap(outline.enclosingScrollView?.contentView)
        let group = try XCTUnwrap(find(NSButton.self, in: panel) { $0.toolTip == "Group by Directory" })
        panel.reload()
        let deadline = ContinuousClock.now + .seconds(5)
        while outline.numberOfRows < 3 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(outline.numberOfRows, 3)

        group.performClick(nil)   // flat list, then by directory again: two synchronous rebuilds
        group.performClick(nil)
        XCTAssertEqual(outline.numberOfRows, 3)
        XCTAssertGreaterThan(outline.frame.width, clip.bounds.width, "the long row widens the outline")
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: 2, makeIfNecessary: true) as? ChangeCell)
        cell.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(cell.name.frame.width + 0.5, cell.name.intrinsicContentSize.width)
    }

    func testToolWindowLoadsStatus() async throws {
        let base = (NSTemporaryDirectory() + "moka-gitui-ui-\(UUID().uuidString)" as NSString).resolvingSymlinksInPath
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let ops = GitOperations(root: base)
        try await ops.git(["init", "-q", "-b", "main"])
        try "x\n".write(toFile: base + "/f.txt", atomically: true, encoding: .utf8)
        _ = NSApplication.shared
        let w = GitToolWindow(worktreePath: base, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = w
        w.layoutSubtreeIfNeeded()
        w.showLogTab(); w.showBranchesTab(); w.showCommitTab()
        w.refresh()
        try await Task.sleep(nanoseconds: 600_000_000)
        w.layoutSubtreeIfNeeded()
    }

    func testDiffWindowBuilds() {
        _ = NSApplication.shared
        let c = DiffWindowController(title: "t", leftTitle: "a", left: "1\n2\n3\n", rightTitle: "b", right: "1\nX\n3\n4\n",
                                     language: .plain, settings: AppSettings())
        c.window?.contentView?.layoutSubtreeIfNeeded()
        let diff = c.window?.contentView as? FileDiffView
        XCTAssertNotNil(diff)
        diff?.nextChange(); diff?.nextChange(); diff?.previousChange()
    }
}
