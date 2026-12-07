import AppKit
import XCTest
import MokaCore
import MokaReview
@testable import MokaAgents

@MainActor
final class PullRequestUITests: SessionGitTestCase {
    private func record(status: SessionStatus = .idle, pr: PullRequestStatus.State? = nil, polled: Bool = true) -> AgentSessionRecord {
        var r = AgentSessionRecord(title: "T", profileID: "fake", worktreePath: "/w", branch: "agent/t", baseBranch: "main", status: status)
        if let pr {
            r.pr = SessionPullRequest(url: "https://github.com/o/r/pull/3", number: 3, status: polled ? .mock(pr) : nil)
        }
        return r
    }

    private func strings(_ v: NSView) -> [String] {
        var out: [String] = []
        if let t = v as? NSTextField { out.append(t.stringValue) }
        if let b = v as? NSButton { out.append(b.title) }
        for s in v.subviews { out += strings(s) }
        return out
    }

    private func buttons(_ v: NSView) -> [NSButton] {
        ((v as? NSButton).map { [$0] } ?? []) + v.subviews.flatMap { buttons($0) }
    }

    func testPhaseText() {
        XCTAssertEqual(SessionFormat.phaseText(record(pr: .open)), "In review")
        XCTAssertEqual(SessionFormat.phaseText(record(pr: .open, polled: false)), "In review")
        XCTAssertEqual(SessionFormat.phaseText(record(pr: .merged)), "Merged")
        XCTAssertEqual(SessionFormat.phaseText(record(pr: .closed)), "Closed")
        XCTAssertNil(SessionFormat.phaseText(record()))
        XCTAssertNil(SessionFormat.phaseText(record(status: .working, pr: .open)))
        XCTAssertTrue(SessionFormat.subtitle(record(pr: .open), agent: "Fake").contains("In review"))
        XCTAssertTrue(SessionFormat.subtitle(record(status: .working, pr: .open), agent: "Fake").contains("Working"))
        XCTAssertTrue(SessionDetailView.headerSubtitle(record(pr: .open), agent: "Fake", inPlace: false, model: nil, cost: nil, changedFiles: 0)
            .contains("In review #3"))
        XCTAssertNotNil(SessionStateIcon.svg(for: record(pr: .open)))
    }

    func testSectionShowsMarks() {
        var r = record(pr: .open)
        r.pr?.status = .mock(.open, decision: "changes_requested", checks: "failure", conflicts: true, unresolved: 2)
        r.pr?.lastPolled = Date().addingTimeInterval(-300)
        let s = strings(PullRequestSection(record: r, style: .resolve(for: NSView())))
        let all = s.joined(separator: "\n")
        for needle in ["#3", "Checks failing", "Changes requested", "2 unresolved", "Conflict", "Checked 5m ago"] {
            XCTAssertTrue(all.contains(needle), "missing \(needle) in \(s)")
        }
    }

    func testSectionShowsErrorAndCleanUp() {
        var r = record(pr: .open)
        r.pr?.lastError = "gh is not signed in"
        let open = PullRequestSection(record: r, style: .resolve(for: NSView()))
        XCTAssertTrue(strings(open).joined().contains("gh is not signed in"))
        XCTAssertFalse(buttons(open).contains { $0.title == "Clean Up…" })
        XCTAssertTrue(buttons(open).contains { $0.title == "Refresh" })
        for state in [PullRequestStatus.State.merged, .closed] {
            let done = PullRequestSection(record: record(pr: state), style: .resolve(for: NSView()))
            var cleaned = false
            done.onCleanUp = { cleaned = true }
            let b = buttons(done).first { $0.title == "Clean Up…" }
            XCTAssertNotNil(b, "\(state)")
            b?.performClick(nil)
            XCTAssertTrue(cleaned)
        }
        var gone = record(pr: .merged)
        gone.worktreeGone = true
        XCTAssertFalse(buttons(PullRequestSection(record: gone, style: .resolve(for: NSView()))).contains { $0.title == "Clean Up…" })
    }

    func testCleanUpAlertDefaults() throws {
        let merged = PullRequestAlerts.cleanUp(record(pr: .merged))
        XCTAssertEqual(merged.deleteRemote.title, "Also delete the remote branch")
        XCTAssertEqual(merged.deleteRemote.state, .on)
        XCTAssertEqual(merged.alert.buttons.map(\.title), ["Clean Up", "Cancel"])
        XCTAssertEqual(PullRequestAlerts.cleanUp(record(pr: .closed)).deleteRemote.state, .off)
    }

    func testDeleteWithOpenPRAsks() async throws {
        let m = try manager()
        let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        let panel = AgentsPanel(manager: m, settings: AppSettings(), hosted: true, externalScanner: nil)
        var shown: [NSAlert] = []
        var letGo: [Bool] = []
        panel.presentAlert = { alert, done in shown.append(alert); done(.alertSecondButtonReturn) }
        panel.onLetGoOfRequest = { _, close in letGo.append(close) }
        panel.confirmDelete(id)
        let first = try XCTUnwrap(shown.first)
        XCTAssertEqual(first.buttons.map(\.title), ["Close the PR too", "Leave it open", "Cancel"])
        try await waitFor("deleted") { m.sessions.isEmpty }
        XCTAssertEqual(letGo, [false])

        // Without an open PR, the plain Delete/Cancel alert.
        let other = try await session(m, title: "Other")
        shown = []
        panel.presentAlert = { alert, done in shown.append(alert); done(.alertSecondButtonReturn) }
        panel.confirmDelete(other)
        XCTAssertEqual(shown.first?.buttons.map(\.title), ["Delete", "Cancel"])
    }
}
