import XCTest
import AppKit
import MokaCore
import MokaGit
@testable import MokaGitUI

/// Folio II pass over the Git screens: one code path for every theme. Commit is the primary button (⌘↩), Commit and
/// Push… the secondary one; toolbars use Folio icon buttons; tabs sit on a 37 pt header; diff tints, ref pills and file
/// glyphs come from the theme's roles.
@MainActor final class GitScreensRoastTests: XCTestCase {

    private func repo() throws -> String {
        let base = (NSTemporaryDirectory() + "moka-git-folio-\(UUID().uuidString)" as NSString).resolvingSymlinksInPath
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        return base
    }

    private func all(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(all) }

    func testCommitButtonsArePrimaryAndSecondary() throws {
        let base = try repo(); defer { try? FileManager.default.removeItem(atPath: base) }
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let panel = CommitPanel(ctx: GitContext(root: base, settings: AppSettings()))
                let b = panel.commitButtonsForTesting
                XCTAssertEqual(b.count, 2)
                XCTAssertTrue(b.allSatisfy { !$0.isHidden })
                let commit = b.first { $0.title == "Commit" }
                XCTAssertEqual(commit?.style, .primary)
                XCTAssertEqual(commit?.keyEquivalent, "\r")
                XCTAssertEqual(commit?.keyEquivalentModifierMask, [.command])
                let push = b.first { $0.title == "Commit and Push…" }
                XCTAssertEqual(push?.style, .secondary)
                XCTAssertEqual(push?.keyEquivalent, "")
                let t = ChromeTheme.current(for: commit!)
                XCTAssertEqual(commit?.colors().fill, t.action)
                XCTAssertEqual(commit?.colors().text, t.actionText)
                XCTAssertEqual(push?.colors().fill, t.document)
            }
        }
    }

    func testCommitButtonsFollowEnabledState() throws {
        let base = try repo(); defer { try? FileManager.default.removeItem(atPath: base) }
        let panel = CommitPanel(ctx: GitContext(root: base, settings: AppSettings()))
        XCTAssertTrue(panel.commitButtonsForTesting.allSatisfy { !$0.isEnabled }, "nothing staged: all disabled")
    }

    func testToolbarsUseFolioIconButtons() throws {
        let base = try repo(); defer { try? FileManager.default.removeItem(atPath: base) }
        RoastTestTheme.with(dark: true, roast: true) {
            let diff = FileDiffView(title: "t", leftTitle: "a", left: "1\n", rightTitle: "b", right: "2\n", language: .plain, settings: AppSettings())
            XCTAssertTrue(all(diff).contains { $0 is FolioIconButton })
            let branches = BranchesPanel(ctx: GitContext(root: base, settings: AppSettings()))
            XCTAssertTrue(all(branches).contains { $0 is FolioIconButton })
            XCTAssertFalse(all(branches).contains { $0 is RoastButton })
            let commit = CommitPanel(ctx: GitContext(root: base, settings: AppSettings()))
            XCTAssertFalse(all(commit).contains { $0 is RoastButton }, "no twin controls left")
        }
    }

    func testToolWindowTabsAreAFolioStrip() throws {
        let base = try repo(); defer { try? FileManager.default.removeItem(atPath: base) }
        let w = GitToolWindow(worktreePath: base, settings: AppSettings())
        let strip = all(w).compactMap { $0 as? FolioTabStrip }.first
        XCTAssertEqual(strip?.buttons.map(\.title), ["Commit", "Log", "Branches"])
        XCTAssertEqual(strip?.buttons[0].attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, UI.Font.ui(13, .semibold))
    }

    func testDiffAndRefColoursComeFromTheTheme() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let t = ChromeTheme.current()
                XCTAssertEqual(FileDiffView.color(.added, in: t), t.meadow.withAlphaComponent(dark ? 0.14 : 0.11))
                XCTAssertEqual(FileDiffView.color(.removed, in: t), t.poppy.withAlphaComponent(dark ? 0.15 : 0.09))
                XCTAssertNil(FileDiffView.color(.same, in: t))
                XCTAssertEqual(RefLabel(name: "main", kind: .head).color(in: t), t.accent)
                XCTAssertEqual(RefLabel(name: "origin/main", kind: .remote).color(in: t), t.plum)
                XCTAssertEqual(FileIcon.color(for: .php, in: t), t.plum)
            }
        }
    }

    func testSnapshots() async throws {
        let base = try repo(); defer { try? FileManager.default.removeItem(atPath: base) }
        let ops = GitOperations(root: base)
        try await ops.git(["init", "-q", "-b", "main"])
        try await ops.git(["config", "user.email", "t@example.test"])
        try await ops.git(["config", "user.name", "Tester"])
        try FileManager.default.createDirectory(atPath: base + "/src/Billing", withIntermediateDirectories: true)
        try "<?php\nreturn 1;\n".write(toFile: base + "/src/Billing/InvoiceTotals.php", atomically: true, encoding: .utf8)
        try "# Billing\n".write(toFile: base + "/README.md", atomically: true, encoding: .utf8)
        try await ops.git(["add", "-A"])
        try await ops.git(["commit", "-q", "-m", "Round invoice totals once"])
        try await ops.git(["branch", "agent/fix-invoice-rounding"])
        try "<?php\nreturn round(1);\n".write(toFile: base + "/src/Billing/InvoiceTotals.php", atomically: true, encoding: .utf8)
        try "{}\n".write(toFile: base + "/composer.json", atomically: true, encoding: .utf8)
        try await ops.git(["add", "src/Billing/InvoiceTotals.php"])
        _ = NSApplication.shared
        for dark in [true, false] {
            let tag = "\(dark ? "dark" : "light")-roast"
            var window: GitToolWindow!
            var win: NSWindow!
            RoastTestTheme.with(dark: dark, roast: true) {
                window = GitToolWindow(worktreePath: base, settings: AppSettings())
                win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
                win.isReleasedWhenClosed = false
                win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                win.contentView = window
            }
            for (i, name) in ["commit", "log", "branches"].enumerated() {
                RoastTestTheme.with(dark: dark, roast: true) {
                    switch i { case 1: window.showLogTab(); case 2: window.showBranchesTab(); default: window.showCommitTab() }
                }
                try await Task.sleep(nanoseconds: 700_000_000)
                RoastTestTheme.with(dark: dark, roast: true) {
                    window.layoutSubtreeIfNeeded()
                    ViewSnapshot.write(window, size: NSSize(width: 520, height: 520), dark: dark, name: "screen-git-\(name)-\(tag)")
                }
            }
            RoastTestTheme.with(dark: dark, roast: true) {
                win.contentView = nil; win.close()
                let diff = FileDiffView(title: "InvoiceTotals.php", leftTitle: "HEAD", left: "<?php\n$amount = 0;\nforeach ($lines as $line) {\n    $amount += round($line->net);\n}\nreturn $amount;\n",
                                        rightTitle: "Working tree", right: "<?php\n$amount = 0;\nforeach ($lines as $line) {\n    $amount += $line->net;\n    $amount += $line->tax;\n}\nreturn (int) round($amount);\n",
                                        language: .php, settings: AppSettings())
                ViewSnapshot.write(diff, size: NSSize(width: 760, height: 320), dark: dark, name: "screen-git-diff-\(tag)")
            }
        }
    }
}
