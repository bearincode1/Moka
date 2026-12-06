import XCTest
@testable import IDEmAgents

final class AgentListModelTests: XCTestCase {
    private let root = "/tmp/proj"

    private func rec(_ title: String, _ status: SessionStatus, t: TimeInterval = 0, origin: SessionOrigin? = nil,
                     worktree: String = "/tmp/wt") -> AgentSessionRecord {
        var r = AgentSessionRecord(title: title, profileID: "claude", worktreePath: worktree, branch: "agent/x", baseBranch: "main",
                                   createdAt: Date(timeIntervalSince1970: t), status: status)
        r.startedFrom = origin
        return r
    }

    private func model(_ recs: [AgentSessionRecord], sources: SessionSources = .default, search: String = "") -> AgentListModel {
        AgentListModel(sessions: recs, source: { $0.origin }, sources: sources, search: search)
    }

    func testGroupsInOrderSkippingEmptyAndMostRecentFirst() {
        let recs = [rec("working", .working, t: 1), rec("needs", .needsApproval, t: 2), rec("failed", .failed, t: 3),
                    rec("idle", .idle, t: 4), rec("done", .done, t: 5)]
        let g = model(recs).groups()
        XCTAssertEqual(g.map(\.0), [.needsYou, .working, .idle, .done])
        XCTAssertEqual(g[2].1.map(\.title), ["idle", "failed"])
    }

    func testGroupOfEveryStatus() {
        XCTAssertEqual(SessionGroup.group(of: .needsInput), .needsYou)
        XCTAssertEqual(SessionGroup.group(of: .starting), .working)
        XCTAssertEqual(SessionGroup.group(of: .doneUnreviewed), .readyForReview)
        XCTAssertEqual(SessionGroup.group(of: .failed), .idle)
        XCTAssertEqual(SessionGroup.group(of: .done), .done)
        XCTAssertEqual(SessionGroup.readyForReview.rawValue, "Ready for review")
    }

    func testFilterHidesWorkflowUntilTurnedOnAndFlowsAlways() {
        let mine = rec("mine", .working), flow = rec("flow", .working, origin: .flow), wf = rec("wf", .working, origin: .workflow)
        XCTAssertEqual(model([mine, flow, wf]).groups().flatMap(\.1).map(\.id), [mine.id])
        let all = model([mine, flow, wf], sources: [.mine, .workflows, .outside])
        XCTAssertEqual(Set(all.groups().flatMap(\.1).map(\.id)), [mine.id, wf.id], "Flows were removed: their sessions are not listed")
        XCTAssertEqual(model([flow], sources: SessionSources(rawValue: ~0)).groups().count, 0, "not even with every bit on")
        XCTAssertEqual(model([mine], sources: [.mine]).sourcesRevealing(flow), [.mine])
    }

    func testSearchMatchesTitleCaseInsensitively() {
        let m = model([rec("Fix rounding", .working), rec("Rename DTOs", .working)], search: "fix")
        XCTAssertEqual(m.groups().flatMap(\.1).map(\.title), ["Fix rounding"])
        XCTAssertEqual(model([rec("Fix rounding", .working)], search: "  ").groups().flatMap(\.1).count, 1)
    }

    func testTabsAreNonDoneInListOrderPlusSelectedDone() {
        let done = rec("done", .done, t: 9)
        let m = model([rec("idle", .idle, t: 1), rec("review", .doneUnreviewed, t: 2), rec("working", .working, t: 3),
                       rec("needs", .needsInput, t: 4), done])
        XCTAssertEqual(m.tabs(selected: nil).map(\.title), ["needs", "working", "review", "idle"])
        XCTAssertEqual(m.tabs(selected: done.id).map(\.title), ["needs", "working", "review", "idle", "done"])
    }

    func testTabsEmptyWhenNothingActiveAndNothingSelected() {
        XCTAssertEqual(model([rec("done", .done)]).tabs(selected: nil), [])
        XCTAssertEqual(model([]).tabs(selected: UUID()), [])
    }

    func testSourcesRevealingAddsTheSessionsSource() {
        let wf = rec("wf", .working, origin: .workflow)
        XCTAssertEqual(model([wf]).sourcesRevealing(wf), [.mine, .workflows])
        XCTAssertEqual(model([wf], sources: [.workflows]).sourcesRevealing(rec("m", .idle)), [.mine, .workflows])
    }

    func testOriginSource() {
        XCTAssertEqual(SessionOrigin.agents.source, .mine)
        XCTAssertNil(SessionOrigin.flow.source)
        XCTAssertEqual(SessionOrigin.workflow.source, .workflows)
    }

    func testDefaultIsolationFlipsOnlyForBusyInPlaceSession() {
        let working = rec("Fix rounding", .working, worktree: root)
        let r1 = AgentListModel.defaultIsolation(sessions: [working], currentRoot: root, isInPlace: { _ in true })
        XCTAssertTrue(r1.isolate)
        XCTAssertEqual(r1.busyTitle, "Fix rounding")
        let needs = rec("Ask", .needsInput, worktree: root)
        XCTAssertTrue(AgentListModel.defaultIsolation(sessions: [needs], currentRoot: root, isInPlace: { _ in true }).isolate)
        let quiet = [rec("idle", .idle, worktree: root), rec("done", .done, worktree: root)]
        let r2 = AgentListModel.defaultIsolation(sessions: quiet, currentRoot: root, isInPlace: { _ in true })
        XCTAssertFalse(r2.isolate)
        XCTAssertNil(r2.busyTitle)
        let wt = rec("wt", .working)
        XCTAssertFalse(AgentListModel.defaultIsolation(sessions: [wt], currentRoot: root, isInPlace: { _ in false }).isolate)
        // In place, but in another worktree than the one the user is viewing.
        let other = rec("other", .working, worktree: "/tmp/elsewhere")
        XCTAssertFalse(AgentListModel.defaultIsolation(sessions: [other], currentRoot: root, isInPlace: { _ in true }).isolate)
    }
}
