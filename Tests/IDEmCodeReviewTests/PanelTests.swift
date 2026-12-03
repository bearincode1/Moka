import XCTest
import IDEmCore
import IDEmReview
@testable import IDEmCodeReview

@MainActor
final class PanelTests: XCTestCase {
    private var dir = ""

    override func setUp() {
        super.setUp()
        dir = NSTemporaryDirectory() + "review-panel-\(UUID().uuidString)"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
        super.tearDown()
    }

    private func panel() -> CodeReviewPanel {
        let p = CodeReviewPanel(worktreePath: "/nonexistent", projectID: "project", settings: AppSettings(),
                                storeDirectory: URL(fileURLWithPath: dir))
        p.frame = NSRect(x: 0, y: 0, width: 900, height: 520)
        p.layoutSubtreeIfNeeded()
        return p
    }

    func testEmptyPanelBuildsAndReportsItsState() {
        let p = panel()
        XCTAssertGreaterThan(p.frame.width, 0)
        let state = p.automationState()
        XCTAssertTrue(state.contains("selected=none"), state)
        XCTAssertTrue(state.contains("review=none"), state)
        XCTAssertTrue(state.contains("stale=false"), state)
    }

    func testMissingWorktreeFolderIsReported() {
        let p = panel()   // built on /nonexistent
        p.refresh()
        XCTAssertTrue(p.automationState().contains("no longer exists"), p.automationState())
    }

    func testWorktreeSwitchResetsThePanel() {
        let p = panel()
        p.setWorktree("/nonexistent/other")
        XCTAssertTrue(p.automationState().contains("selected=none"))
    }

    func testListCellShowsDraftChecksAndBranches() {
        let cell = CodeReviewPanel.listCell(
            PullRequestSummary(number: 7, title: "Add filter", author: "dev", sourceBranch: "feature",
                               targetBranch: "main", state: "open", isDraft: true, url: "https://example.com",
                               reviewDecision: "approved", checksStatus: "success"))
        XCTAssertTrue(cell.string.contains("#7"))
        XCTAssertTrue(cell.string.contains("DRAFT"))
        XCTAssertTrue(cell.string.contains("approved"))
        XCTAssertTrue(cell.string.contains("feature → main"))
    }

    func testCommentsTextLinksPaths() {
        let text = CodeReviewPanel.commentsText(
            [ReviewComment(id: "1", author: "dev", body: "**bold** note", path: "src/a.php", line: 12)],
            worktree: "/repo")
        XCTAssertTrue(text.string.contains("dev"))
        XCTAssertTrue(text.string.contains("src/a.php:12"))
        XCTAssertTrue(text.string.contains("bold note"))
        XCTAssertTrue(CodeReviewPanel.commentsText([], worktree: "/repo").string.contains("no comments"))
    }

    func testSummarySectionsAndColours() {
        let review = StoredReview(
            key: "github|1", provider: "github", number: 1, headSHA: "abcdef1234", baseSHA: "base",
            summary: ReviewSummary(verdict: .needsChanges, headline: "Guard removed", changeOverview: ["drops a check"],
                                   risks: ["cross-tenant"], testGaps: ["no test"]),
            risk: 75, riskRationale: "r", findings: [],
            coverage: ReviewCoverage(totalFiles: 1, reviewedFiles: 1),
            stats: ReviewDiffStats(files: 1, additions: 1, deletions: 0, testFiles: 0),
            run: ReviewRunMetadata(runID: "r", profileID: "claude", profileName: "Claude Code", startedAt: Date(),
                                   completedAt: Date(), batchCount: 1, contextMode: "worktree_agent",
                                   inputCharacters: 10),
            ciStatus: "success")
        let sections = ReviewOverviewView.summarySections(review)
        XCTAssertEqual(sections.map(\.title), ["What changed · 1", "Risks · 1", "Test gaps · 1"])
        XCTAssertEqual(sections[1].items, ["cross-tenant"])
        XCTAssertEqual(ReviewOverviewView.color(for: ScorecardReadiness.needsChanges), .systemRed)
        XCTAssertEqual(ReviewOverviewView.color(for: MonitorLevel.low), .systemGreen)
        XCTAssertEqual(ReviewOverviewView.color(for: MonitorLevel.waiting), .systemYellow)
        XCTAssertEqual(ReviewOverviewView.color(for: 0), .systemGreen)
        XCTAssertEqual(ReviewOverviewView.color(for: 100), .systemPurple)
    }

    func testScoreCellShowsTheScoreOnlyForReviewedRequests() {
        XCTAssertEqual(CodeReviewPanel.scoreCell(scorecard: nil).string, "")
        XCTAssertEqual(CodeReviewPanel.scoreCell(scorecard: nil, running: true).string, "  …  ")
        let card = ReviewScorecardBuilder.build(findings: [], summary: ReviewSummary(),
                                                coverage: ReviewCoverage(totalFiles: 1, reviewedFiles: 1),
                                                stats: ReviewDiffStats(files: 1, additions: 1, deletions: 0, testFiles: 0),
                                                ciStatus: "success")
        XCTAssertEqual(CodeReviewPanel.scoreCell(scorecard: card).string, "  100  ")
        let unscored = ReviewScorecardBuilder.build(findings: [], summary: nil, coverage: nil, stats: nil, ciStatus: nil)
        XCTAssertEqual(CodeReviewPanel.scoreCell(scorecard: unscored).string, "–")
    }


    func testChangesListShowsFilesAndFindings() throws {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 380, height: 400))
        let diff = ReviewDiffParser.parse("""
        diff --git a/src/a.php b/src/a.php
        index 1111111..2222222 100644
        --- a/src/a.php
        +++ b/src/a.php
        @@ -1,2 +1,2 @@
         <?php
        -$old = 1;
        +$new = 1;
        """)
        let finding = ReviewFinding(id: "f", file: "src/a.php", line: 2, title: "T", comment: "C", rationale: "",
                                    nextAction: "", severity: .high, category: .security, anchored: true)
        view.update(diff: diff, findings: [finding], message: nil)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.fileCount, 1)
        XCTAssertEqual(view.findingCount, 1)
        let table = try XCTUnwrap(view.subviews.compactMap { $0 as? NSStackView }.first?
            .arrangedSubviews.compactMap { $0 as? NSScrollView }.first?.documentView as? NSTableView)
        XCTAssertGreaterThan(table.enclosingScrollView?.frame.height ?? 0, 40, "the file list has no height")
    }

    func testChangesListOpensTheFileAtItsFirstChange() {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 380, height: 400))
        var opened: (String, Int)?
        view.onOpenFile = { opened = ($0, $1) }
        view.update(diff: ReviewDiffParser.parse("""
        diff --git a/src/a.php b/src/a.php
        index 1111111..2222222 100644
        --- a/src/a.php
        +++ b/src/a.php
        @@ -1,2 +1,2 @@
         <?php
        -$old = 1;
        +$new = 1;
        """), findings: [], message: nil)
        let table = view.subviews.compactMap { $0 as? NSStackView }.first?
            .arrangedSubviews.compactMap { $0 as? NSScrollView }.first?.documentView as? NSTableView
        table?.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(opened?.0, "src/a.php")
        XCTAssertEqual(opened?.1, 2)
    }

    func testTabContentFillsTheDetailPane() throws {
        let p = panel()
        let split = try XCTUnwrap(p.subviews.compactMap { $0 as? NSSplitView }.first)
        let right = try XCTUnwrap(split.arrangedSubviews.last as? NSStackView)
        let diffView = try XCTUnwrap(right.arrangedSubviews.compactMap { $0 as? ReviewChangesListView }.first)
        let overview = try XCTUnwrap(right.arrangedSubviews.compactMap { $0 as? ReviewOverviewView }.first)
        p.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(overview.frame.height, 100, "the Overview tab collapsed")

        // Switch to Changes the way a click does.
        let tabs = try XCTUnwrap(right.arrangedSubviews.flatMap { view -> [NSSegmentedControl] in
            if let stack = view as? NSStackView { return stack.arrangedSubviews.compactMap { $0 as? NSSegmentedControl } }
            return view.subviews.compactMap { $0 as? NSSegmentedControl }
        }.first)
        tabs.selectedSegment = 1
        if let action = tabs.action, let target = tabs.target { _ = target.perform(action, with: tabs) }
        p.layoutSubtreeIfNeeded()
        XCTAssertFalse(diffView.isHidden, "the Changes tab stayed hidden")
        XCTAssertGreaterThan(diffView.frame.height, 100, "the Changes tab collapsed")
        XCTAssertGreaterThan(diffView.frame.width, 200, "the Changes tab collapsed horizontally")
    }

    func testCardHeightGrowsWithText() {
        let short = ReviewFinding(id: "a", file: "a.php", line: 1, title: "T", comment: "Short", rationale: "",
                                  nextAction: "", severity: .low, category: .correctness, anchored: true)
        var long = short
        long.comment = String(repeating: "A much longer comment that wraps across several lines. ", count: 6)
        XCTAssertGreaterThan(FindingCardView.height(for: long, width: 320),
                             FindingCardView.height(for: short, width: 320))
    }
}
