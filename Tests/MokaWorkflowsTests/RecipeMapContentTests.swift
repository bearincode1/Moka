import XCTest
@testable import MokaWorkflows

/// A run of `recipe` with the given executions (key, node id, state, verdict).
@MainActor func mapRun(_ recipe: WorkflowRecipe, _ executions: [(String, String, NodeState, Verdict?)],
                       status: RunStatus = .running) -> WorkflowRun {
    let t = Date(timeIntervalSince1970: 1_700_000_000)
    var run = WorkflowRun(title: "Run", slug: "run", recipe: recipe, recipeText: "", recipeScope: .project, inputs: [:],
                          agents: [:], baseCommit: "abc1234", createdAt: t, updatedAt: t, status: status)
    for (key, node, state, verdict) in executions {
        run.executions[key] = NodeExecution(key: key, nodeID: node, state: state, verdict: verdict)
    }
    return run
}

@MainActor
final class RecipeMapContentTests: XCTestCase {
    func testStructureDetails() {
        let r = recipe(step("a", role: "coder"), .review(ReviewNode(id: "r", role: "reviewer")),
                       .command(CommandNode(id: "c", run: "make test")), mapGate("g"), mapLoop("l", max: 3, step("b")),
                       mapPar("p", step("d")))
        let c = RecipeMapContent.make(r, run: nil)
        XCTAssertEqual(c["a"]?.detail, "coder")
        XCTAssertEqual(c["r"]?.detail, "reviewer")
        XCTAssertEqual(c["c"]?.detail, "command")
        XCTAssertEqual(c["g"]?.detail, "you approve")
        XCTAssertEqual(c["l"]?.detail, "up to 3")
        XCTAssertEqual(c["p"]?.detail, "")
        XCTAssertTrue(c.values.allSatisfy { $0.tone == .plain })
        XCTAssertEqual(c.count, 8)
    }

    func testRunTonesAndWords() {
        let ids = ["pending", "running", "needs", "failed", "done", "skipped", "cancelled", "interrupted"]
        let r = WorkflowRecipe(version: 1, name: "r", description: nil, inputs: [:], steps: ids.map { step($0) })
        let run = mapRun(r, [("running", "running", .running, nil), ("needs", "needs", .needsUser, nil),
                             ("failed", "failed", .failed, nil), ("done", "done", .done, .approved),
                             ("skipped", "skipped", .skipped, nil), ("cancelled", "cancelled", .cancelled, nil),
                             ("interrupted", "interrupted", .interrupted, nil)])
        let c = RecipeMapContent.make(r, run: run)
        func got(_ id: String) -> String { "\(c[id]!.tone) \(c[id]!.detail)" }
        XCTAssertEqual(got("pending"), "plain coder")
        XCTAssertEqual(got("running"), "running running")
        XCTAssertEqual(got("needs"), "needsYou needs you")
        XCTAssertEqual(got("failed"), "bad Failed")
        XCTAssertEqual(got("done"), "done coder")
        XCTAssertEqual(got("skipped"), "dimmed skipped")
        XCTAssertEqual(got("cancelled"), "dimmed stopped")
        XCTAssertEqual(got("interrupted"), "dimmed interrupted")
    }

    func testChangesRequestedIsBad() {
        let r = recipe(.review(ReviewNode(id: "r", role: "reviewer")), .command(CommandNode(id: "c", run: "x")))
        let c = RecipeMapContent.make(r, run: mapRun(r, [("r", "r", .done, .changesRequested), ("c", "c", .done, .failed)]))
        XCTAssertEqual(c["r"]?.tone, .bad)
        XCTAssertEqual(c["r"]?.detail, "Changes requested")
        XCTAssertEqual(c["c"]?.tone, .bad)
        XCTAssertEqual(c["c"]?.detail, "Failed")
    }

    func testLoopPassTextAndChosenEarlierPass() {
        let r = recipe(mapLoop("l", max: 3, step("a")))
        let run = mapRun(r, [("l", "l", .running, nil), ("l[1]/a", "a", .done, nil), ("l[2]/a", "a", .running, nil)])
        let latest = RecipeMapContent.make(r, run: run)
        XCTAssertEqual(latest["l"]?.detail, "pass 2 of 3")
        XCTAssertEqual(latest["a"]?.tone, .running)
        let earlier = RecipeMapContent.make(r, run: run, selectedPass: ["l": 1])
        XCTAssertEqual(earlier["l"]?.detail, "pass 1 of 3")
        XCTAssertEqual(earlier["a"]?.tone, .done)
    }

    func testLoopNotStartedShowsUpTo() {
        let r = recipe(mapLoop("l", max: 3, step("a")))
        let c = RecipeMapContent.make(r, run: mapRun(r, []))
        XCTAssertEqual(c["l"]?.detail, "up to 3")
        XCTAssertEqual(c["a"]?.tone, .plain)
        XCTAssertEqual(c["a"]?.detail, "coder")
    }

    func testIssueMarkAndTooltip() {
        let r = recipe(step("a"), step("b"), step("c"))
        let issues = ["a": [ValidationIssue(nodeID: "a", message: "warn", severity: .warning),
                            ValidationIssue(nodeID: "a", message: "broken", severity: .error)],
                      "b": [ValidationIssue(nodeID: "b", message: "careful", severity: .warning)]]
        let c = RecipeMapContent.make(r, run: nil, issues: issues)
        XCTAssertEqual(c["a"]?.issue, .error)
        XCTAssertEqual(c["a"]?.tooltip, "warn\nbroken")
        XCTAssertEqual(c["b"]?.issue, .warning)
        XCTAssertNil(c["c"]?.issue)
        XCTAssertEqual(c["c"]?.tooltip, "c")
    }

    func testAccessibilityLabels() {
        let r = recipe(mapLoop("code-loop", max: 3, step("implement", role: "coder")), mapGate("approve"),
                       mapPar("reviews", step("x"), step("y")))
        let run = mapRun(r, [("code-loop", "code-loop", .running, nil), ("code-loop[1]/implement", "implement", .done, nil),
                             ("code-loop[2]/implement", "implement", .running, nil), ("approve", "approve", .needsUser, nil)])
        let c = RecipeMapContent.make(r, run: run)
        XCTAssertEqual(c["implement"]?.accessibilityLabel, "implement, step, coder, running")
        XCTAssertEqual(c["code-loop"]?.accessibilityLabel, "code-loop, loop, pass 2 of 3")
        XCTAssertEqual(c["approve"]?.accessibilityLabel, "approve, approval gate, needs you")
        XCTAssertEqual(c["reviews"]?.accessibilityLabel, "reviews, parallel, 2 branches")
        let plain = RecipeMapContent.make(r, run: nil)
        XCTAssertEqual(plain["code-loop"]?.accessibilityLabel, "code-loop, loop, up to 3 passes")
    }
}
