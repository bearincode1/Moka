import XCTest
import AppKit
import SwiftUI
@testable import MokaApp
@testable import MokaCore
@testable import MokaGit

/// The New Worktree sheet is built from the shared form kit.
@MainActor final class NewWorktreeKitTests: XCTestCase {
    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + all(type, in: $0) }
    }

    private func host() -> NSView {
        let repo = GitRepository(worktreeRoot: "/p", commonDir: "/p/.git", mainWorktreePath: "/p")
        let model = NewWorktreeModel(repo: repo, settings: ProjectSettings(), localBranches: ["main", "dev"],
                                     remoteBranches: ["origin/main"], base: "main", usedBranches: [])
        let host = NSHostingView(rootView: NewWorktreeView(model: model))
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = host
        for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); host.layoutSubtreeIfNeeded() }
        return host
    }

    func testUsesTheKitUnderRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            let h = host()
            XCTAssertEqual(all(FieldTextBox.self, in: h).count, 4, "branch, folder, copy files, setup")
            XCTAssertEqual(all(FieldPopUpButton.self, in: h).count, 1)
            XCTAssertEqual(all(QuietSegmentedControl.self, in: h).count, 1)
            XCTAssertTrue(all(NSSegmentedControl.self, in: h).isEmpty)
            let roast = dialogButtons(in: h).compactMap { $0 as? RoastButton }
            XCTAssertEqual(roast.map(\.title).sorted(), ["Cancel", "Choose…", "Create Worktree"])
            XCTAssertEqual(roast.first { $0.title == "Create Worktree" }?.isEnabled, false, "no branch name yet")
        }
    }

    /// Folio II: the same Folio buttons in every theme.
    func testOtherThemesShowTheFolioButtonsToo() {
        RoastTestTheme.with(dark: true, roast: false) {
            let roast = dialogButtons(in: host()).compactMap { $0 as? RoastButton }.map(\.title)
            XCTAssertTrue(roast.contains("Create Worktree"))
            XCTAssertTrue(roast.contains("Cancel"))
        }
    }
}
