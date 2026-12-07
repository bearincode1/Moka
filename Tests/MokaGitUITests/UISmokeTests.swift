import XCTest
import AppKit
import MokaCore
@testable import MokaGitUI

@MainActor final class UISmokeTests: XCTestCase {
    func testCommitRowsFitWrappedNamesAfterResize() async throws {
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
        panel.reload()
        let deadline = ContinuousClock.now + .seconds(5)
        while outline.numberOfRows < 4 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(outline.numberOfRows, 4)
        guard outline.numberOfRows == 4 else { return }
        panel.layoutSubtreeIfNeeded()
        let shortHeight = outline.rect(ofRow: 3).height
        for width in [280, 720, 280] {
            window.setContentSize(NSSize(width: width, height: 600))
            panel.layoutSubtreeIfNeeded()
            for row in [1, 2] { // Directory and long filename
                let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? ChangeCell)
                let height = outline.rect(ofRow: row).height
                XCTAssertGreaterThanOrEqual(height, cell.name.frame.height)
                if width == 280 {
                    XCTAssertGreaterThan(height, shortHeight)
                } else {
                    XCTAssertEqual(height, shortHeight, accuracy: 1)
                }
            }
        }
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
