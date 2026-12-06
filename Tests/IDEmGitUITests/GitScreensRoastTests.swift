import XCTest
import AppKit
import IDEmCore
@testable import IDEmGitUI

/// Roast pass over the Git screens: the Commit panel's buttons, plus the Branches and Diff toolbars (which keep their
/// tinted SF Symbols because no enamel `ToolIcon` matches their actions).
@MainActor final class GitScreensRoastTests: XCTestCase {
    private let snapDir = "/private/tmp/claude-502/s/971029333651/scratchpad/snaps"

    private func repo() throws -> String {
        let base = (NSTemporaryDirectory() + "idem-git-roast-\(UUID().uuidString)" as NSString).resolvingSymlinksInPath
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        return base
    }

    private func visible(_ buttons: [NSButton]) -> [NSButton] { buttons.filter { !$0.isHidden } }

    func testCommitButtonsAreRoastButtonsUnderRoastAndFlatOtherwise() throws {
        let base = try repo(); defer { try? FileManager.default.removeItem(atPath: base) }
        let panel = CommitPanel(ctx: GitContext(root: base, settings: AppSettings()))
        RoastTestTheme.with(dark: true, roast: true) {
            panel.applyRoastButtons()
            let v = visible(panel.commitButtonsForTesting)
            XCTAssertEqual(v.count, 2)
            XCTAssertTrue(v.allSatisfy { $0 is RoastButton })
            let primary = v.compactMap { $0 as? RoastButton }.first { if case .primary(let s) = $0.kind { return s == "\u{2318}\u{21A9}" }; return false }
            XCTAssertNotNil(primary, "Commit is the primary button, labelled with its real shortcut")
            XCTAssertEqual(primary?.keyEquivalentModifierMask, [.command])
            XCTAssertEqual(primary?.keyEquivalent, "\r")
            let push = v.compactMap { $0 as? RoastButton }.first { if case .text(let q) = $0.kind { return q }; return false }
            XCTAssertEqual(push?.title, "Commit and Push…")
            XCTAssertEqual(push?.keyEquivalent, "")
        }
        RoastTestTheme.with(dark: true, roast: false) {
            panel.applyRoastButtons()   // runtime flip back
            let v = visible(panel.commitButtonsForTesting)
            XCTAssertEqual(v.count, 2)
            XCTAssertTrue(v.allSatisfy { $0 is FlatButton && !($0 is RoastButton) })
            XCTAssertEqual(v.first { $0.title == "Commit" }?.keyEquivalent, "\r")
            XCTAssertEqual(v.first { $0.title == "Commit" }?.keyEquivalentModifierMask, [.command])
        }
    }

    func testRoastCommitButtonsFollowEnabledState() throws {
        let base = try repo(); defer { try? FileManager.default.removeItem(atPath: base) }
        let panel = CommitPanel(ctx: GitContext(root: base, settings: AppSettings()))
        RoastTestTheme.with(dark: false, roast: true) {
            panel.applyRoastButtons()
            XCTAssertTrue(panel.commitButtonsForTesting.allSatisfy { !$0.isEnabled }, "nothing staged: all disabled")
        }
    }

    func testBranchesAndDiffToolbarsKeepSymbolButtons() throws {
        let base = try repo(); defer { try? FileManager.default.removeItem(atPath: base) }
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                let diff = FileDiffView(title: "t", leftTitle: "a", left: "1\n", rightTitle: "b", right: "2\n", language: .plain, settings: AppSettings())
                func buttons(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(buttons) }
                XCTAssertTrue(buttons(diff).contains { $0 is ToolbarIconButton })
                XCTAssertFalse(buttons(diff).contains { $0 is RoastButton })
                let branches = BranchesPanel(ctx: GitContext(root: base, settings: AppSettings()))
                XCTAssertTrue(buttons(branches).contains { $0 is ToolbarIconButton })
                XCTAssertFalse(buttons(branches).contains { $0 is RoastButton })
            }
        }
    }

    func testSnapshots() throws {
        let base = try repo(); defer { try? FileManager.default.removeItem(atPath: base) }
        setenv("IDEM_SNAPSHOT_DIR", snapDir, 0)
        for dark in [true, false] {
            let tag = "\(dark ? "dark" : "light")-roast"
            RoastTestTheme.with(dark: dark, roast: true) {
                let size = NSSize(width: 520, height: 420)
                let commit = CommitPanel(ctx: GitContext(root: base, settings: AppSettings()))
                commit.applyRoastButtons()
                ViewSnapshot.write(commit, size: size, dark: dark, name: "screen-git-commit-\(tag)")
                let branches = BranchesPanel(ctx: GitContext(root: base, settings: AppSettings()))
                ViewSnapshot.write(branches, size: size, dark: dark, name: "screen-git-branches-\(tag)")
                let diff = FileDiffView(title: "t", leftTitle: "before", left: "a\nb\nc\n", rightTitle: "after", right: "a\nB\nc\nd\n", language: .plain, settings: AppSettings())
                ViewSnapshot.write(diff, size: NSSize(width: 760, height: 320), dark: dark, name: "screen-git-diff-\(tag)")
            }
        }
    }
}
