import XCTest
import MokaAgents
@testable import MokaWorkflows

@MainActor
final class RepeatTests: XCTestCase {
    private func loop(_ steps: [WorkflowNode], max: Int, until condition: StopCondition? = nil,
                      onMax: OnMaxIterations = .pause) -> WorkflowNode {
        .loop(RepeatNode(id: "l", steps: steps, maxIterations: max, stopCondition: condition, onMaxIterations: onMax))
    }

    func testStopsWhenVerdictApproved() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            loop([step("impl"), step("r", role: "reviewer")], max: 3, until: .verdict(.approved, of: "r")))))
        await settle(); host.complete(host.starts[0].id, "did it"); await settle()
        host.complete(host.starts[1].id, "no\nVERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["l"]?.pass, 2)
        host.complete(host.starts[2].id, "did it again"); await settle()
        host.complete(host.starts[3].id, "yes\nVERDICT: APPROVED"); await settle()

        XCTAssertEqual(host.starts.map(\.title), ["My run · impl", "My run · r", "My run · impl", "My run · r"])
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["l[1]/r"]?.verdict, .changesRequested)
        XCTAssertEqual(run.executions["l[2]/r"]?.verdict, .approved)
        XCTAssertEqual(run.executions["l"]?.state, .done)
        XCTAssertEqual(run.executions["l"]?.pass, 2)
        XCTAssertEqual(run.executions["l"]?.verdict, .approved, "the repeat's verdict is its of node's")
        XCTAssertEqual(run.latest["l"], "l")
        XCTAssertEqual(run.latest["r"], "l[2]/r")
        XCTAssertNil(run.executions["l[3]/impl"])
        XCTAssertEqual(run.status, .completed)
        XCTAssertTrue(run.events.map(\.text).contains("● l pass 2"))
    }

    func testALoopStopsOnAParallelsVerdict() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let reviews = WorkflowNode.parallel(ParallelNode(id: "reviews", branches: [step("ra", role: "reviewer"),
                                                                                    step("rb", role: "reviewer")]))
        let id = try await runner.launch(request(recipe(
            loop([step("impl"), reviews], max: 3, until: .verdict(.approved, of: "reviews")))))
        let sid = { (title: String) in host.starts.last { $0.title == "My run · \(title)" }!.id }
        await settle(); host.complete(sid("impl"), "STATUS: done"); await settle()
        host.complete(sid("ra"), "VERDICT: APPROVED"); await settle()
        host.complete(sid("rb"), "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["l"]?.pass, 2, "one branch asked for changes")
        host.complete(sid("impl"), "STATUS: done"); await settle()
        host.complete(sid("ra"), "VERDICT: APPROVED"); await settle()
        host.complete(sid("rb"), "VERDICT: APPROVED"); await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["l"]?.pass, 2)
        XCTAssertEqual(run.executions["l"]?.verdict, .approved)
        XCTAssertEqual(run.latest["reviews"], "l[2]/reviews")
    }

    func testLaterSiblingOutputReachesNextPass() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            loop([step("impl", prompt: "fix: [{{r.output}}] verdict [{{r.verdict}}]"), step("r", role: "reviewer")], max: 2,
                 until: .verdict(.approved, of: "r")))))
        await settle()
        XCTAssertFalse(host.starts[0].prompt.contains("<<<output"))
        XCTAssertTrue(host.starts[0].prompt.contains("fix: [] verdict []"), "empty on the first pass")
        host.complete(host.starts[0].id, "done"); await settle()
        host.complete(host.starts[1].id, "fix x\nVERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertTrue(host.starts[2].prompt.contains("<<<output of r\nfix x\nVERDICT: CHANGES_REQUESTED\n>>>"))
        host.complete(host.starts[2].id, "done"); await settle()
        host.complete(host.starts[3].id, "fixed\nVERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testMissingVerdictNeverStopsLoop() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            loop([step("impl"), step("r", role: "reviewer")], max: 2, until: .verdict(.approved, of: "r")), step("after"))))
        await settle()
        for i in 0..<4 {
            host.complete(host.starts[i].id, "looks fine"); await settle()
            if i % 2 == 1 { host.complete(host.starts[i].id, "still fine"); await settle() } // r, asked for its verdict
        }
        XCTAssertEqual(host.sends.count, 2, "once per execution")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(host.starts.count, 4, "two passes, then the cap; nothing after the loop runs")
        XCTAssertEqual(run.status, .needsUser(.loopCap))
        XCTAssertEqual(run.executions["l"]?.state, .needsUser)
        XCTAssertEqual(run.executions["l"]?.needs, .loopCap)
        XCTAssertEqual(run.executions["l"]?.pass, 2)
        XCTAssertNil(run.executions["l[2]/r"]?.verdict)
        XCTAssertNil(run.executions["after"])
        XCTAssertTrue(run.events.map(\.text).contains("l reached its cap of 2 passes"))
        XCTAssertTrue(runner.walkers.isEmpty, "the walker ends at the cap")
    }

    func testRunAnotherPassAndContinueAnyway() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            loop([step("r", role: "reviewer", prompt: "pass {{loop.iteration}} of {{loop.max}}")], max: 1,
                 until: .verdict(.approved, of: "r")),
            step("after"))))
        await settle()
        XCTAssertTrue(host.starts[0].prompt.contains("pass 1 of 1"))
        // The controls do nothing while the loop is not at its cap.
        runner.runAnotherPass(id, key: "l")
        runner.continueAnyway(id, key: "l")
        XCTAssertEqual(runner.run(id)?.executions["l"]?.state, .running)
        XCTAssertEqual(runner.run(id)?.executions["l"]?.extraPasses, 0)

        host.complete(host.starts[0].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.loopCap))
        runner.continueAnyway(id, key: "l[1]/r") // not a repeat at its cap
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.loopCap))

        runner.runAnotherPass(id, key: "l")
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(runner.run(id)?.executions["l"]?.extraPasses, 1)
        XCTAssertEqual(runner.run(id)?.executions["l"]?.state, .running)
        XCTAssertEqual(runner.run(id)?.events.last?.text, "↻ l another pass")
        await settle()
        XCTAssertEqual(host.starts.map(\.title), ["My run · r", "My run · r"])
        XCTAssertTrue(host.starts[1].prompt.contains("pass 2 of 2"))
        XCTAssertEqual(runner.run(id)?.executions["l[2]/r"]?.state, .running)
        host.complete(host.starts[1].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.loopCap))
        XCTAssertTrue(runner.run(id)?.events.map(\.text).contains("l reached its cap of 2 passes") == true)

        runner.continueAnyway(id, key: "l")
        let l = try XCTUnwrap(runner.run(id)?.executions["l"])
        XCTAssertEqual(l.state, .done)
        XCTAssertTrue(l.continuedByUser)
        XCTAssertEqual(l.verdict, .changesRequested)
        XCTAssertNil(l.needs)
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(runner.run(id)?.events.last?.text, "└ l continued at cap")
        await settle()
        XCTAssertEqual(host.starts.map(\.title), ["My run · r", "My run · r", "My run · after"])
        host.complete(host.starts[2].id, "ok"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        runner.runAnotherPass(id, key: "l")
        XCTAssertEqual(runner.run(id)?.status, .completed, "no-op once the loop is done")
    }

    func testAbortAndContinuePolicies() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let aborting = try await runner.launch(request(recipe(
            loop([step("r", role: "reviewer")], max: 2, until: .verdict(.approved, of: "r"), onMax: .abort), step("after"))))
        await settle()
        host.complete(host.starts[0].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        host.complete(host.starts[1].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(runner.run(aborting)?.status, .failed("l reached its cap of 2 passes"))
        XCTAssertEqual(runner.run(aborting)?.executions["l"]?.state, .failed)
        XCTAssertEqual(runner.run(aborting)?.executions["l"]?.error, "l reached its cap of 2 passes")
        XCTAssertEqual(host.starts.count, 2)

        let continuing = try await runner.launch(request(recipe(
            loop([step("r", role: "reviewer")], max: 1, until: .verdict(.approved, of: "r"), onMax: .continueRun),
            step("after")), title: "Other"))
        await settle()
        host.complete(host.starts[2].id, "VERDICT: FAILED"); await settle()
        let run = try XCTUnwrap(runner.run(continuing))
        XCTAssertEqual(run.executions["l"]?.state, .done)
        XCTAssertFalse(run.executions["l"]?.continuedByUser ?? true)
        XCTAssertEqual(run.executions["l"]?.verdict, .failed)
        XCTAssertTrue(run.events.map(\.text).contains("└ l reached its cap of 1 passes · continuing"))
        XCTAssertEqual(host.starts.last?.title, "Other · after")
        host.complete(host.starts[3].id, "ok"); await settle()
        XCTAssertEqual(runner.run(continuing)?.status, .completed)
    }

    func testContainsTextAndFileCheck() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let text = try await runner.launch(request(recipe(
            loop([step("r", role: "reviewer")], max: 3, until: .containsText("LGTM", of: "r")))))
        await settle()
        host.complete(host.starts[0].id, "not yet"); await settle()
        host.complete(host.starts[1].id, "LGTM, ship it"); await settle()
        XCTAssertEqual(runner.run(text)?.status, .completed)
        XCTAssertEqual(runner.run(text)?.executions["l"]?.pass, 2)
        XCTAssertEqual(host.starts.count, 2)

        let file = try await runner.launch(request(recipe(
            loop([step("impl")], max: 3, until: .fileCheck(path: "out/status.json", jsonPath: "$.complete", value: .bool(true)))),
            title: "Files"))
        await settle()
        let dir = URL(fileURLWithPath: host.workspaces[1].worktree).appendingPathComponent("out")
        host.complete(host.starts[2].id, "no file yet"); await settle() // a missing file does not match
        XCTAssertEqual(runner.run(file)?.executions["l"]?.pass, 2)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"complete":false}"#.write(to: dir.appendingPathComponent("status.json"), atomically: true, encoding: .utf8)
        host.complete(host.starts[3].id, "wrote false"); await settle()
        XCTAssertEqual(runner.run(file)?.executions["l"]?.pass, 3)
        try #"{"complete":true}"#.write(to: dir.appendingPathComponent("status.json"), atomically: true, encoding: .utf8)
        host.complete(host.starts[4].id, "wrote true"); await settle()
        XCTAssertEqual(runner.run(file)?.status, .completed)
        XCTAssertEqual(host.starts.count, 5)
    }

    func testFileCheckMatching() {
        func matches(_ json: String, _ path: String, _ value: JSONValue) -> Bool {
            WorkflowRunner.jsonMatches(Data(json.utf8), jsonPath: path, value: value)
        }
        XCTAssertTrue(matches(#"{"a":{"b":"done"}}"#, "$.a.b", .string("done")))
        XCTAssertTrue(matches(#"{"a":{"b":"done"}}"#, "a.b", .string("done")), "the $. prefix is optional")
        XCTAssertTrue(matches(#"{"a":{"b":"done"}}"#, "$.a.b", .array([.string("skipped"), .string("done")])), "any-of")
        XCTAssertFalse(matches(#"{"a":{"b":"open"}}"#, "$.a.b", .array([.string("skipped"), .string("done")])))
        XCTAssertTrue(matches(#"{"a":{"b":{"c":[1,2]}}}"#, "$.a.b", .object(["c": .array([.number(1), .number(2)])])),
                      "deep comparison")
        XCTAssertTrue(matches(#"{"items":[{"ok":false},{"ok":true}]}"#, "$.items.1.ok", .bool(true)), "array index")
        XCTAssertTrue(matches(#"{"n":3}"#, "$.n", .number(3)))
        XCTAssertFalse(matches(#"{"n":3}"#, "$.n", .string("3")))
        XCTAssertFalse(matches(#"{"n":3}"#, "$.missing", .null), "a missing key does not match")
        XCTAssertFalse(matches(#"{"items":[1]}"#, "$.items.4", .number(1)))
        XCTAssertFalse(matches("not json", "$.n", .number(3)))
    }

    func testNoConditionRunsExactlyMaxPasses() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(loop([step("impl")], max: 3), step("after"))))
        await settle()
        for i in 0..<3 { host.complete(host.starts[i].id, "VERDICT: APPROVED"); await settle() }
        XCTAssertEqual(host.starts.map(\.title), ["My run · impl", "My run · impl", "My run · impl", "My run · after"])
        XCTAssertEqual(runner.run(id)?.executions["l"]?.state, .done)
        XCTAssertEqual(runner.run(id)?.executions["l"]?.pass, 3)
        XCTAssertEqual(Set(runner.run(id)?.executions.keys.filter { $0.hasPrefix("l[") } ?? []),
                       ["l[1]/impl", "l[2]/impl", "l[3]/impl"])
        host.complete(host.starts[3].id, "ok"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testResumeMidLoopContinuesAtCurrentPass() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(
            loop([step("impl", prompt: "pass {{loop.iteration}}: {{r.output}}"), step("r", role: "reviewer")], max: 3,
                 until: .verdict(.approved, of: "r")))))
        await settle()
        host.complete(host.starts[0].id, "impl 1"); await settle()
        host.complete(host.starts[1].id, "fix y\nVERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.state, .running)

        let relaunched = makeRunner(store: store, host: host)
        XCTAssertEqual(relaunched.run(id)?.status, .paused("Interrupted by quit"))
        XCTAssertEqual(relaunched.run(id)?.executions["l[2]/impl"]?.state, .interrupted)
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.state, .interrupted)
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.pass, 2)
        host.statuses[host.starts[2].id] = nil // the session did not survive the quit
        relaunched.resume(id); await settle()

        XCTAssertEqual(host.starts.count, 4, "only pass 2's interrupted step starts again")
        XCTAssertEqual(host.starts[3].title, "My run · impl")
        XCTAssertTrue(host.starts[3].prompt.contains("pass 2: <<<output of r\nfix y"))
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.pass, 2)
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.state, .running)
        XCTAssertEqual(relaunched.run(id)?.executions["l[1]/r"]?.state, .done)
        host.complete(host.starts[3].id, "impl 2"); await settle()
        host.complete(host.starts[4].id, "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(host.starts.map(\.title).suffix(2), ["My run · impl", "My run · r"])
        XCTAssertEqual(relaunched.run(id)?.status, .completed)
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.pass, 2)
        XCTAssertEqual(relaunched.run(id)?.events.filter { $0.text == "● l pass 2" }.count, 1)
    }

    func testCapSurvivesRelaunchAndStop() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(
            loop([step("r", role: "reviewer")], max: 1, until: .fileCheck(path: "done.json", jsonPath: "$.done", value: .bool(true))))))
        await settle()
        host.complete(host.starts[0].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.loopCap))

        let relaunched = makeRunner(store: store, host: host)
        XCTAssertEqual(relaunched.run(id)?.status, .paused("Interrupted by quit"))
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.state, .interrupted)
        // The file matches now, but pass 1 was already evaluated: resume does not evaluate it again.
        try #"{"done":true}"#.write(toFile: host.workspaces[0].worktree + "/done.json", atomically: true, encoding: .utf8)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.starts.count, 1, "back at the cap without another pass")
        XCTAssertEqual(relaunched.run(id)?.status, .needsUser(.loopCap))
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.state, .needsUser)
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.needs, .loopCap)
        XCTAssertTrue(relaunched.walkers.isEmpty)

        relaunched.stop(id)
        XCTAssertEqual(relaunched.run(id)?.status, .stopped)
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.state, .cancelled)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(relaunched.run(id)?.status, .needsUser(.loopCap))

        relaunched.runAnotherPass(id, key: "l"); await settle()
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(relaunched.run(id)?.executions["l[2]/r"]?.state, .running)
        host.complete(host.starts[1].id, "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .completed)
        XCTAssertEqual(relaunched.run(id)?.executions["l"]?.verdict, .approved)
    }
}
