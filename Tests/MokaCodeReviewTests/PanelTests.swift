import XCTest
import AppKit
import MokaAgents
import MokaCore
import MokaGit
import MokaGitUI
import MokaReview
@testable import MokaCodeReview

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

    func testListOpensOnTheRequestsAskingForYourReview() {
        let p = panel()
        XCTAssertEqual(p.listFilter, .reviewRequested)
        XCTAssertEqual(p.shownFilterTitle, "Review requested")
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

    func testRequestCardShowsNumberDraftAndBranches() {
        let request = PullRequestSummary(number: 7, title: "Add filter", author: "dev", sourceBranch: "feature",
                                         targetBranch: "main", state: "open", isDraft: true, url: "https://example.com",
                                         reviewDecision: "approved", checksStatus: "success")
        let card = RequestCardView(request: request, badge: nil)
        XCTAssertEqual(card.titleLabel.stringValue, "Add filter")
        XCTAssertTrue(card.metaLabel.stringValue.contains("#7"))
        XCTAssertTrue(card.metaLabel.stringValue.contains("Draft"))
        XCTAssertTrue(card.metaLabel.stringValue.contains("Approved"))
        XCTAssertEqual(card.branchLabel.stringValue, "feature → main")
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

    func testNumericScoreColorThresholds() {
        let cases: [(Int?, NSColor)] = [
            (0, RV.red), (49, RV.red), (50, RV.orange), (79, RV.orange),
            (80, RV.green), (100, RV.green), (nil, RV.dim),
        ]
        for (score, expected) in cases {
            XCTAssertTrue(RV.score(score) === expected, "Score \(String(describing: score))")
        }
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
        let card = ReviewScorecard(monitors: [.init(kind: .risk, level: .high, reasons: ["Cross-tenant access"])],
                                   readiness: .needsChanges, score: 88)
        let overview = ReviewOverviewView(frame: .zero)
        overview.update(review: review, scorecard: card, stale: false, busy: false, postable: 0)
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let views = descendants(overview)
        let ring = views.compactMap { $0 as? ScoreRingView }.first
        XCTAssertEqual(ring?.score, 88)
        XCTAssertTrue(ring?.color === RV.green)
        let verdict = views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Needs changes" }
        XCTAssertTrue(verdict?.textColor === RV.red)
        let badge = CodeReviewPanel.scoreBadge(scorecard: card, running: false) as? TagView
        XCTAssertTrue(badge?.color === RV.green)

        let sections = ReviewOverviewView.summarySections(review)
        XCTAssertEqual(sections.map(\.title), ["What changed · 1", "Risks · 1", "Test gaps · 1"])
        XCTAssertEqual(sections[1].items, ["cross-tenant"])
        XCTAssertTrue(ReviewOverviewView.color(for: ScorecardReadiness.needsChanges) === RV.red)
        XCTAssertTrue(ReviewOverviewView.color(for: MonitorLevel.low) === RV.green)
        XCTAssertTrue(ReviewOverviewView.color(for: MonitorLevel.waiting) === RV.yellow)
        XCTAssertTrue(ReviewOverviewView.riskColor(0) === RV.green)
        XCTAssertTrue(ReviewOverviewView.riskColor(100) === RV.red)
    }

    private func review(repositoryAccess: Bool?) -> StoredReview {
        var run = ReviewRunMetadata(runID: "r", profileID: "codex", profileName: "Codex", startedAt: Date(),
                                    completedAt: Date(), batchCount: 1, contextMode: "worktree_agent", inputCharacters: 10)
        run.repositoryAccess = repositoryAccess
        return StoredReview(key: "github|1", provider: "github", number: 1, headSHA: "abc", baseSHA: "base",
                            summary: ReviewSummary(verdict: .clear, headline: "Fine"), risk: 10, riskRationale: "",
                            findings: [], coverage: ReviewCoverage(totalFiles: 1, reviewedFiles: 1),
                            stats: ReviewDiffStats(files: 1, additions: 1, deletions: 0, testFiles: 0), run: run, ciStatus: nil)
    }

    func testDiffOnlyReviewShowsBannerAndConfirmsPost() {
        let overview = ReviewOverviewView(frame: .zero)
        overview.update(review: review(repositoryAccess: false), scorecard: nil, stale: false, busy: false, postable: 1)
        XCTAssertTrue(overview.diffOnlyBannerVisible)
        overview.update(review: review(repositoryAccess: true), scorecard: nil, stale: false, busy: false, postable: 1)
        XCTAssertFalse(overview.diffOnlyBannerVisible)
        overview.update(review: review(repositoryAccess: nil), scorecard: nil, stale: false, busy: false, postable: 1)
        XCTAssertFalse(overview.diffOnlyBannerVisible, "reviews stored before Moka recorded reads are not flagged")

        let p = panel()
        var asked = 0
        p.confirmDiffOnlyPost = { asked += 1; return false }
        XCTAssertFalse(p.mayPost(review(repositoryAccess: false)), "declined: nothing is posted")
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(p.mayPost(review(repositoryAccess: true)))
        XCTAssertEqual(asked, 1, "a review that read the repository posts without asking")
        p.confirmDiffOnlyPost = { asked += 1; return true }
        XCTAssertTrue(p.mayPost(review(repositoryAccess: false)))
    }

    func testRunFormOffersLevelDefaultingToProject() {
        let p = panel()
        p.reviewLevel = .essential
        let field = p.levelField()
        XCTAssertEqual(field.label, "Pickiness")
        guard case .choice(let items, _, let selected) = field.kind else { return XCTFail("not a choice") }
        XCTAssertEqual(items, ["Essential", "Balanced", "Thorough"])
        XCTAssertEqual(selected, 0)
        p.reviewLevel = .thorough
        guard case .choice(_, _, let selected2) = p.levelField().kind else { return XCTFail() }
        XCTAssertEqual(selected2, 2)
    }


    func testChangesListShowsFilesAndPreviewsTheOneWithFindings() async throws {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        let diff = ReviewDiffParser.parse("""
        diff --git a/src/a.php b/src/a.php
        index 1111111..2222222 100644
        --- a/src/a.php
        +++ b/src/a.php
        @@ -1,2 +1,2 @@
         <?php
        -$old = 1;
        +$new = 1;
        diff --git a/src/b.php b/src/b.php
        index 1111111..2222222 100644
        --- a/src/b.php
        +++ b/src/b.php
        @@ -1,2 +1,2 @@
         <?php
        -$x = 1;
        +$y = 1;
        """)
        let finding = ReviewFinding(id: "f", file: "src/b.php", line: 2, title: "T", comment: "C", rationale: "",
                                    nextAction: "", severity: .high, category: .security, anchored: true)
        var loaded: [String] = []
        view.loadContents = { file in loaded.append(file.path); return ("<?php\n$x = 1;\n", "<?php\n$y = 1;\n") }
        view.update(diff: diff, findings: [finding], message: nil)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.fileCount, 2)
        XCTAssertEqual(view.fileRowCount, 2)
        XCTAssertEqual(view.selectedIndex, 1, "starts on the file that has a finding")
        XCTAssertEqual(view.shownFindingCount, 1)
        for _ in 0..<20 where loaded.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(loaded, ["src/b.php"])

        view.select(0)
        XCTAssertEqual(view.shownFindingCount, 0)
    }

    func testChangesListShowsThePouringPotWhileAFileLoads() async throws {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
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
        XCTAssertFalse(view.loadingArtAnimating)
        let gate = Gate()
        view.loadContents = { _ in
            while await !gate.open { try? await Task.sleep(nanoseconds: 5_000_000) }
            return ("<?php\n$old = 1;\n", "<?php\n$new = 1;\n")
        }
        view.update(diff: diff, findings: [], message: nil)
        view.select(0)
        XCTAssertFalse(view.loadingArtAnimating, "not at once: a quick read must not flash the pot")
        for _ in 0..<100 where !view.loadingArtAnimating { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(view.loadingArtAnimating, "the pot pours while the file's contents load")
        XCTAssertTrue(view.diffHiddenForTesting, "and is not drawn over the previous diff")
        await gate.release()
        for _ in 0..<100 where view.loadingArtAnimating { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(view.loadingArtAnimating, "and stops when the diff shows")

        view.select(nil)
        XCTAssertFalse(view.loadingArtAnimating)
    }

    func testChangesListSkipsThePotWhenAFileLoadsQuickly() async throws {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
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
        view.loadContents = { _ in ("<?php\n$old = 1;\n", "<?php\n$new = 1;\n") }
        view.update(diff: diff, findings: [], message: nil)
        view.select(0)
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertFalse(view.loadingArtAnimating)
        XCTAssertFalse(view.diffHiddenForTesting)
    }

    private static let twoFileDiff = """
    diff --git a/src/a.php b/src/a.php
    index 1111111..2222222 100644
    --- a/src/a.php
    +++ b/src/a.php
    @@ -1,3 +1,3 @@
     <?php
    -$old = 1;
    +$new = 1;
     $z = 0;
    diff --git a/src/b.php b/src/b.php
    index 1111111..2222222 100644
    --- a/src/b.php
    +++ b/src/b.php
    @@ -1,3 +1,3 @@
     <?php
    -$x = 1;
    +$y = 1;
     $w = 0;
    """

    private func navFinding(_ id: String, _ file: String, _ line: Int) -> ReviewFinding {
        ReviewFinding(id: id, file: file, line: line, title: "T\(id)", comment: "C", rationale: "", nextAction: "",
                      severity: .medium, category: .correctness, anchored: true)
    }

    private func navView(findings: [ReviewFinding], comments: [ReviewComment]) -> ReviewChangesListView {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        view.loadContents = { _ in ("<?php\n$old = 1;\n$z = 0;\n", "<?php\n$new = 1;\n$z = 0;\n") }
        view.update(diff: ReviewDiffParser.parse(Self.twoFileDiff), findings: findings, comments: comments, message: nil)
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testReviewHasNoEditorActionsUnlessAHostAsksForThem() {
        let view = navView(findings: [navFinding("f", "src/a.php", 2)], comments: [])
        XCTAssertFalse(view.showsEditorAction, "Review keeps everything in Changes")
        view.onOpenFile = { _, _ in }
        XCTAssertTrue(view.showsEditorAction, "Workflow Files still opens files")
    }

    func testNavigationWrapsAcrossFilesAndKeepsSameLineItemsApart() {
        let c = ReviewComment(id: "c1", author: "me", body: "hi", path: "src/a.php", line: 2)
        let view = navView(findings: [navFinding("f1", "src/b.php", 2), navFinding("f2", "src/a.php", 2)], comments: [c])
        // File order a, b; inside a.php the finding and the comment share line 2.
        XCTAssertEqual(view.navigationOrderForTesting, ["finding:f2", "comment:c1", "finding:f1"])
        view.focusNext()
        XCTAssertEqual(view.focusedItemID, "finding:f2")
        view.focusNext()
        XCTAssertEqual(view.focusedItemID, "comment:c1", "the second item on the same line is reachable")
        view.focusNext()
        XCTAssertEqual(view.focusedItemID, "finding:f1")
        XCTAssertEqual(view.selectedIndex, 1, "moves on to the next file")
        view.focusNext()
        XCTAssertEqual(view.focusedItemID, "finding:f2", "wraps around to the first file")
        XCTAssertEqual(view.selectedIndex, 0)
        view.focusPrevious()
        XCTAssertEqual(view.focusedItemID, "finding:f1", "and back around")
    }

    func testLateDiffLoadAfterSwitchingFilesDoesNotRevealTheOldItem() async throws {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        let gate = Gate()
        view.loadContents = { file in
            if file.path == "src/b.php" { while await !gate.open { try? await Task.sleep(nanoseconds: 5_000_000) } }
            return ("<?php\n$old = 1;\n$z = 0;\n", "<?php\n$new = 1;\n$z = 0;\n")
        }
        view.update(diff: ReviewDiffParser.parse(Self.twoFileDiff), findings: [navFinding("fb", "src/b.php", 2)],
                    comments: [], message: nil)
        view.layoutSubtreeIfNeeded()
        view.focusNext()
        XCTAssertEqual(view.selectedIndex, 1)
        view.selectByUser(0)   // the reviewer picks another file while b.php still loads
        XCTAssertNil(view.focusedItemID)
        await gate.release()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(view.lastRevealedLineForTesting, "the stale load must not move the new file's diff")
        XCTAssertEqual(view.selectedIndex, 0)
    }

    func testFocusingAfterTheDiffLoadsRevealsTheLine() async throws {
        let view = navView(findings: [navFinding("fb", "src/b.php", 2)], comments: [])
        view.focusNext()
        for _ in 0..<50 where view.lastRevealedLineForTesting == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(view.lastRevealedLineForTesting, 2)
    }

    func testItemsWithoutAnAnchorStayReadableAndNavigable() {
        let c = ReviewComment(id: "c", author: "me", body: "general to the file", path: "src/a.php", line: nil)
        let view = navView(findings: [], comments: [c, ReviewComment(id: "g", author: "me", body: "no path")])
        XCTAssertEqual(view.navigationOrderForTesting, ["comment:c"], "path-less comments belong to the Discussion tab")
        view.focusNext()
        XCTAssertEqual(view.shownItemCount, 1)
    }

    func testAFailedPostKeepsTheDraftAndASuccessfulOneClosesTheComposer() async throws {
        let view = navView(findings: [], comments: [])
        struct Boom: LocalizedError { var errorDescription: String? { "boom" } }
        var posted: [(String, Int, String)] = []
        var fail = true
        view.onPostComment = { file, line, body in
            if fail { throw Boom() }
            posted.append((file, line, body))
        }
        view.beginComposer(file: "src/a.php", line: 2)
        view.setComposerDraftForTesting("please rename")
        await view.submitComposer("please rename")
        XCTAssertEqual(view.composerDraftForTesting, "please rename", "the draft survives a failed post")
        fail = false
        await view.submitComposer("please rename")
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted[0].0, "src/a.php")
        XCTAssertEqual(posted[0].1, 2)
        XCTAssertNil(view.composerDraftForTesting, "closed after posting")
    }

    func testRequestedFocusWaitsForTheDiffAndIsDroppedWhenTheRequestChanges() {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        view.loadContents = { _ in ("a\n", "b\n") }
        view.focus(itemID: "finding:fb")   // asked for before the diff is there
        view.update(diff: ReviewDiffParser.parse(Self.twoFileDiff), findings: [navFinding("fb", "src/b.php", 2)],
                    comments: [], message: nil)
        XCTAssertEqual(view.focusedItemID, "finding:fb")
        XCTAssertEqual(view.selectedIndex, 1)
        view.resetNavigation()
        XCTAssertNil(view.focusedItemID)
        view.focus(itemID: "finding:gone")
        view.resetNavigation()
        view.update(diff: ReviewDiffParser.parse(Self.twoFileDiff), findings: [], comments: [], message: nil)
        XCTAssertNil(view.focusedItemID)
    }

    private func settled(_ view: ReviewChangesListView, on path: String) async throws {
        for _ in 0..<100 where view.diffForTesting.headerPathForTesting != path || view.diffHiddenForTesting {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(view.diffForTesting.headerPathForTesting, path)
        await view.diffForTesting.settleForTesting()
    }

    /// F7 runs through the whole request: past the last change of a file comes the next file, and back.
    func testSteppingPastTheLastChangeGoesToTheNextFile() async throws {
        let view = navView(findings: [navFinding("f", "src/b.php", 1)], comments: [])
        view.select(0)
        try await settled(view, on: "src/a.php")
        view.diffForTesting.nextChange()
        XCTAssertEqual(view.selectedIndex, 1)
        try await settled(view, on: "src/b.php")
        XCTAssertEqual(view.diffForTesting.status, "Change 1 of 1")
        XCTAssertNil(view.lastRevealedLineForTesting, "at the change, not at the finding")
        view.diffForTesting.previousChange()
        XCTAssertEqual(view.selectedIndex, 0)
    }

    func testTheChangesListTellsRenamesAndTicksOffWhatWasViewed() {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        view.loadContents = { _ in ("a\n", "b\n") }
        func file(_ section: String) -> ReviewDiffFile {
            ReviewDiffFile(oldPath: "old.php", newPath: "src/new.php", hunks: [], additions: 2, deletions: 1, isNew: false, isDeleted: false,
                           isRenamed: true, isBinary: false, section: section)
        }
        view.update(diff: ReviewDiff(files: [file("1")]), findings: [], message: nil)
        XCTAssertEqual(view.fileTextForTesting, ["R new.php  src +2 −1"])
        view.setViewedForTesting(0, true)
        XCTAssertEqual(view.viewedForTesting, ["src/new.php"])
        view.update(diff: ReviewDiff(files: [file("1")]), findings: [navFinding("f", "src/new.php", 1)], message: nil)
        XCTAssertEqual(view.viewedForTesting, ["src/new.php"], "a new finding does not change the file")
        view.update(diff: ReviewDiff(files: [file("2")]), findings: [], message: nil)
        XCTAssertEqual(view.viewedForTesting, [], "the file changed since")
    }

    func testAFileWithNothingToCompareSaysWhy() async throws {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        view.loadContents = { $0.path == "src/a.php" ? nil : ("a\n", "\0") }
        view.update(diff: ReviewDiffParser.parse(Self.twoFileDiff), findings: [], message: nil)
        for _ in 0..<100 where view.messageForTesting != UncomparedFile.unreadable.message { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(view.messageForTesting, UncomparedFile.unreadable.message)
        view.select(1)
        for _ in 0..<100 where view.messageForTesting != UncomparedFile.binary.message { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(view.messageForTesting, UncomparedFile.binary.message)
    }

    func testOpeningAFileGoesToWhereTheReaderIs() async throws {
        let view = ReviewChangesListView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        let old = (1...40).map { "line \($0)\n" }.joined()
        view.loadContents = { _ in (old, old.replacingOccurrences(of: "line 5\n", with: "five\n").replacingOccurrences(of: "line 30\n", with: "thirty\n")) }
        var opened: [String] = []
        view.onOpenFile = { opened.append("\($0):\($1)") }
        view.update(diff: ReviewDiffParser.parse(Self.twoFileDiff), findings: [], message: nil)
        view.layoutSubtreeIfNeeded()
        try await settled(view, on: "src/a.php")
        view.diffForTesting.nextChange()
        view.openFile(0)
        view.openFile(1)
        XCTAssertEqual(opened, ["src/a.php:30", "src/b.php:2"], "a file that is not on show opens at its first change")
    }

    /// The findings under the diff keep the height the user gave them, whatever the file has.
    func testTheFindingsPaneIsDividedByTheUser() async throws {
        let key = "Moka.reviewNotesHeight"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let view = navView(findings: [navFinding("f", "src/b.php", 2)], comments: [])
        XCTAssertTrue(view.notesSplit.isDivided)
        view.notesSplit.moveDivider(toFirstLength: 200)
        view.focusNext()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.notesSplit.firstLength, 200)
        view.select(0)
        XCTAssertFalse(view.notesSplit.isDivided, "a file with nothing to read gives its room to the diff")
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.diffForTesting.frame.height, 500, "all of it")
        view.select(1)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.notesSplit.firstLength, 200)
    }

    func testASnippetShowsTheFindingsOwnCode() throws {
        let file = ReviewDiffFile(path: "a.php", old: "one\ntwo\nthree\n", new: "one\nthree\nfour\n")
        XCTAssertEqual([file.additions, file.deletions], [1, 1])
        XCTAssertEqual(file.hunks.first?.lines.map(\.kind), [.context, .deletion, .context, .addition])
        var finding = navFinding("f", "a.php", 3)
        finding.lineText = "four"
        XCTAssertEqual(CodeSnippetView.lines(in: file, for: finding).filter(\.target).map(\.text), ["four"])
        finding.lineText = "something else"
        XCTAssertEqual(CodeSnippetView.lines(in: file, for: finding), [], "the file changed since the review")
        finding.oldLine = 2; finding.lineText = "two"
        XCTAssertEqual(CodeSnippetView.lines(in: file, for: finding).filter(\.target).map(\.text), ["two"], "removed code, on the old side")
    }

    func testTabContentFillsTheDetailPane() throws {
        let p = panel()
        let split = try XCTUnwrap(p.subviews.compactMap { $0 as? PaneSplitView }.first)
        // The detail stack sits on its rounded surface.
        let right = try XCTUnwrap(split.second?.subviews.compactMap { $0 as? NSStackView }.first)
        let diffView = try XCTUnwrap(right.arrangedSubviews.compactMap { $0 as? ReviewChangesListView }.first)
        let overview = try XCTUnwrap(right.arrangedSubviews.compactMap { $0 as? ReviewOverviewView }.first)
        p.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(overview.frame.height, 100, "the Overview tab collapsed")

        p.selectTab(1)
        p.layoutSubtreeIfNeeded()
        XCTAssertFalse(diffView.isHidden, "the Changes tab stayed hidden")
        XCTAssertGreaterThan(diffView.frame.height, 100, "the Changes tab collapsed")
        XCTAssertGreaterThan(diffView.frame.width, 200, "the Changes tab collapsed horizontally")

        p.selectTab(2)
        p.layoutSubtreeIfNeeded()
        let discussion = try XCTUnwrap(right.arrangedSubviews.compactMap { $0 as? PaneSplitView }.first)
        XCTAssertFalse(discussion.isHidden, "the Discussion tab stayed hidden")
        XCTAssertTrue(diffView.isHidden)
        XCTAssertGreaterThan(discussion.frame.height, 100, "the Discussion tab collapsed")
    }

    func testFindingDecisionsShowByDefaultAndCanBeHidden() {
        let blocker = ReviewFinding(id: "a", file: "a.php", line: 1, title: "T", comment: "c", rationale: "",
                                    nextAction: "", severity: .high, category: .correctness, anchored: true)
        let review = StoredReview(
            key: "k", provider: "local", number: 0, headSHA: "h", baseSHA: "b", summary: ReviewSummary(), risk: 1,
            riskRationale: "", findings: [blocker], coverage: ReviewCoverage(totalFiles: 1, reviewedFiles: 1),
            stats: ReviewDiffStats(files: 1, additions: 1, deletions: 0, testFiles: 0),
            run: ReviewRunMetadata(runID: "r", profileID: "p", profileName: "P", startedAt: Date(), completedAt: Date(),
                                   batchCount: 1, contextMode: "x", inputCharacters: 1),
            ciStatus: nil)
        func titles(_ overview: ReviewOverviewView) -> [String] {
            func buttons(_ v: NSView) -> [RoastButton] { ((v as? RoastButton).map { [$0] } ?? []) + v.subviews.flatMap(buttons) }
            return overview.findingCards.flatMap(buttons).map(\.title)
        }
        let overview = ReviewOverviewView(frame: .zero)
        overview.update(review: review, scorecard: nil, stale: false, busy: false, postable: 0)
        XCTAssertEqual(overview.findingCards.count, 1)
        XCTAssertTrue(titles(overview).contains("Accept"), "\(titles(overview))")
        XCTAssertTrue(titles(overview).contains("Dismiss"))

        overview.showsFindingActions = false
        XCTAssertEqual(overview.findingCards.count, 1)
        XCTAssertFalse(titles(overview).contains("Accept"))
        XCTAssertFalse(titles(overview).contains("Dismiss"))
    }

    func testCardHeightGrowsWithText() {
        let short = ReviewFinding(id: "a", file: "a.php", line: 1, title: "T", comment: "Short", rationale: "",
                                  nextAction: "", severity: .low, category: .correctness, anchored: true)
        var long = short
        long.comment = String(repeating: "A much longer comment that wraps across several lines. ", count: 6)
        func height(_ f: ReviewFinding) -> CGFloat {
            let card = FindingBlockView(finding: f, expanded: true, collapsible: false, wrapWidth: 320)
            card.layoutSubtreeIfNeeded()
            return card.fittingSize.height
        }
        XCTAssertGreaterThan(height(long), height(short))
    }

    func testBriefGroupsFindingsBlockersFirstAndShowsTheirCode() throws {
        let diff = ReviewDiffParser.parse("""
        diff --git a/a.php b/a.php
        --- a/a.php
        +++ b/a.php
        @@ -1,3 +1,4 @@
         <?php
        -$a = 1;
        +$a = $_GET['a'];
        +eval($a);
         return 1;
        """)
        func finding(_ id: String, _ severity: FindingSeverity, status: FindingStatus = .pending) -> ReviewFinding {
            var f = ReviewFinding(id: id, file: "a.php", line: 3, title: id, comment: "c", rationale: "",
                                  nextAction: "n", severity: severity, category: .security, anchored: true)
            f.status = status
            return f
        }
        XCTAssertEqual(FindingGroup.grouped([finding("nit", .low), finding("bad", .critical), finding("meh", .medium),
                                             finding("gone", .high, status: .rejected)]).map { $0.0 },
                       [.blockers, .shouldFix, .advisory, .dismissed])
        let lines = CodeSnippetView.lines(in: try XCTUnwrap(diff.file(path: "a.php")), start: nil, line: 3)
        XCTAssertEqual(lines.filter(\.target).map(\.new), [3])
        XCTAssertEqual(lines.map(\.kind), [.context, .deletion, .addition, .addition, .context])
    }

    func testEffortGrowsWithTheChange() {
        XCTAssertEqual(ReviewEffort.estimate(additions: 10, deletions: 2, files: 1).level, 1)
        XCTAssertEqual(ReviewEffort.estimate(additions: 300, deletions: 50, files: 12).level, 3)
        XCTAssertEqual(ReviewEffort.estimate(additions: 5597, deletions: 656, files: 57).level, 5)
    }

    func testModelPickerOffersTheAgentDefaultAndTheAdvertisedModels() {
        let id = "review-panel-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: "Moka.advertisedModels.\(id)") }
        XCTAssertEqual(CodeReviewPanel.modelChoices(profileID: id), ["Agent default"])
        AgentModelCatalog.cache(profileID: id, options: [
            AgentConfigOption(id: "model", category: "model", name: "Model", currentValue: "model-b",
                              options: [AgentConfigChoice(value: "model-a", name: "Model A"),
                                        AgentConfigChoice(value: "model-b", name: "Model B")]),
        ])
        XCTAssertEqual(CodeReviewPanel.modelChoices(profileID: id), ["Agent default", "model-a", "model-b"])
    }

    func testPickedModelResolvesToTheAgentDefaultWhenNoneIsChosen() {
        XCTAssertNil(CodeReviewPanel.resolvedModel(""))
        XCTAssertNil(CodeReviewPanel.resolvedModel("   "))
        XCTAssertNil(CodeReviewPanel.resolvedModel("Agent default"))
        XCTAssertEqual(CodeReviewPanel.resolvedModel(" model-a "), "model-a")
    }

    func testFixPromptNamesTheLocationAndTheChange() {
        let f = ReviewFinding(id: "a", file: "src/a.php", line: 4, title: "SQL injection", comment: "Raw input in query",
                              rationale: "", nextAction: "Use a prepared statement", severity: .high,
                              category: .security, anchored: true)
        let prompt = FindingBlockView.fixPrompt(f)
        XCTAssertTrue(prompt.contains("src/a.php:4"))
        XCTAssertTrue(prompt.contains("Use a prepared statement"))
    }
}

private actor Gate {
    private(set) var open = false
    func release() { open = true }
}
