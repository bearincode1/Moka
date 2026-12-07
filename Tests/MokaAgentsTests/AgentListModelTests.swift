import XCTest
@testable import MokaAgents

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

    private let day: TimeInterval = 24 * 3600

    func testRowsAreNewestFirstAcrossStatuses() {
        let recs = [rec("working", .working, t: 1), rec("done", .done, t: 5), rec("idle", .idle, t: 3)]
        XCTAssertEqual(model(recs).rows(mode: .history).map(\.title), ["done", "idle", "working"])
    }

    func testRecentKeepsLastThreeDaysAndLiveOnly() {
        let now = Date(timeIntervalSince1970: 10 * day)
        let recs = [rec("old done", .done, t: 1 * day), rec("recent done", .done, t: 8 * day),
                    rec("old idle", .idle, t: 6.9 * day), rec("edge", .failed, t: 7 * day),
                    rec("old working", .working, t: 0), rec("old asks", .needsInput, t: 2 * day),
                    rec("old approval", .needsApproval, t: 2 * day), rec("old starting", .starting, t: 2 * day)]
        let recent = model(recs).rows(mode: .recent, now: now).map(\.title)
        XCTAssertEqual(Set(recent), ["recent done", "edge", "old working", "old asks", "old approval", "old starting"])
        XCTAssertEqual(recent.first, "recent done", "newest first")
        XCTAssertEqual(model(recs).rows(mode: .history, now: now).count, recs.count, "history lists everything")
    }

    func testLiveStatuses() {
        for s in [SessionStatus.starting, .working, .needsApproval, .needsInput] { XCTAssertTrue(AgentListModel.isLive(s)) }
        for s in [SessionStatus.idle, .doneUnreviewed, .done, .failed] { XCTAssertFalse(AgentListModel.isLive(s)) }
        XCTAssertEqual(AgentListModel.recentWindow, 3 * 24 * 3600)
    }

    func testSearchAndSourcesApplyInBothModes() {
        let now = Date(timeIntervalSince1970: 10 * day)
        let recs = [rec("Fix rounding", .done, t: 9 * day), rec("Fix old", .done, t: 1 * day),
                    rec("Rename", .done, t: 9 * day), rec("Fix wf", .done, t: 9 * day, origin: .workflow)]
        XCTAssertEqual(model(recs, search: "fix").rows(mode: .recent, now: now).map(\.title), ["Fix rounding"])
        XCTAssertEqual(Set(model(recs, search: "fix").rows(mode: .history, now: now).map(\.title)), ["Fix rounding", "Fix old"])
    }

    func testGroupOfEveryStatus() {
        XCTAssertEqual(SessionGroup.group(of: .needsInput), .needsYou)
        XCTAssertEqual(SessionGroup.group(of: .starting), .working)
        XCTAssertEqual(SessionGroup.group(of: .failed), .idle)
    }

    func testFilterHidesWorkflowUntilTurnedOnAndFlowsAlways() {
        let mine = rec("mine", .working), flow = rec("flow", .working, origin: .flow), wf = rec("wf", .working, origin: .workflow)
        XCTAssertEqual(model([mine, flow, wf]).rows(mode: .history).map(\.id), [mine.id])
        let all = model([mine, flow, wf], sources: [.mine, .workflows, .outside])
        XCTAssertEqual(Set(all.rows(mode: .history).map(\.id)), [mine.id, wf.id], "Flows were removed: their sessions are not listed")
        XCTAssertEqual(model([flow], sources: SessionSources(rawValue: ~0)).rows(mode: .history).count, 0, "not even with every bit on")
        XCTAssertEqual(model([mine], sources: [.mine]).sourcesRevealing(flow), [.mine])
    }

    func testSearchMatchesTitleCaseInsensitively() {
        let m = model([rec("Fix rounding", .working), rec("Rename DTOs", .working)], search: "fix")
        XCTAssertEqual(m.rows(mode: .history).map(\.title), ["Fix rounding"])
        XCTAssertEqual(model([rec("Fix rounding", .working)], search: "  ").rows(mode: .history).count, 1)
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
