import AppKit
import XCTest
@testable import MokaCodeReview
import MokaCore

/// The review brief under the Roast themes: enamel status colours, sans labels, Fraunces headings, soft shapes.
@MainActor
final class ReviewRoastTests: XCTestCase {
    private func sample() -> (StoredReview, ReviewScorecard) {
        let finding = ReviewFinding(id: "f1", file: "Sources/MokaApp/ProjectWindowController.swift", line: 865,
                                    title: "Restore dock tool selections after dismissing the workspace overlay",
                                    comment: "Closing the overlay drops the tool that was open before it.", rationale: "",
                                    nextAction: "", severity: .low, category: .usability, anchored: true)
        let review = StoredReview(
            key: "github|31", provider: "github", number: 31, headSHA: "abcdef1234", baseSHA: "base",
            summary: ReviewSummary(verdict: .needsAttention, headline: "Workspace-tool transitions can lose a previously open dock tool.",
                                   changeOverview: ["Review and task manager panels share a full-workspace overlay.",
                                                    "Score indicators are coloured by numeric score."],
                                   risks: ["Dock tool state"], testGaps: []),
            risk: 20, riskRationale: "Small UI change.", findings: [finding],
            coverage: ReviewCoverage(totalFiles: 7, reviewedFiles: 7),
            stats: ReviewDiffStats(files: 7, additions: 309, deletions: 33, testFiles: 1),
            run: ReviewRunMetadata(runID: "r", profileID: "codex", profileName: "Codex", startedAt: Date(),
                                   completedAt: Date().addingTimeInterval(-86_400), batchCount: 1, contextMode: "worktree_agent",
                                   inputCharacters: 10),
            ciStatus: nil)
        let card = ReviewScorecard(monitors: MonitorKind.allCases.map { .init(kind: $0, level: $0 == .ci ? .unavailable : .low, reasons: []) },
                                   readiness: .ready, score: 100)
        return (review, card)
    }

    private func overview() -> ReviewOverviewView {
        let (review, card) = sample()
        let v = ReviewOverviewView(frame: NSRect(x: 0, y: 0, width: 760, height: 700))
        v.update(review: review, scorecard: card, stale: false, busy: false, postable: 0)
        let host = NSWindow(contentRect: v.frame, styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = v
        for _ in 0..<3 { v.needsLayout = true; v.layoutSubtreeIfNeeded() }
        return v
    }
    private func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }

    func testRoastUsesEnamelsSansLabelsAndFrauncesHeadings() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let chrome = ThemeRegistry.shared.resolvedChrome(dark: dark)
                var green = RV.green
                NSApp.effectiveAppearance.performAsCurrentDrawingAppearance { green = RV.green.usingColorSpace(.sRGB)! }
                XCTAssertEqual(green, chrome.enamel(.meadow).usingColorSpace(.sRGB))
                XCTAssertNotEqual(RV.label(12).fontName, RV.mono(12).fontName, "labels are sans under a Roast")
                let v = overview()
                let views = all(v)
                let word = views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Looks good" }
                XCTAssertEqual(word?.font?.familyName, "Fraunces")
                let tag = views.compactMap { $0 as? TagView }.first { $0.text == "Needs attention" }
                XCTAssertNotNil(tag, "the verdict tag is in sentence case")
                XCTAssertEqual(views.compactMap { $0 as? ReviewIsland }.first?.layer?.cornerRadius, 16)
                ViewSnapshot.write(v, size: v.bounds.size, dark: dark, name: "review-overview-\(dark ? "dark" : "light")-roast")
            }
        }
    }

    /// A first AI review heats the pot inside the empty score ring; a re-run keeps the old score there instead.
    func testFirstReviewHeatsThePotInTheScoreRing() {
        func hosted(_ v: ReviewOverviewView) {
            let host = NSWindow(contentRect: v.frame, styleMask: [.titled], backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            host.contentView = v
            for _ in 0..<3 { v.needsLayout = true; v.layoutSubtreeIfNeeded() }
        }
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let v = ReviewOverviewView(frame: NSRect(x: 0, y: 0, width: 760, height: 260))
                v.update(review: nil, scorecard: nil, stale: false, busy: true, postable: 0)
                v.setProgress("Reading 4 of 7 files…")
                hosted(v)
                let pot = v.ringPot
                XCTAssertNotNil(pot)
                XCTAssertEqual(pot?.isAnimating, true)
                XCTAssertEqual(pot?.variant, .pot)
                XCTAssertEqual(pot?.frame.width, 44)
                XCTAssertTrue(pot?.superview is ScoreRingView)
                ViewSnapshot.write(v, size: v.bounds.size, dark: dark, name: "review-overview-busy-\(dark ? "dark" : "light")-roast")

                v.update(review: nil, scorecard: nil, stale: false, busy: false, postable: 0)
                XCTAssertNil(v.ringPot, "not while idle")
                let (review, card) = sample()
                v.update(review: review, scorecard: card, stale: false, busy: true, postable: 0)
                XCTAssertNil(v.ringPot, "a re-run keeps the score in the ring")
            }
        }
    }

    func testNonRoastKeepsTheTerminalLook() {
        RoastTestTheme.with(dark: true, roast: false) {
            XCTAssertEqual(RV.label(12).fontName, RV.mono(12).fontName)
            let v = overview()
            XCTAssertNotNil(all(v).compactMap { $0 as? TagView }.first { $0.text == "NEEDS ATTENTION" })
            ViewSnapshot.write(v, size: v.bounds.size, dark: true, name: "review-overview-dark")
        }
    }
}
