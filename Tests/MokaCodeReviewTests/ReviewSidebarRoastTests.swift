import AppKit
import XCTest
@testable import MokaCodeReview
import MokaCore
import MokaReview

/// The review list (every theme) looks like the agents' list: a heading with counts, quiet tabs, a rounded search
/// box and cards with a state disc.
@MainActor
final class ReviewSidebarRoastTests: XCTestCase {
    private let dir = NSTemporaryDirectory() + "review-sidebar-\(UUID().uuidString)"
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir); super.tearDown() }

    private let requests = [
        PullRequestSummary(number: 34, title: "Flows page improvements v2 · Code", author: "dani",
                           sourceBranch: "agent/flows-page-improvements-v2-code", targetBranch: "main", state: "open",
                           isDraft: false, url: "", updatedAt: Date().addingTimeInterval(-600), checksStatus: "pending"),
        PullRequestSummary(number: 33, title: "Text in commit is not displayed well", author: "dani",
                           sourceBranch: "agent/text-in-commit-is-not-displayed-well", targetBranch: "main", state: "open",
                           isDraft: true, url: "", updatedAt: Date().addingTimeInterval(-7200), reviewDecision: "approved"),
        PullRequestSummary(number: 32, title: "Structure fix", author: "dani", sourceBranch: "agent/structure-fix",
                           targetBranch: "main", state: "merged", isDraft: false, url: "", updatedAt: Date().addingTimeInterval(-90_000)),
    ]

    private func panel() -> CodeReviewPanel {
        let p = CodeReviewPanel(worktreePath: "/nonexistent", projectID: "project", settings: AppSettings(),
                                storeDirectory: URL(fileURLWithPath: dir))
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = p
        p.applySidebarLook()
        p.showRequestsForTesting(requests)
        p.selectRequest(at: 2)
        for _ in 0..<3 { p.needsLayout = true; p.layoutSubtreeIfNeeded() }
        return p
    }

    func testRoastListUsesCardsWithEnamelDiscs() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = panel()
                XCTAssertEqual(p.roastCountsForTesting, "3 requested")
                let cards = p.listRowViewsForTesting.compactMap { $0 as? RequestCardView }
                XCTAssertEqual(cards.count, 3)
                XCTAssertEqual(cards.map(\.disc.stripe), [.meadow, .marigold, .plum])
                XCTAssertEqual(cards.first?.branchLabel.stringValue, "agent/flows-page-improvements-v2-code → main")
                XCTAssertTrue(cards[1].metaLabel.stringValue.contains("Approved"))
                ViewSnapshot.write(p.listPaneForTesting, size: NSSize(width: 320, height: 520), dark: dark,
                                   name: "review-sidebar-\(dark ? "dark" : "light")-roast")
            }
        }
    }

    func testListAndDetailAreIslands() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = panel()
                XCTAssertEqual(p.detailSurface.cornerRadius, UI.Radius.large)
                // Folio II: the list is its own island on the navigation colour, like the Agents and Recipes lists.
                let sidebar = p.listPaneForTesting as? ThemedView
                XCTAssertEqual(sidebar?.usesWindowBackdrop, false)
                XCTAssertEqual(sidebar?.cornerRadius, UI.Radius.large)
                XCTAssertEqual(p.splitForTesting.dividerThickness, UI.Space.s, "a gap, not a hairline, between list and detail")
                XCTAssertEqual(p.splitForTesting.frame.minX, 0, "the window places the panel; the islands sit on its edges")
                p.applyIslands(radius: 17, gap: 9)
                XCTAssertEqual(sidebar?.cornerRadius, 17)
                XCTAssertEqual(p.detailSurface.cornerRadius, 17)
                XCTAssertEqual(p.splitForTesting.dividerThickness, 9)
                // The panel sits straight on the window backdrop in the app; give the snapshot one.
                let backdrop = ThemedView(frame: p.frame)
                p.removeFromSuperview()
                backdrop.addSubview(p)
                ViewSnapshot.write(backdrop, size: p.frame.size, dark: dark, name: "review-panel-\(dark ? "dark" : "light")-roast")
            }
        }
    }

    func testSidebarCanBeHiddenAndRestoredWithoutReplacingDetail() {
        let p = panel()
        let detail = p.detailSurface

        p.isSidebarHidden = true
        p.layoutSubtreeIfNeeded()
        XCTAssertTrue(p.listPaneForTesting.isHidden)
        XCTAssertTrue(p.detailSurface === detail)
        XCTAssertFalse(p.detailSurface.isHidden)

        p.isSidebarHidden = false
        p.layoutSubtreeIfNeeded()
        XCTAssertFalse(p.listPaneForTesting.isHidden)
        XCTAssertTrue(p.detailSurface === detail)
    }

    /// Every theme gets the same cards: only the colours change.
    func testEveryThemeUsesTheCards() {
        for (dark, roast) in [(false, false), (true, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let p = panel()
                XCTAssertEqual(p.listRowViewsForTesting.count, 3)
                XCTAssertTrue(p.listRowViewsForTesting.allSatisfy { $0 is RequestCardView })
            }
        }
    }
}
