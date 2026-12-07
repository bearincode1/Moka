import XCTest
@testable import MokaReview

/// Read-only check against a real GitLab project. Enabled with IDEM_LIVE_GITLAB=<path to a clone of a public GitLab repo>.
final class LiveGitLabTests: XCTestCase {
    func testLiveReadOnly() async throws {
        guard let wt = ProcessInfo.processInfo.environment["IDEM_LIVE_GITLAB"] else { throw XCTSkip("set IDEM_LIVE_GITLAB") }
        guard let be = await ReviewBackendFactory.detect(worktree: wt) else { return XCTFail("no backend detected") }
        XCTAssertEqual(be.provider, .gitlab)
        let list = try await be.list(state: .open)
        XCTAssertFalse(list.isEmpty, "expected open MRs")
        let first = try XCTUnwrap(list.first)
        print("LIVE first MR !\(first.number) \(first.title) \(first.sourceBranch) -> \(first.targetBranch)")
        XCTAssertFalse(first.title.isEmpty)
        XCTAssertFalse(first.sourceBranch.isEmpty)
        let d = try await be.details(number: first.number)
        print("LIVE details files=\(d.files.count) comments=\(d.comments.count) bodyChars=\(d.body.count)")
        XCTAssertEqual(d.summary.number, first.number)
        let diff = try await be.diff(number: first.number)
        XCTAssertTrue(diff.contains("diff --git") || diff.contains("@@"), "diff looked empty")
        let closed = try await be.list(state: .closed)
        XCTAssertFalse(closed.isEmpty)
    }
}
