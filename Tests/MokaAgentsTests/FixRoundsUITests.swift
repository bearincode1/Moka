import AppKit
import XCTest
import MokaCore
import MokaReview
@testable import MokaAgents

@MainActor
final class FixRoundsUITests: XCTestCase {
    private let c1 = FixItem(id: "c1", kind: .comment, author: "ana", path: "a.php", line: 3, text: "Rename this.\nAnd more.")
    private let c2 = FixItem(id: "c2", kind: .comment, author: "bo", path: "a.php", line: 5, text: "Why?")
    private let lint = FixItem(id: "check:lint@h", kind: .check, text: "lint")

    private func record(_ change: (inout SessionPullRequest) -> Void = { _ in }, origin: SessionOrigin = .agents) -> AgentSessionRecord {
        var r = AgentSessionRecord(title: "T", profileID: "fake", worktreePath: "/w", branch: "agent/t", baseBranch: "main", status: .idle)
        var p = SessionPullRequest(url: "https://github.com/o/r/pull/3", number: 3, status: .mock(.open))
        change(&p)
        r.pr = p
        r.startedFrom = origin
        return r
    }

    private func section(_ r: AgentSessionRecord) -> PullRequestSection {
        PullRequestSection(record: r, style: .resolve(for: NSView()))
    }

    func testModeRowAndChoice() {
        let s = section(record())
        XCTAssertEqual(s.fixModeTitles, ["Manual", "Prepare fixes", "Full auto"])
        XCTAssertEqual(s.selectedFixMode, .prepare)
        var chosen: FixMode?
        s.onSetFixMode = { chosen = $0 }
        s.chooseFixMode(.auto)
        XCTAssertEqual(chosen, .auto)
    }

    func testManualInboxSendsChecked() {
        let s = section(record { $0.fixMode = .manual; $0.inbox = [self.c1, self.lint] })
        XCTAssertEqual(s.inboxRowTexts, ["ana on a.php:3: Rename this.", "Failing check: lint"])
        var sent: [String]?
        s.onSendFixes = { sent = $0 }
        s.toggleItem("check:lint@h")
        s.tapSendFixes()
        XCTAssertEqual(sent, ["c1"])
    }

    func testReadyRoundShowsPush() {
        let s = section(record { p in
            p.round = FixRound(number: 2, items: [self.c2], phase: .ready, automatic: true, startedAt: Date())
        })
        XCTAssertEqual(s.roundLineText, "Round 2 · fixes ready · 1 comment")
        var pushed = false
        s.onPushFixes = { pushed = true }
        s.tapPushFixes()
        XCTAssertTrue(pushed)
        let pushedRound = section(record { p in
            p.round = FixRound(number: 3, items: [], phase: .pushed, automatic: true, startedAt: Date(), pushedSHA: "a1b2c3d4e5")
        })
        XCTAssertEqual(pushedRound.roundLineText, "Round 3 pushed a1b2c3d")
    }

    func testStoppedRoundShowsPush() {
        let s = section(record { p in
            p.round = FixRound(number: 2, items: [self.c2], phase: .stopped, automatic: true, startedAt: Date())
        })
        var pushed = false
        s.onPushFixes = { pushed = true }
        s.tapPushFixes()
        XCTAssertTrue(pushed)
    }

    func testAttentionAndReplies() {
        let s = section(record { p in
            p.attention = "Conflict markers left in a.php."
            p.replies = [FixReply(comment: self.c2, body: "I'd keep it.")]
        })
        XCTAssertEqual(s.attentionText, "Conflict markers left in a.php.")
        XCTAssertEqual(s.replyTexts, ["Reply to bo on a.php:5"])
        var sent: (String, String)?, skipped: String?
        s.onSendReply = { sent = ($0, $1) }
        s.onSkipReply = { skipped = $0 }
        s.tapSendReply("c2")
        s.tapSkipReply("c2")
        XCTAssertEqual(sent?.0, "c2"); XCTAssertEqual(sent?.1, "I'd keep it.")
        XCTAssertEqual(skipped, "c2")
    }

    func testHiddenForWorkflowAndSpecDraft() {
        XCTAssertFalse(section(record(origin: .workflow)).fixModeTitles.isEmpty, "a run's anchor holds its request")
        XCTAssertTrue(section(record { $0.specDraft = true }).fixModeTitles.isEmpty)
        XCTAssertTrue(section(record { $0.status = .mock(.merged) }).fixModeTitles.isEmpty)
    }

    func testPhaseText() {
        XCTAssertEqual(SessionFormat.phaseText(record { $0.attention = "x" }), "Needs you")
        XCTAssertEqual(SessionFormat.phaseText(record { p in
            p.round = FixRound(number: 1, items: [], phase: .ready, automatic: true, startedAt: Date())
        }), "Fixes ready")
        XCTAssertEqual(SessionFormat.phaseText(record()), "In review")
    }

    func testRoastAndStandardBothBuild() {
        let r = record { p in p.round = FixRound(number: 1, items: [self.c1], phase: .running, automatic: true, startedAt: Date()) }
        var lines: [String?] = []
        for roast in [true, false] {
            RoastTestTheme.with(dark: false, roast: roast) { lines.append(section(r).roundLineText) }
        }
        XCTAssertEqual(lines, ["Round 1 · agent working", "Round 1 · agent working"])
    }
}
