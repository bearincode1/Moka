import XCTest
import AppKit
import IDEmCore
@testable import IDEmGitUI

@MainActor final class UISmokeTests: XCTestCase {
    func testToolWindowLoadsStatus() async throws {
        let base = (NSTemporaryDirectory() + "idem-gitui-ui-\(UUID().uuidString)" as NSString).resolvingSymlinksInPath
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
